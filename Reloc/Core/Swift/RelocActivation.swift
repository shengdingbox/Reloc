import CryptoKit
import Foundation
import Security

// MARK: - Configuration

/// Card-key activation endpoints. Same home-grown service the Android app uses
/// (`https://www.shengdingit.com`), anonymous, HTTP always 200 — branch on body `code`.
public enum RelocActivationConfig {
    /// Master switch. When `false` the app is never gated and events report `auth_state=off`.
    public static let enabled = true
    public static let endpoint = "https://www.shengdingit.com"
    public static let redeemPath = "/api/authcard/redeem"
    public static let remainPath = "/api/authcard/remain"
    public static let deviceEventPath = "/api/app/event"
}

public enum RelocAuthClock {
    public static func nowMillis() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    }
}

// MARK: - Device identity (machine code / device_key / install_id)

/// Stable identifiers used by both the card-key API and the device event API.
///
/// - `installID`: 32-char lowercase alphanumeric, install-scoped, stored in UserDefaults
///   (changes when the app is uninstalled or its data is cleared).
/// - `deviceKey`: 16-char hex, device-scoped, `SHA-256("reloc-device:" + seed)` first 8 bytes.
///   The seed lives in the Keychain so it survives reinstalls on the same device.
/// - `machineCode`: the card-key system binds licenses to this value; it is the same value
///   as `deviceKey`, so one identifier maps both the license subject and the online data.
public enum RelocDeviceIdentity {
    private static let installDefaultsKey = "reloc.install.id"
    private static let keychainService = "dev.tudian.ios.device-identity"
    private static let keychainAccount = "device-seed"

    private static let lock = NSLock()
    private static var cachedInstallID: String?
    private static var cachedDeviceKey: String?

    public static var installID: String {
        lock.lock()
        defer { lock.unlock() }
        if let cachedInstallID { return cachedInstallID }
        if let stored = UserDefaults.standard.string(forKey: installDefaultsKey), isSafeValue(stored) {
            cachedInstallID = stored
            return stored
        }
        let generated = randomLowercaseAlphanumeric(count: 32)
        UserDefaults.standard.set(generated, forKey: installDefaultsKey)
        cachedInstallID = generated
        return generated
    }

