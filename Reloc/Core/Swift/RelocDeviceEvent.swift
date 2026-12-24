import Foundation
import UIKit

// MARK: - Event model

/// `event` values accepted by `POST /api/app/event` (one endpoint, three kinds).
public enum RelocDeviceEventKind: String, Sendable {
    case start
    case heartbeat
    case error
}

/// Device + installation + auth snapshot attached to every event.
public struct RelocDeviceProfile: Sendable {
    public var installID: String
    public var deviceKey: String
    public var deviceModel: String
    public var osVersion: String
    public var sdkInt: Int
    public var authState: String

    public init(
        installID: String,
        deviceKey: String,
        deviceModel: String,
        osVersion: String,
        sdkInt: Int,
        authState: String
    ) {
        self.installID = installID
        self.deviceKey = deviceKey
        self.deviceModel = deviceModel
        self.osVersion = osVersion
        self.sdkInt = sdkInt
        self.authState = authState
    }
}

/// Device facts reported with each event (compatibility stats only, never personal data).
public enum RelocDeviceInfo {
    /// `utsname.machine`, e.g. `iPhone15,2`.
    public static var modelIdentifier: String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let mirror = Mirror(reflecting: systemInfo.machine)
        let identifier = mirror.children.reduce(into: "") { partial, element in
            guard let value = element.value as? Int8, value != 0 else { return }
            partial.append(String(UnicodeScalar(UInt8(value))))
        }
        return identifier.isEmpty ? "iPhone" : identifier
    }

    public static var osVersion: String {
        UIDevice.current.systemVersion
    }

    /// iOS has no Android-style API level; the major OS version is the closest equivalent.
    public static var osMajorVersion: Int {
        Int(osVersion.split(separator: ".").first ?? "0") ?? 0
    }

    public static var appVersionName: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0.0"
    }

    public static var appVersionCode: Int {
        if let number = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? NSNumber {
            return number.intValue
        }
        if let text = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
            return Int(text) ?? 0
        }
        return 0
    }
}

// MARK: - Client

/// App identifier reported as `app_code` on every event so the shared `/api/app/event`
/// endpoint (also used by `hongguotv`) can tell Reloc's devices / errors apart.
/// Server lowercases the value and files missing / malformed values under `uncategorized`.
public enum RelocDeviceEventConfig {
    public static let appCode = "reloc"
}

/// Event / heartbeat client for `POST {endpoint}/api/app/event`.
///
/// Success is any 2xx (the body is not parsed for success), matching the server contract:
/// `start` once per process, `heartbeat` every 60 s while the app is in the foreground,
/// `error` for failures worth recording. Reports are best effort: timeouts and errors are
/// silently dropped, never retried, never surfaced to the user.
public final class RelocDeviceEventClient {
    private let endpoint: String
    private let session: URLSession

    public init(endpoint: String = RelocActivationConfig.endpoint) {
        self.endpoint = endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 6
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
    }

    public func sendStart(profile: RelocDeviceProfile) async -> Int {
        await send(event: .start, profile: profile)
    }

    public func sendHeartbeat(profile: RelocDeviceProfile) async -> Int {
        await send(event: .heartbeat, profile: profile)
    }

    public func sendError(
        profile: RelocDeviceProfile,
        type: String,
        message: String,
        detail: String = "",
        page: String = ""
    ) async -> Int {
        if message.isEmpty && detail.isEmpty { return -2 }
        var extra: [String: String] = [
            "error_type": type.isEmpty ? "unknown" : type,
            "error_message": String(message.prefix(512)),
        ]
        if !detail.isEmpty { extra["error_detail"] = String(detail.prefix(8192)) }
        if !page.isEmpty { extra["page"] = page }
        return await send(event: .error, profile: profile, extra: extra)
    }

