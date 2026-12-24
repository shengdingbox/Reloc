import AppIntents
import SwiftUI

@main
struct RelocApp: App {
    @ObservedObject private var viewModel = RelocViewModel.shared

    init() {
        RelocAppShortcuts.updateAppShortcutParameters()
        RelocViewModel.applyLayoutDirection(isRTL: RelocViewModel.shared.appLanguage.isRTL)
    }

    var body: some Scene {
        let isRTL = viewModel.appLanguage.isRTL
        WindowGroup {
            ContentView(viewModel: viewModel)
                .id(isRTL)
                .tint(RelocTheme.accent)
                .preferredColorScheme(viewModel.appearanceMode.colorScheme)
                .environment(\.locale, viewModel.appLanguage.locale)
                .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                .onAppear {
                    RelocViewModel.applyLayoutDirection(isRTL: isRTL)
                }
                .onOpenURL { url in
                    viewModel.handleIncomingURL(url)
                }
        }
    }
}

struct ContentView: View {
    @ObservedObject var viewModel: RelocViewModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView(selection: $viewModel.selectedTab) {
            MapPickerView(viewModel: viewModel, switchToConfig: { viewModel.selectedTab = 1 })
                .tabItem {
                    Label(L10n.tr("tab.location"), systemImage: "location.north.circle.fill")
                }
                .tag(0)

            ConfigurationView(viewModel: viewModel)
                .tabItem {
                    Label(L10n.tr("tab.settings"), systemImage: "gearshape.fill")
                }
                .tag(1)

            ProtocolLogsView(viewModel: viewModel)
                .tabItem {
                    Label(L10n.tr("tab.logs"), systemImage: "waveform.path.ecg")
                }
                .tag(2)
        }
        // System tab bars are hidden on each tab root; the floating capsule bar is inset at
        // the bottom so every tab's content keeps its safe area above it.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            RelocFloatingTabBar(selection: $viewModel.selectedTab)
                .frame(maxWidth: 520)
                .padding(.horizontal, 20)
                .padding(.bottom, 6)
        }
        .onAppear {
            viewModel.processPendingInboxFiles()
        }
        .relocOnChange(of: scenePhase) { phase in
            if phase == .active {
                viewModel.processPendingInboxFiles()
            }
        }
        .alert(L10n.tr("common.alert.title"), isPresented: Binding(
            get: { viewModel.alertMessage != nil },
            set: { if !$0 { viewModel.alertMessage = nil } }
        )) {
            Button(L10n.tr("common.ok"), role: .cancel) {
                viewModel.alertMessage = nil
            }
        } message: {
            Text(viewModel.alertMessage ?? "")
        }
        .sheet(isPresented: $viewModel.isActivationSheetPresented) {
            ActivationSheet(viewModel: viewModel)
        }
    }
}
