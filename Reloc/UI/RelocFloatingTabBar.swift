import SwiftUI

/// Floating capsule tab bar replacing the system `TabView` tab bar.
///
/// The system bar is hidden on each tab root (`.toolbar(.hidden, for: .tabBar)`) and this
/// translucent pill is overlaid at the bottom through `.safeAreaInset`, so the map stays
/// visible behind it while the selected tab gets a highlighted capsule + accent colours.
struct RelocFloatingTabBar: View {
    @Binding var selection: Int
    @Namespace private var selectionNamespace

    private struct Item: Identifiable {
        let id: Int
        let titleKey: String
        let systemImage: String
    }

    private static let items: [Item] = [
        Item(id: 0, titleKey: "tab.location", systemImage: "location.north.fill"),
        Item(id: 1, titleKey: "tab.settings", systemImage: "gearshape.fill"),
        Item(id: 2, titleKey: "tab.logs", systemImage: "waveform.path.ecg"),
    ]

    /// Total visual height including the outer paddings used by `ContentView`.
    static let preferredHeight: CGFloat = 68

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Self.items) { item in
                itemButton(item)
            }
        }
        .padding(5)
        .background(
            Capsule(style: .continuous)
                .fill(.ultraThinMaterial)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.34), Color.white.opacity(0.06)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.8
                )
        )
        .shadow(color: .black.opacity(0.22), radius: 16, y: 8)
        .frame(height: Self.preferredHeight)
    }

    @ViewBuilder
    private func itemButton(_ item: Item) -> some View {
        let isSelected = selection == item.id
        Button {
            guard !isSelected else { return }
            RelocTheme.hapticLight()
            withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                selection = item.id
            }
        } label: {
            VStack(spacing: 3) {
                ZStack {
                    if isSelected {
                        Circle()
                            .fill(RelocTheme.accent)
                            .frame(width: 30, height: 30)
                    }
                    Image(systemName: item.systemImage)
                        .font(.system(size: isSelected ? 14 : 19, weight: .semibold))
                        .foregroundStyle(isSelected ? Color.white : Color.primary.opacity(0.92))
                }
                .frame(height: 30)

                Text(L10n.tr(item.titleKey))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isSelected ? RelocTheme.accent : Color.primary.opacity(0.92))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(0.10))
                        .matchedGeometryEffect(id: "reloc.floatingTab.selection", in: selectionNamespace)
                }
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(L10n.tr(item.titleKey)))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }
}

extension View {
    /// Inserts the floating capsule tab bar at the bottom of this tab's content **and**
    /// reserves its height in the content's safe area, so bottom cards / lists stop above it.
    ///
    /// Must be applied on each tab root: `.safeAreaInset` on the enclosing `TabView` renders
    /// the bar but does not inset the pages (the bottom location card stayed underneath).
    func relocFloatingTabBar(selection: Binding<Int>) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            RelocFloatingTabBar(selection: selection)
                .frame(maxWidth: 520)
                .padding(.horizontal, 20)
                .padding(.bottom, 6)
        }
    }
}
