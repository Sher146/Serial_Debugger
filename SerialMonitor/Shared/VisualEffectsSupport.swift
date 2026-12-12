import AppKit
import SwiftUI

struct SessionSidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// P2 中唯一允许使用 macOS 26 可用性判断的位置。
struct GlassContainerModifier: ViewModifier {
    let cornerRadius: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }
}

extension View {
    func sessionGlass(cornerRadius: CGFloat = DesignTokens.containerCornerRadius) -> some View {
        modifier(GlassContainerModifier(cornerRadius: cornerRadius))
    }

    func sessionStateAnimation<V: Equatable>(_ value: V) -> some View {
        animation(.easeInOut(duration: 0.18), value: value)
    }
}

struct SessionToolbarLeadingSpace: ToolbarContent {
    @ToolbarContentBuilder
    var body: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.flexible, placement: .primaryAction)
        } else {
            ToolbarItem(placement: .automatic) { Spacer() }
        }
    }
}

extension AppAppearance {
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

/// `preferredColorScheme(nil)` keeps the previous environment after leaving an
/// explicit mode, so system mode mirrors the current system scheme instead.
private struct PreferredColorSchemeModifier: ViewModifier {
    let appearance: AppAppearance
    @State private var systemScheme: ColorScheme = Self.initialSystemScheme()

    func body(content: Content) -> some View {
        content
            .preferredColorScheme(appearance.colorScheme ?? systemScheme)
            .onReceive(
                DistributedNotificationCenter.default().publisher(
                    for: Notification.Name("AppleInterfaceThemeChangedNotification")
                )
            ) { _ in
                systemScheme = Self.currentSystemScheme()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                systemScheme = Self.currentSystemScheme()
            }
            .onAppear { systemScheme = Self.currentSystemScheme() }
    }

    private static func initialSystemScheme() -> ColorScheme {
        UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" ? .dark : .light
    }

    private static func currentSystemScheme() -> ColorScheme {
        NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }
}

extension View {
    func sessionPreferredColorScheme(_ appearance: AppAppearance) -> some View {
        modifier(PreferredColorSchemeModifier(appearance: appearance))
    }
}
