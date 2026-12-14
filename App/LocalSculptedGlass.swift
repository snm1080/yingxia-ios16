import SwiftUI

#if os(iOS)
private struct LocalSourceGlassKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var localSourceGlass: Bool {
        get { self[LocalSourceGlassKey.self] }
        set { self[LocalSourceGlassKey.self] = newValue }
    }
}

/// One live material for the entire source panel. Child buttons share its
/// translucent canvas and add only small static highlights and shape shadows.
struct LocalSculptedGlassSurface: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    var radius: CGFloat = 26
    var inset = false
    var selected = false
    var panel = false

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.background {
            ZStack {
                if opaque {
                    shape.fill(Color(uiColor: panel ? .secondarySystemGroupedBackground : .tertiarySystemGroupedBackground))
                } else if panel {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(LinearGradient(colors: [
                        .white.opacity(dark ? 0.16 : 0.54), .white.opacity(dark ? 0.025 : 0.13),
                        .white.opacity(dark ? 0.07 : 0.27)
                    ], startPoint: .topLeading, endPoint: .bottomTrailing))
                } else {
                    shape.fill(LinearGradient(colors: [
                        .white.opacity(dark ? (inset ? 0.045 : 0.17) : (inset ? 0.16 : 0.72)),
                        .white.opacity(dark ? 0.035 : 0.30)
                    ], startPoint: inset ? .bottomTrailing : .topLeading, endPoint: inset ? .topLeading : .bottomTrailing))
                }
                if selected { shape.fill(Color.accentColor.opacity(dark ? 0.22 : 0.13)) }
            }
            .shadow(color: .black.opacity(dark ? 0.35 : 0.16), radius: panel ? 22 : (inset ? 1 : 4),
                    x: panel ? 7 : (inset ? 0 : 3), y: panel ? 12 : (inset ? 1 : 4))
            .shadow(color: .white.opacity(dark ? 0.08 : 0.62), radius: panel ? 8 : (inset ? 0 : 3),
                    x: panel ? -4 : -2, y: panel ? -5 : -2)
            .allowsHitTesting(false)
        }
        .overlay {
            ZStack {
            shape.strokeBorder(LinearGradient(stops: [
                .init(color: .white.opacity(dark ? 0.42 : 0.96), location: 0),
                .init(color: .white.opacity(dark ? 0.07 : 0.22), location: 0.42),
                .init(color: .black.opacity(dark ? 0.36 : 0.13), location: 0.72),
                .init(color: .white.opacity(dark ? 0.18 : 0.74), location: 1)
            ], startPoint: inset ? .bottomTrailing : .topLeading, endPoint: inset ? .topLeading : .bottomTrailing), lineWidth: 1)
            if contrast == .increased { shape.strokeBorder(Color.primary.opacity(0.6), lineWidth: 1.5) }
            if inset {
                shape.strokeBorder(.black.opacity(dark ? 0.34 : 0.12), lineWidth: 2)
                    .offset(y: 1).mask(shape)
            } else {
                shape.inset(by: 2).strokeBorder(.white.opacity(dark ? 0.07 : 0.26), lineWidth: 0.7)
            }
            }.allowsHitTesting(false)
        }
        .contentShape(shape)
    }
}

struct LocalSourceGlassButtonStyle: ButtonStyle {
    var selected = false
    var radius: CGFloat = 16
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(LocalSculptedGlassSurface(radius: radius, inset: configuration.isPressed, selected: selected))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .opacity(enabled ? (configuration.isPressed ? 0.82 : 1) : 0.45)
            .animation(reduceMotion ? .appFade(duration: 0.1) : .appPress(pressed: configuration.isPressed), value: configuration.isPressed)
    }
}

private struct LocalSourceButton: ViewModifier {
    @Environment(\.localSourceGlass) private var sourcePanel
    let selected: Bool
    func body(content: Content) -> some View {
        if sourcePanel { content.buttonStyle(LocalSourceGlassButtonStyle(selected: selected)) }
        else { content.buttonStyle(LiftButtonStyle()) }
    }
}
#endif

extension View {
    @ViewBuilder func localSourceButton(selected: Bool = false) -> some View {
        #if os(iOS)
        modifier(LocalSourceButton(selected: selected))
        #else
        tileButton()
        #endif
    }
}
