import SwiftUI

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

extension ToolbarContent {
    @ToolbarContentBuilder
    func sessionStatusToolbarBackground() -> some ToolbarContent {
        if #available(macOS 26.0, *) {
            self.sharedBackgroundVisibility(.hidden)
                .sessionPrimaryToolbarVisibility()
        } else {
            self
        }
    }

    @ToolbarContentBuilder
    func sessionPrimaryToolbarVisibility() -> some ToolbarContent {
        if #available(macOS 26.1, *) {
            self.visibilityPriority(.high)
        } else {
            self
        }
    }
}
