import SwiftUI

/// Liquid Glass on iOS 26+, native materials on iOS 17–25.
/// All custom surfaces go through these helpers so the UI stays consistent
/// with the system instead of inventing its own styling.
extension View {
    /// Floating bar / panel background (bottom address bar, find bar).
    @ViewBuilder
    func glassBarBackground(cornerRadius: CGFloat = 20) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            self.background(.bar, in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }

    /// Capsule surface (toast, address field).
    @ViewBuilder
    func glassCapsuleBackground() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: Capsule())
        } else {
            self.background(.ultraThinMaterial, in: Capsule())
        }
    }

    /// Rounded-tile surface (start-page bookmark tiles).
    @ViewBuilder
    func glassTileBackground(cornerRadius: CGFloat = 14) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(),
                             in: RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            self.background(.quaternary,
                            in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }
}

extension Button {
    /// Glass button style on iOS 26+, plain native style before that.
    @ViewBuilder
    func glassButtonStyle() -> some View {
        if #available(iOS 26.0, *) {
            self.buttonStyle(.glass)
        } else {
            self.buttonStyle(.plain)
        }
    }
}
