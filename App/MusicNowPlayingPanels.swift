#if !os(tvOS)
import SwiftUI
import Perception
import TVCore

/// Centered lyrics remain part of the iPhone player. Timed lines follow playback until the
/// listener scrolls to read ahead; tapping a line seeks and resumes following.
struct MusicNowPlayingLyrics: View {
    @Environment(Store.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var dragging = false
    @State private var followsPlayback = true
    @State private var returnRevision = 0
    var showsTranslation = true
    var centered = false
    var compact = false
    #if os(macOS)
    private let baseSize: CGFloat = 32, baseTranslation: CGFloat = 18, baseSpacing: CGFloat = 30
    #else
    private let baseSize: CGFloat = 24, baseTranslation: CGFloat = 14, baseSpacing: CGFloat = 20
    #endif
    private var size: CGFloat { compact ? baseSize - 3 : baseSize }
    private var lineSpacing: CGFloat { compact ? 16 : baseSpacing }
    private var anchor: UnitPoint { centered ? .center : UnitPoint(x: 0.5, y: 0.3) }

    var body: some View {
        WithPerceptionTracking {
            let music = store.music
            if let lyrics = music.lyrics, !lyrics.lines.isEmpty {
                GeometryReader { geometry in
                    ScrollViewReader { reader in
                        WithPerceptionTracking {
                            ScrollView(showsIndicators: false) {
                                Group {
                                    // Ordinary songs have a bounded number of lyric lines. Lay
                                    // out their targets together so restoring into the middle
                                    // never depends on a distant lazy row being created first.
                                    if lyrics.lines.count <= 400 {
                                        VStack(alignment: centered ? .center : .leading, spacing: lineSpacing) {
                                            lyricContent(lyrics, reader: reader)
                                        }
                                    } else {
                                        LazyVStack(alignment: centered ? .center : .leading, spacing: lineSpacing) {
                                            lyricContent(lyrics, reader: reader)
                                        }
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, centered ? max(20, geometry.size.height / 2 - 30) : 28)
                                .background {
                                    GeometryReader { content in
                                        Color.clear.preference(key: MusicLyricsContentSize.self, value: content.size)
                                    }
                                }
                            }
                            .simultaneousGesture(DragGesture(minimumDistance: 8).updating($dragging) { _, dragging, _ in dragging = true }
                                .onChanged { _ in followsPlayback = false })
                            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.12),
                                                         .init(color: .black, location: 0.86), .init(color: .clear, location: 1)],
                                                 startPoint: .top, endPoint: .bottom))
                            .task(id: lyrics) {
                                followsPlayback = true
                                guard !dragging else { return }
                                reader.scrollTo(music.currentLyric ?? 0, anchor: anchor)
                            }
                            .onPreferenceChange(MusicLyricsContentSize.self) { size in
                                // The initial clock/lyrics can arrive before layout. Recenter
                                // from the current clock once real targets have geometry;
                                // ordinary time ticks do not change this size preference.
                                guard size.height > 0, !dragging, followsPlayback else { return }
                                reader.scrollTo(music.currentLyric ?? 0, anchor: anchor)
                            }
                            .appOnChange(of: geometry.size) { _, _ in
                                guard !dragging, followsPlayback else { return }
                                reader.scrollTo(music.currentLyric ?? 0, anchor: anchor)
                            }
                            .appOnChange(of: music.currentLyric) { _, index in
                                guard !dragging, followsPlayback else { return }
                                withAnimation(reduceMotion || music.seekingTo != nil ? nil : .appSmooth(duration: 0.45)) {
                                    reader.scrollTo(index ?? 0, anchor: anchor)
                                }
                            }
                            .appOnChange(of: music.timelineRevision) { _, _ in
                                // A scrubber/remote seek resumes following immediately, even
                                // within one line or back into the intro before the first line.
                                followsPlayback = true; returnRevision += 1
                                guard !dragging else { return }
                                reader.scrollTo(music.currentLyric ?? 0, anchor: anchor)
                            }
                            .appOnChange(of: dragging) { _, isDragging in
                                if !isDragging {
                                    returnRevision += 1
                                    if followsPlayback { reader.scrollTo(music.currentLyric ?? 0, anchor: anchor) }
                                }
                            }
                            .task(id: returnRevision) {
                                guard !followsPlayback else { return }
                                try? await Task.sleep(for: .seconds(4))
                                guard !Task.isCancelled, !dragging else { return }
                                followsPlayback = true
                                withAnimation(reduceMotion ? nil : .appSmooth(duration: 0.45)) {
                                    reader.scrollTo(music.currentLyric ?? 0, anchor: anchor)
                                }
                            }
                        }
                    }
                }
                .accessibilityIdentifier("music.nowPlaying.lyrics")
            } else if music.lyricsLoading || music.busy {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "music.note").font(.system(size: 25)).foregroundStyle(.white.opacity(0.4))
                    Text(L10n.text("No Lyrics")).font(.system(size: 16, weight: .medium)).foregroundStyle(.white.opacity(0.6))
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder private func lyricContent(_ lyrics: MusicLyrics, reader: ScrollViewProxy) -> some View {
        ForEach(Array(lyrics.lines.enumerated()), id: \.offset) { index, line in
            WithPerceptionTracking {
                lyricLine(line, index: index, synced: lyrics.synced, active: store.music.currentLyric) {
                    guard lyrics.synced else { return }
                    store.music.seek(toLyric: line); followsPlayback = true
                    withAnimation(reduceMotion ? nil : .appSmooth(duration: 0.5)) { reader.scrollTo(index, anchor: anchor) }
                }
            }
            // Register the target outside the observation wrapper as well for
            // the lazy fallback used by unusually long lyric documents.
            .id(index)
        }
        Text(L10n.text("Lyrics from %@", lyrics.platform.name))
            .font(.caption2).foregroundStyle(.white.opacity(0.3)).padding(.top, 8)
    }

