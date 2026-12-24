import SwiftUI
import UIKit

/// Card-key activation sheet: shows the cached validity, redeems a card key and refreshes
/// remaining time from the server. Mirrors the activation page of the Android app.
struct ActivationSheet: View {
    @ObservedObject var viewModel: RelocViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var cardKey = ""
    @State private var isSubmitting = false
    @State private var isRefreshing = false
    @State private var notice: String?
    @State private var noticeIsError = false
    @FocusState private var cardFieldFocused: Bool

    private var trimmedCardKey: String {
        cardKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(alignment: .top, spacing: 12) {
                        SettingsIconBadge(
                            systemName: viewModel.isActivated ? "checkmark.seal.fill" : "key.fill",
                            color: viewModel.isActivated ? RelocTheme.emerald : RelocTheme.amber
                        )
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L10n.tr("activation.current_status"))
                                .font(.subheadline.weight(.semibold))
                            Text(viewModel.activationSummaryText)
                                .font(.title3.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(viewModel.isActivated ? RelocTheme.emerald : .primary)
                        }
                    }
                    .padding(.vertical, 2)
                }

                Section {
                    TextField(L10n.tr("activation.field.placeholder"), text: $cardKey)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .focused($cardFieldFocused)
                        .onSubmit { submit() }
                        .environment(\.layoutDirection, .leftToRight)

                    HStack(spacing: 12) {
                        Button {
                            RelocTheme.hapticLight()
                            if let pasted = UIPasteboard.general.string {
                                cardKey = Self.normalizeInput(pasted)
                            }
                        } label: {
                            Label(L10n.tr("activation.action.paste"), systemImage: "doc.on.clipboard")
                        }
                        .buttonStyle(.bordered)

                        Spacer()

                        Button {
                            submit()
                        } label: {
                            if isSubmitting {
                                HStack(spacing: 6) {
                                    ProgressView()
                                    Text(L10n.tr("activation.action.activating"))
                                }
                            } else {
                                Text(L10n.tr("activation.action.activate"))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isSubmitting || trimmedCardKey.isEmpty)
                    }
                } header: {
                    Text(L10n.tr("activation.section.card"))
                }

                if let notice {
                    Section {
                        Text(notice)
                            .font(.subheadline)
                            .foregroundStyle(noticeIsError ? RelocTheme.crimson : RelocTheme.emerald)
                    }
                }

                Section {
                    Button {
                        refresh()
                    } label: {
                        HStack {
                            Label {
                                Text(isRefreshing
                                    ? L10n.tr("activation.action.refreshing")
                                    : L10n.tr("activation.action.refresh"))
                            } icon: {
                                SettingsIconBadge(systemName: "arrow.clockwise", color: RelocTheme.accent)
                            }
                            Spacer()
                            if isRefreshing {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isRefreshing || isSubmitting)
                } footer: {
                    Text(L10n.tr("activation.footer"))
                }

                Section {
                    HStack {
                        Text(L10n.tr("activation.machine_code"))
                        Spacer()
                        Text(RelocDeviceIdentity.machineCode)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .environment(\.layoutDirection, .leftToRight)
                    }
                } footer: {
                    Text(L10n.tr("activation.machine_code.footer"))
                }
            }
            .navigationTitle(L10n.tr("activation.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("common.close")) { dismiss() }
                }
            }
            .onAppear {
                if trimmedCardKey.isEmpty {
                    cardFieldFocused = true
                }
            }
        }
    }

    private func submit() {
        let card = trimmedCardKey
        guard !card.isEmpty, !isSubmitting else { return }
        cardFieldFocused = false
        notice = nil
        isSubmitting = true
        Task { @MainActor in
            let outcome = await viewModel.redeemActivation(cardKey: card)
            isSubmitting = false
            switch outcome {
            case let .success(_, days, normalizedCard):
                noticeIsError = false
                if days < 0 {
                    notice = L10n.format("activation.result.redeem_success_permanent", normalizedCard)
                } else {
                    notice = L10n.format("activation.result.redeem_success", normalizedCard, days)
                }
                cardKey = ""
                RelocTheme.hapticSuccess()
            case let .rejected(_, message):
                noticeIsError = true
                notice = message
            case let .failure(message):
                noticeIsError = true
                notice = message
            }
        }
    }

    private func refresh() {
        guard !isRefreshing, !isSubmitting else { return }
        notice = nil
        isRefreshing = true
        Task { @MainActor in
            let fresh = await viewModel.refreshActivationStatus()
            isRefreshing = false
            if let fresh {
                noticeIsError = false
                let valid = fresh.isValid(at: RelocAuthClock.nowMillis())
                notice = valid
                    ? L10n.format("activation.result.refresh_success", viewModel.activationSummaryText)
                    : L10n.tr("activation.status.none")
            } else {
                noticeIsError = true
                notice = L10n.tr("activation.result.refresh_failed")
            }
        }
    }

    /// Uppercase + strip separators; re-group into 4-4-4-4 when it looks like a full 16-char key.
    private static func normalizeInput(_ raw: String) -> String {
        let upper = raw.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = upper.filter { $0.isLetter || $0.isNumber }
        guard compact.count == 16 else { return upper }
        var groups: [String] = []
        var index = compact.startIndex
        while index < compact.endIndex {
            let next = compact.index(index, offsetBy: 4, limitedBy: compact.endIndex) ?? compact.endIndex
            groups.append(String(compact[index..<next]))
            index = next
        }
        return groups.joined(separator: "-")
    }
}
