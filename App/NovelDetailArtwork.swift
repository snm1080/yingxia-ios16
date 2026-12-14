import SwiftUI
import Perception

struct NovelPageBackground: View {
    let image: CGImage?
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        ZStack {
            Color(white: colorScheme == .dark ? 0.05 : 0.97)
            if let image {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
                    .blur(radius: 90, opaque: true).saturation(1.2).opacity(0.28)
                    .transition(.opacity)
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct NovelPhoneCover: View {
    let image: CGImage?
    let height: CGFloat
    let fills: Bool
    var body: some View {
        Color.clear.frame(height: height)
            .overlay(alignment: .top) {
                if let image {
                    if fills {
                        Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
                            .frame(height: height, alignment: .top)
                    } else {
                        ZStack {
                            Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
                                .blur(radius: 60, opaque: true).saturation(1.2).opacity(0.7)
                            Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .shadow(color: .black.opacity(0.5), radius: 24, y: 12)
                                .padding(.top, 90).padding(.bottom, height * 0.36)
                        }
                        .frame(height: height)
                    }
                }
            }
            .overlay {
                ZStack {
                    // The status bar and Back stay readable over a light cover.
                    LinearGradient(stops: [.init(color: .black.opacity(0.35), location: 0), .init(color: .clear, location: 0.2)],
                                   startPoint: .top, endPoint: .bottom)
                    LinearGradient(stops: [.init(color: .clear, location: 0.4), .init(color: .black.opacity(0.55), location: 0.7),
                                           .init(color: .black.opacity(0.85), location: 1)], startPoint: .top, endPoint: .bottom)
                }
            }
            .clipped()
            .mask {
                LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.9), .init(color: .clear, location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
            .animation(.easeInOut(duration: 0.4), value: image != nil)
            .accessibilityHidden(true)
    }
}

struct NovelPlateLabel: View {
    let symbol: String
    let caption: String
    var on = false
    var tint: Color = Brand.rose
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: on ? symbol + ".fill" : symbol)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(on ? AnyShapeStyle(tint) : AnyShapeStyle(.primary))
                .frame(width: 48, height: 48)
                .glassOrFill(.regular.interactive(), Color.primary.opacity(0.07), in: Circle())
            Text(caption).font(.caption).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(minWidth: 62)
        .contentShape(Rectangle())
    }
}