    private func lyricLine(_ line: MusicLyricLine, index: Int, synced: Bool, active: Int?, seek: @escaping () -> Void) -> some View {
        let selected = !synced || index == active
        let distance = active.map { abs($0 - index) } ?? 1
        return VStack(alignment: centered ? .center : .leading, spacing: 5) {
            Text(line.text.isEmpty ? "♪" : line.text).font(.system(size: size, weight: selected ? .bold : .medium))
                .fixedSize(horizontal: false, vertical: true)
            if showsTranslation, let translation = line.translation, !translation.isEmpty {
                Text(translation).font(.system(size: compact ? 12 : baseTranslation, weight: .medium)).foregroundStyle(.white.opacity(selected ? 0.72 : 0.46))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if showsTranslation, let romanization = line.romanization, !romanization.isEmpty,
               romanization != line.text, romanization != line.translation {
                Text(romanization).font(.system(size: compact ? 11 : baseTranslation, weight: .regular))
                    .foregroundStyle(.white.opacity(selected ? 0.64 : 0.4))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(centered ? .center : .leading)
        .foregroundStyle(.white.opacity(selected ? 1 : distance == 1 ? 0.4 : 0.24))
        .blur(radius: centered && synced && !selected ? (distance > 1 ? 1.2 : 0.45) : 0)
        .scaleEffect(selected ? 1 : 0.96)
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: selected)
        .contentShape(Rectangle()).onTapGesture(perform: seek)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(synced ? .isButton : [])
        .accessibilityAddTraits(selected && synced ? .isSelected : [])
        .accessibilityHint(synced ? "轻点从此句播放" : "")
    }
}

private struct MusicLyricsContentSize: PreferenceKey {
    static var defaultValue: CGSize { .zero }
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
}

/// The playback queue; tapping a row plays it and the trailing control removes
/// only that occurrence, including duplicate songs.
struct MusicUpNext: View {
    @Environment(Store.self) private var store

    var body: some View {
        WithPerceptionTracking {
            let music = store.music
            let queue = music.queue
            let entries = queue.map { Array($0.tracks.enumerated()) } ?? []
            if entries.isEmpty {
                AppContentUnavailableView(L10n.text("Nothing Up Next"), systemImage: "list.bullet",
                                       description: Text(L10n.text("Play a song from search results, an album or a playlist, and the songs after it play next.")))
            } else {
                ScrollView(showsIndicators: false) {
                    WithPerceptionTracking {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            WithPerceptionTracking {
                                Text("播放列表").font(.headline).padding(.bottom, 6)
                                ForEach(entries, id: \.offset) { index, track in
                                    WithPerceptionTracking {
                                        HStack(spacing: 4) {
                                            Button { music.jump(to: index) } label: {
                                                HStack(spacing: 12) {
                                                    MusicArtwork(url: track.artwork, size: 44)
                                                    VStack(alignment: .leading, spacing: 2) {
                                                        HStack(spacing: 6) {
                                                            if index == queue?.index {
                                                                Image(systemName: "speaker.wave.2.fill").font(.caption)
                                                            }
                                                            Text(track.title).font(.body.weight(.medium)).lineLimit(1)
                                                        }
                                                        Text(track.artistLine).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                                    }
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                    if let duration = track.duration {
                                                        Text(MusicTime.text(duration)).font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                                                    }
                                                }
                                                .padding(.vertical, 6)
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityAddTraits(index == queue?.index ? .isSelected : [])
                                            Button(role: .destructive) {
                                                music.removeFromQueue(at: index, expectedTracks: queue?.tracks ?? [])
                                            } label: {
                                                Image(systemName: "trash")
                                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel("从播放列表移除\(track.title)")
                                            .accessibilityIdentifier("music.queue.remove.\(index)")
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 12)
                    }
                }
            }
        }
    }
}
#endif
