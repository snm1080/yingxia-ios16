#if os(iOS)
import SwiftUI

/// Palette completion only invalidates this background, never lyrics, transport
/// or gesture hosting controllers. Only the color layers receive the fade.
struct MusicNowPlayingBackdrop: View {
    let url: URL?
    @State private var tint = Color(white: 0.24)

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                tint.blend(with: .black, by: 0.4)
                    .animation(.appFade(), value: tint)
                PosterImage(url: url, symbol: "music.note")
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .scaleEffect(1.06).blur(radius: 7)
                LinearGradient(colors: [tint.blend(with: .black, by: 0.4).opacity(0.45), .black.opacity(0.73)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .animation(.appFade(), value: tint)
            }.clipped()
        }
        .allowsHitTesting(false).accessibilityHidden(true)
        .task(id: url) {
            guard let url else { tint = Color(white: 0.24); return }
            guard let color = await PosterPalette.average(url), !Task.isCancelled else { return }
            tint = color
        }
    }
}
#endif