    /// Returns the HTTP status code (2xx = success), `-1` for network failure, `-2` for a
    /// rejected payload. A 200 response whose body carries a non-200 `code` is negated, so a
    /// gateway-level auth failure is never mistaken for success.
    private func send(
        event: RelocDeviceEventKind,
        profile: RelocDeviceProfile,
        extra: [String: String] = [:]
    ) async -> Int {
        guard Self.isSafeValue(profile.installID) else { return -2 }

        let authState = RelocAuthState.allowedValues.contains(profile.authState)
            ? profile.authState
            : RelocAuthState.none.rawValue
        var body: [String: Any] = [
            "install_id": profile.installID,
            "app_code": RelocDeviceEventConfig.appCode,
            "event": event.rawValue,
            "version_name": RelocDeviceInfo.appVersionName,
            "version_code": RelocDeviceInfo.appVersionCode,
            "platform": "ios",
            "device_model": String(profile.deviceModel.prefix(64)),
            "device_brand": "Apple",
            "os_version": String(profile.osVersion.prefix(32)),
            "sdk_int": profile.sdkInt,
            "auth_state": authState,
        ]
        if Self.isSafeValue(profile.deviceKey) {
            body["device_key"] = profile.deviceKey
        }
        for (key, value) in extra where !value.isEmpty {
            body[key] = value
        }

        guard let url = URL(string: endpoint + RelocActivationConfig.deviceEventPath) else { return -1 }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return -2 }
        request.httpBody = payload

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return -1 }
            let status = http.statusCode
            guard (200..<300).contains(status) else { return status }
            if let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let code = (root["code"] as? NSNumber)?.intValue,
               code != 200, code != 0 {
                return -code
            }
            return status
        } catch {
            return -1
        }
    }

    private static func isSafeValue(_ value: String) -> Bool {
        value.range(of: "^[A-Za-z0-9_-]{8,64}$", options: .regularExpression) != nil
    }
}

// MARK: - Heartbeat reporter

/// Drives the event cadence for the app process:
/// - `start` once per process launch;
/// - `heartbeat` first 5 s after entering the foreground, then every 60 s, stopped on background;
/// - `error` on demand.
@MainActor
public final class RelocHeartbeatReporter {
    private let client: RelocDeviceEventClient
    private var timer: Timer?
    private var firstHeartbeatTask: Task<Void, Never>?
    private var didSendStart = false
    private var authStateProvider: () -> String = { RelocAuthState.none.rawValue }

    private static let heartbeatInterval: TimeInterval = 60
    private static let foregroundDelay: TimeInterval = 5

    public init(client: RelocDeviceEventClient = RelocDeviceEventClient()) {
        self.client = client
    }

    /// Injected by the view model so every event carries the current `auth_state`.
    public func configure(authStateProvider: @escaping () -> String) {
        self.authStateProvider = authStateProvider
    }

    /// One `start` per process launch.
    public func didProcessStart() {
        guard !didSendStart else { return }
        didSendStart = true
        let profile = currentProfile()
        Task { _ = await client.sendStart(profile: profile) }
    }

    public func didEnterForeground() {
        didProcessStart()
        guard timer == nil else { return }
        let nextTimer = Timer(timeInterval: Self.heartbeatInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sendHeartbeat() }
        }
        RunLoop.main.add(nextTimer, forMode: .common)
        timer = nextTimer
        firstHeartbeatTask?.cancel()
        firstHeartbeatTask = Task { @MainActor [weak self] in
            let delay = UInt64(Self.foregroundDelay * 1_000_000_000)
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self, self.timer != nil else { return }
            self.sendHeartbeat()
        }
    }

    public func didEnterBackground() {
        timer?.invalidate()
        timer = nil
        firstHeartbeatTask?.cancel()
        firstHeartbeatTask = nil
    }

    public func reportError(type: String, message: String, detail: String = "", page: String = "") {
        let profile = currentProfile()
        Task { _ = await client.sendError(profile: profile, type: type, message: message, detail: detail, page: page) }
    }

    private func sendHeartbeat() {
        let profile = currentProfile()
        Task { _ = await client.sendHeartbeat(profile: profile) }
    }

    private func currentProfile() -> RelocDeviceProfile {
        RelocDeviceProfile(
            installID: RelocDeviceIdentity.installID,
            deviceKey: RelocDeviceIdentity.deviceKey,
            deviceModel: RelocDeviceInfo.modelIdentifier,
            osVersion: RelocDeviceInfo.osVersion,
            sdkInt: RelocDeviceInfo.osMajorVersion,
            authState: authStateProvider()
        )
    }
}