    public static var deviceKey: String {
        lock.lock()
        defer { lock.unlock() }
        if let cachedDeviceKey { return cachedDeviceKey }
        let seed = deviceSeed
        let digest = SHA256.hash(data: Data("reloc-device:\(seed)".utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        cachedDeviceKey = hex
        return hex
    }

    /// Machine code sent to the card-key API. Same value as `deviceKey`.
    public static var machineCode: String { deviceKey }

    private static let seedDefaultsKey = "reloc.device.seed"

    /// Seed for `deviceKey` / `machineCode`.
    ///
    /// Preferred copy lives in the Keychain (survives reinstall when the app is signed with
    /// the same team + bundle id). A UserDefaults copy is kept as a fallback so that a
    /// Keychain miss (re-signed sideload build, locked device, missing entitlement) can
    /// never silently rotate the machine code between launches — that would orphan a
    /// redeem-bound license (`remain` would come back "not activated" and clear the cache).
    private static var deviceSeed: String {
        if let stored = keychainString(service: keychainService, account: keychainAccount), !stored.isEmpty {
            return stored
        }
        if let fallback = UserDefaults.standard.string(forKey: seedDefaultsKey), !fallback.isEmpty {
            // Keychain missed — try to re-promote the UserDefaults copy, but keep using it.
            saveKeychainString(fallback, service: keychainService, account: keychainAccount)
            return fallback
        }
        let generated = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(generated, forKey: seedDefaultsKey)
        saveKeychainString(generated, service: keychainService, account: keychainAccount)
        return generated
    }

    private static func isSafeValue(_ value: String) -> Bool {
        value.range(of: "^[A-Za-z0-9_-]{8,64}$", options: .regularExpression) != nil
    }

    private static func randomLowercaseAlphanumeric(count: Int) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<count).map { _ in alphabet.randomElement(using: &generator) ?? "0" })
    }

    private static func keychainString(service: String, account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func saveKeychainString(_ value: String, service: String, account: String) {
        guard let data = value.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}

// MARK: - Auth state (reported in every device event as `auth_state`)

public enum RelocAuthState: String, Sendable {
    case permanent
    case active
    case expired
    case none
    case off

    public static let allowedValues: Set<String> = [
        RelocAuthState.permanent.rawValue,
        RelocAuthState.active.rawValue,
        RelocAuthState.expired.rawValue,
        RelocAuthState.none.rawValue,
        RelocAuthState.off.rawValue,
    ]

    public static func resolve(
        enabled: Bool,
        permanent: Bool,
        expireAtMillis: Int64,
        everGranted: Bool,
        nowMillis: Int64
    ) -> RelocAuthState {
        if !enabled { return .off }
        if permanent { return .permanent }
        if expireAtMillis > nowMillis { return .active }
        if everGranted || expireAtMillis > 0 { return .expired }
        return .none
    }
}

// MARK: - Auth status model

/// One activation state snapshot. Expiry is always stored as "local `now` + `remainSeconds`"
/// captured when the response arrived, and evaluated with the same local clock — so a wrong
/// device clock cannot flip the verdict. Lifetime licenses are flagged by `permanent` only.
public struct RelocAuthStatus: Equatable, Sendable {
    public var machineCode: String
    public var activated: Bool
    public var permanent: Bool
    /// Local-clock expiry instant in milliseconds; 0 when permanent or unknown.
    public var expireAtMillis: Int64
    /// Seconds left; -1 for lifetime, 0 when expired or never activated.
    public var remainSeconds: Int64
    public var remainDays: Int
    /// Server-provided human readable text (permanent / 30天 / 已过期 …).
    public var remainText: String
    public var expired: Bool
    public var cardCount: Int
    /// Card key echoed by the server (optional; used to backfill older clients).
    public var cardKey: String

    public init(
        machineCode: String = "",
        activated: Bool = false,
        permanent: Bool = false,
        expireAtMillis: Int64 = 0,
        remainSeconds: Int64 = 0,
        remainDays: Int = 0,
        remainText: String = "",
        expired: Bool = true,
        cardCount: Int = 0,
        cardKey: String = ""
    ) {
        self.machineCode = machineCode
        self.activated = activated
        self.permanent = permanent
        self.expireAtMillis = expireAtMillis
        self.remainSeconds = remainSeconds
        self.remainDays = remainDays
        self.remainText = remainText
        self.expired = expired
        self.cardCount = cardCount
        self.cardKey = cardKey
    }

    /// Still valid: lifetime, or the cached expiry is at least a minute away.
    public func isValid(at nowMillis: Int64) -> Bool {
        permanent || (activated && expireAtMillis > nowMillis + 60_000)
    }
}

// MARK: - Local cache

/// Local activation snapshot (`UserDefaults`), mirroring the `native-activation-v1` prefs of
/// the Android app: permanent flag, local-clock expiry, remain text, checked-at, card count.
public final class RelocActivationStore {
    private let defaults: UserDefaults

    private enum Keys {
        static let permanent = "reloc.activation.permanent"
        static let expireAt = "reloc.activation.expireAt"
        static let remainText = "reloc.activation.remainText"
        static let checkedAt = "reloc.activation.checkedAt"
        static let cardCount = "reloc.activation.cardCount"
        static let cardKey = "reloc.activation.cardKey"
        static let everGranted = "reloc.activation.everGranted"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Local-clock millis of the last successful server sync (0 when never synced).
    public var checkedAtMillis: Int64 {
        Int64(defaults.integer(forKey: Keys.checkedAt))
    }

    /// True once this device has ever held a valid license (distinguishes expired from never activated).
    public var everGranted: Bool {
        defaults.bool(forKey: Keys.everGranted)
    }

    public var cardKey: String {
        (defaults.string(forKey: Keys.cardKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func load() -> RelocAuthStatus {
        let permanent = defaults.bool(forKey: Keys.permanent)
        let expireAt = Int64(defaults.integer(forKey: Keys.expireAt))
        let remainText = defaults.string(forKey: Keys.remainText) ?? ""
        let cardCount = defaults.integer(forKey: Keys.cardCount)
        let now = RelocAuthClock.nowMillis()
        let activated = permanent || expireAt > now
        return RelocAuthStatus(
            machineCode: RelocDeviceIdentity.machineCode,
            activated: activated,
            permanent: permanent,
            expireAtMillis: expireAt,
            remainSeconds: 0,
            remainDays: 0,
            remainText: remainText,
            expired: !activated,
            cardCount: cardCount,
            cardKey: cardKey
        )
    }

    public func save(_ status: RelocAuthStatus, cardKey newCardKey: String? = nil) {
        defaults.set(status.permanent, forKey: Keys.permanent)
        defaults.set(Int(status.expireAtMillis), forKey: Keys.expireAt)
        defaults.set(status.remainText, forKey: Keys.remainText)
        defaults.set(Int(RelocAuthClock.nowMillis()), forKey: Keys.checkedAt)
        defaults.set(status.cardCount, forKey: Keys.cardCount)
        if let newCardKey, !newCardKey.isEmpty {
            defaults.set(newCardKey, forKey: Keys.cardKey)
        }
        if status.permanent || status.activated || status.expireAtMillis > 0 {
            defaults.set(true, forKey: Keys.everGranted)
        }
    }

    /// Server explicitly reported "not activated / expired" — drop the cached expiry so the
    /// client stops honouring it, but remember that a grant existed.
    public func markExpired(remainText: String) {
        // NOTE: never infer "had a grant" from `remainText` — the server sends "已过期" even
        // for machine codes that were never redeemed, which must stay `auth_state = none`.
        let hadGrant = everGranted
            || defaults.bool(forKey: Keys.permanent)
            || defaults.integer(forKey: Keys.expireAt) > 0
        defaults.set(false, forKey: Keys.permanent)
        defaults.set(0, forKey: Keys.expireAt)
        defaults.set(remainText, forKey: Keys.remainText)
        defaults.set(Int(RelocAuthClock.nowMillis()), forKey: Keys.checkedAt)
        if hadGrant {
            defaults.set(true, forKey: Keys.everGranted)
        }
    }
}

// MARK: - Redeem outcome

public enum RelocRedeemOutcome: Sendable {
    case success(status: RelocAuthStatus, days: Int, normalizedCard: String)
    case rejected(code: Int, message: String)
    case failure(message: String)
}

// MARK: - API client

/// Card-key API client: `POST /api/authcard/redeem` and `GET /api/authcard/remain`.
/// Both endpoints are anonymous and always answer HTTP 200 — branch on the body `code`.
public final class RelocAuthCardClient {
    private let endpoint: String
    private let session: URLSession

    public init(endpoint: String = RelocActivationConfig.endpoint) {
        self.endpoint = endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 15
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
    }

    public func redeem(cardKey: String, machineCode: String) async -> RelocRedeemOutcome {
        let card = cardKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if card.isEmpty {
            return .rejected(code: 400, message: L10n.tr("activation.error.empty_card"))
        }
        if machineCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(message: L10n.tr("activation.error.identity"))
        }
        guard let url = URL(string: endpoint + RelocActivationConfig.redeemPath) else {
            return .failure(message: L10n.format("activation.error.network", "invalid url"))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: ["cardKey": card, "machineCode": machineCode]
        )
        do {
            let (data, response) = try await session.data(for: request)
            let http = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard let root = Self.jsonObject(data) else {
                return .failure(message: L10n.format("activation.error.invalid_response", http))
            }
            let code = Int(Self.numberValue(root["code"]))
            let message = (root["message"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard code == 200 else {
                return .rejected(
                    code: code,
                    message: message.isEmpty
                        ? L10n.format("activation.error.rejected_generic", code)
                        : message
                )
            }
            guard let payload = root["data"] as? [String: Any] else {
                return .failure(message: L10n.tr("activation.error.no_data"))
            }
            let status = Self.status(from: payload, machineCode: machineCode, nowMillis: RelocAuthClock.nowMillis())
            let days = Int(Self.numberValue(payload["days"]))
            let echoed = (payload["cardKey"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .success(status: status, days: days, normalizedCard: echoed.isEmpty ? card : echoed)
        } catch {
            return .failure(message: Self.describe(error))
        }
    }

    /// Query remaining validity. Returns `nil` on network/parse failure (caller keeps its cache).
    public func remain(machineCode: String) async -> RelocAuthStatus? {
        let code = machineCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return nil }
        var components = URLComponents(string: endpoint + RelocActivationConfig.remainPath)
        components?.queryItems = [URLQueryItem(name: "machineCode", value: code)]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            guard let root = Self.jsonObject(data) else { return nil }
            guard Int(Self.numberValue(root["code"])) == 200 else { return nil }
            guard let payload = root["data"] as? [String: Any] else { return nil }
            return Self.status(from: payload, machineCode: code, nowMillis: RelocAuthClock.nowMillis())
        } catch {
            return nil
        }
    }

    // MARK: Parsing helpers

    private static func jsonObject(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func numberValue(_ raw: Any?) -> Int64 {
        if let number = raw as? NSNumber { return number.int64Value }
        if let text = raw as? String, let value = Int64(text) { return value }
        return 0
    }

    private static func status(from data: [String: Any], machineCode: String, nowMillis: Int64) -> RelocAuthStatus {
        let permanent = data["permanent"] as? Bool ?? false
        let activated = data["activated"] as? Bool ?? false
        let remainSeconds = numberValue(data["remainSeconds"])
        let expired = data["expired"] as? Bool ?? !activated
        // "now + remainSeconds" — same clock as `isValid(at:)`, so a skewed device clock is harmless.
        let expireAt = (permanent || remainSeconds <= 0) ? 0 : nowMillis + remainSeconds * 1000
        let remainDays = Int(numberValue(data["remainDays"]))
        let cardCount = Int(numberValue(data["cardCount"]))
        let remainText = (data["remainText"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let echoedMachine = (data["machineCode"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return RelocAuthStatus(
            machineCode: echoedMachine.isEmpty ? machineCode : echoedMachine,
            activated: activated,
            permanent: permanent,
            expireAtMillis: expireAt,
            remainSeconds: remainSeconds,
            remainDays: remainDays,
            remainText: remainText,
            expired: expired,
            cardCount: cardCount,
            cardKey: cardKey(from: data)
        )
    }

    /// Accepts both `cardKey` and a `cards` array of strings / objects.
    private static func cardKey(from data: [String: Any]) -> String {
        if let direct = data["cardKey"] as? String {
            let trimmed = direct.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let cards = data["cards"] as? [Any] {
            for item in cards {
                if let text = item as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
                if let dict = item as? [String: Any], let text = dict["cardKey"] as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }
        return ""
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        let text = ns.localizedDescription.isEmpty ? "\(error)" : ns.localizedDescription
        return L10n.format("activation.error.network", text)
    }
}

// MARK: - Formatting

public enum RelocActivationFormat {
    /// Countdown text: days/hours, hours/minutes, minutes/seconds or seconds.
    public static func countdown(millis: Int64) -> String {
        if millis <= 0 { return L10n.tr("activation.status.expired") }
        let totalSeconds = millis / 1000
        let days = totalSeconds / 86_400
        let hours = (totalSeconds % 86_400) / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        if days > 0 {
            return L10n.format("activation.remain.days_hours", Int(days), Int(hours))
        }
        if hours > 0 {
            return L10n.format("activation.remain.hours_minutes", Int(hours), Int(minutes))
        }
        if minutes > 0 {
            return L10n.format("activation.remain.minutes_seconds", Int(minutes), Int(seconds))
        }
        return L10n.format("activation.remain.seconds", Int(seconds))
    }
}
