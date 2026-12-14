import SwiftUI
import Perception
import TVCore
import UniformTypeIdentifiers

extension View {
    /// The music player panel under a page, while a song is loaded.
    func musicPlayerInset() -> some View { modifier(MusicPlayerInset()) }
}

private struct MusicPlayerInset: ViewModifier {
    @Environment(Store.self) private var store
    @Environment(\.horizontalSizeClass) private var sizeClass
    #if os(iOS)
    @Environment(\.usesLocalDock) private var localDock
    #endif
    func body(content: Content) -> some View {
        WithPerceptionTracking {
            #if os(tvOS) || os(macOS)
            // The remote could only reach a bottom panel through every result above it; Apple TV has
            // the Now Playing card at the top of the page and the full-screen player instead. The Mac's
            // bar floats over every page (`MusicMacBar`, in RootView).
            content
            #else
            content.safeAreaInset(edge: .bottom, spacing: 0) {
                WithPerceptionTracking {
                    if !localDock && store.music.showsStrip(videoPlaying: store.playing != nil) {
                        #if os(iOS)
                        if sizeClass == .compact {
                            // A phone has Music's strip: in the tab bar's accessory slot where the system has
                            // one (it is drawn there, not here), otherwise floating just above the bar.
                            if !MusicAccessory.used(compact: true) {
                                MusicMiniPlayer().frame(height: 56)
                                    .glassSurface(.regular.interactive(), in: Capsule())
                                    .padding(.horizontal, Layout.gutter).padding(.bottom, 8)
                            }
                        } else {
                            MusicNowPlaying().padding(.horizontal, Layout.gutter).padding(.bottom, 10)
                        }
                        #else
                        MusicNowPlaying().padding(.horizontal, Layout.gutter).padding(.bottom, 10)
                        #endif
                    }
                }
            }
            #endif
        }
    }
}

/// A spinner while a channel is found, bars while sound plays.
/// In a fixed square: the symbols differ in width, and a row would shift as they change.
struct MusicActivityMark: View {
    @Environment(Store.self) private var store
    var body: some View {
        WithPerceptionTracking {
            Group {
                if store.music.busy { ProgressView().controlSize(.small) }
                else if store.music.phase == .playing { Image(systemName: "waveform").foregroundStyle(Brand.accent).appVariableColor() }
                else if store.music.failure != nil { Image(systemName: "exclamationmark.circle").foregroundStyle(Brand.amber) }
                else { Image(systemName: "speaker.wave.2.fill").foregroundStyle(.secondary) }
            }
            .frame(width: 24, height: 24)
        }
    }
}

enum MusicTime {
    static func text(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "--:--" }
        let total = Int(max(0, seconds).rounded(.down))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// The player panel: the song, the line being sung, progress, the format actually read, controls.
struct MusicNowPlaying: View {
    @Environment(Store.self) private var store
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var showsChannels = false
    @State private var showsLyrics = false
    #if os(iOS)
    @State private var showsMore = false
    #endif
    @State private var scrubbing: Double?
    #if os(tvOS)
    private let art: CGFloat = 96
    #else
    private let art: CGFloat = 52
    #endif

    var body: some View {
        WithPerceptionTracking {
            let music = store.music
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 14) {
                    Button {
                        #if os(macOS)
                        showsLyrics = true
                        #else
                        // Apple TV's full-screen player; the Now Playing screen on iPad.
                        music.presentsPlayer = true
                        #endif
                    } label: {
                        HStack(spacing: 14) {
                            MusicArtwork(url: music.track?.artwork, size: art)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(music.track?.title ?? "").font(.headline).lineLimit(1)
                                Text([music.track?.artistLine, music.queue.flatMap(queueLine)].compactMap { $0 }.joined(separator: " · "))
                                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    #if os(tvOS)
                    .buttonStyle(.plain)
                    #else
                    .buttonStyle(.plain)
                    #endif
                    .accessibilityHint(L10n.text("Lyrics"))
                    Spacer(minLength: 8)
                    if compact { extras(music) } else { controls(music) }
                }
                lyricLine(music)
                progress(music)
                // A phone gives the title its width and the playback controls a row of their own.
                if compact { controls(music).frame(maxWidth: .infinity) }
                // Its own full-width line, so the format is never cut short beside the controls.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { status(music); Spacer(minLength: 0); source(music) }
                    VStack(alignment: .leading, spacing: 4) { status(music); source(music) }
                }
            }
            .padding(14)
            .contentPanel(cornerRadius: 20)
            .frame(maxWidth: Layout.maxWidth)
            .frame(maxWidth: .infinity)
            .tvFocusSection()
            #if os(iOS)
            .musicMoreDialog(isPresented: $showsMore, showLyrics: { showsLyrics = true }, showChannels: { showsChannels = true })
            #endif
            .sheet(isPresented: $showsChannels) { WithPerceptionTracking { MusicChannelsView() } }
            .sheet(isPresented: $showsLyrics) { WithPerceptionTracking { MusicLyricsView() } }
        }
    }

    private func queueLine(_ queue: MusicQueue) -> String? {
        queue.tracks.count > 1 ? "\(queue.index + 1)/\(queue.tracks.count)" : nil
    }

    /// The line being sung, shown as it changes.
    @ViewBuilder private func lyricLine(_ music: MusicPlaybackSession) -> some View {
        if let lyrics = music.lyrics, lyrics.synced, let index = music.currentLyric, !lyrics.lines[index].text.isEmpty {
            Button { showsLyrics = true } label: {
                Text(lyrics.lines[index].text)
                    .font(.subheadline.weight(.medium)).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(index)
                    .transition(.opacity)
            }
            .buttonStyle(.plain)
            .animation(.easeInOut(duration: 0.25), value: index)
        }
    }

    @ViewBuilder private func status(_ music: MusicPlaybackSession) -> some View {
        Group {
            if let notice = music.notice, music.busy {
                Text(notice).foregroundStyle(Brand.amber)
            } else {
                switch music.phase {
                case .resolving: Text(L10n.text("Finding the best channel…")).foregroundStyle(.secondary)
                case .failed(let message): Text(message).foregroundStyle(Brand.amber)
                default:
                    if let selection = music.selection {
                        HStack(spacing: 6) {
                            Text(selection.probe.format.codec == .unknown ? L10n.text("Quality to be confirmed") : selection.probe.format.label)
                            if selection.degraded { Text("· " + L10n.text("Lossy quality")).foregroundStyle(Brand.amber) }
                            if selection.probe.completeness == .unknown { Text("· " + L10n.text("Length unconfirmed")) }
                        }
                        .foregroundStyle(.secondary)
                    } else {
                        Text(L10n.text("Quality to be confirmed")).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .font(.caption.weight(.medium)).monospacedDigit().lineLimit(2)
    }

    @ViewBuilder private func source(_ music: MusicPlaybackSession) -> some View {
        // Both services ask to be named when their audio plays.
        if music.failure == nil, let provider = music.selection?.candidate.provider {
            if provider == .gdstudio {
                Text(L10n.text("Source: GD Music (music.gdstudio.xyz)")).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            } else if provider == .xinghai {
                Text(L10n.text("Source: Xinghai (yy.zddyr.top)")).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
        }
    }

    private var compact: Bool {
        #if os(iOS)
        sizeClass == .compact
        #else
        false
        #endif
    }

    @ViewBuilder private func controls(_ music: MusicPlaybackSession) -> some View {
        let inQueue = (music.queue?.tracks.count ?? 0) > 1
        HStack(spacing: 8) {
            if inQueue {
                Button { music.previous() } label: { Image(systemName: "backward.fill") }
                    .controlButton().accessibilityLabel(L10n.text("Previous"))
            }
            #if os(tvOS)
            if !inQueue {
                Button { music.skip(by: -15) } label: { Image(systemName: "gobackward.15") }
                    .controlButton().accessibilityLabel(L10n.text("Back 15 Seconds"))
            }
            #endif
            if music.failure != nil {
                Button { music.retry() } label: { Image(systemName: "arrow.clockwise").frame(width: 22) }
                    .controlButton(prominent: true).accessibilityLabel(L10n.text("Retry"))
            } else {
                Button { music.toggle() } label: { Image(systemName: music.isPlaying ? "pause.fill" : "play.fill").frame(width: 22) }
                    .controlButton(prominent: true).disabled(music.phase == .resolving)
                    .accessibilityLabel(L10n.text(music.isPlaying ? "Pause" : "Play"))
            }
            if inQueue {
                Button { music.next() } label: { Image(systemName: "forward.fill") }
                    .controlButton().disabled(!music.canAdvance).accessibilityLabel(L10n.text("Next"))
            }
            #if os(tvOS)
            if !inQueue {
                Button { music.skip(by: 15) } label: { Image(systemName: "goforward.15") }
                    .controlButton().accessibilityLabel(L10n.text("Forward 15 Seconds"))
            }
            #endif
            if !compact {
                Button { showsLyrics = true } label: { Image(systemName: "quote.bubble") }
                    .controlButton().accessibilityLabel(L10n.text("Lyrics"))
                if music.sourceStream != nil {
                    Button { music.openInVideoPlayer() } label: { Image(systemName: "play.rectangle") }
                        .controlButton().accessibilityLabel(L10n.text("Open in Video Player"))
                } else {
                    Button { showsChannels = true } label: { Image(systemName: "antenna.radiowaves.left.and.right") }
                        .controlButton().accessibilityLabel(L10n.text("Channels"))
                }
                Button { music.stop() } label: { Image(systemName: "xmark") }
                    .controlButton().accessibilityLabel(L10n.text("Stop"))
            }
        }
        .labelStyle(.iconOnly)
    }

    /// On a phone: lyrics, channels and Stop behind one button beside the title.
    private func extras(_ music: MusicPlaybackSession) -> some View {
        #if os(iOS)
        Button { showsMore = true } label: { Image(systemName: "ellipsis") }
            .controlButton().accessibilityLabel(L10n.text("More"))
        #else
        Menu {
            WithPerceptionTracking {
                Button { showsLyrics = true } label: { Label(L10n.text("Lyrics"), systemImage: "quote.bubble") }
                if music.sourceStream != nil {
                    Button { music.openInVideoPlayer() } label: { Label(L10n.text("Open in Video Player"), systemImage: "play.rectangle") }
                } else {
                    Button { showsChannels = true } label: { Label(L10n.text("Channels"), systemImage: "antenna.radiowaves.left.and.right") }
                }
                if let track = music.track { MusicDownloadMenuItems(tracks: [track]) }
                Button(role: .destructive) { music.stop() } label: { Label(L10n.text("Stop"), systemImage: "xmark") }
            }
        } label: { WithPerceptionTracking { Image(systemName: "ellipsis") } }
            .controlButton().accessibilityLabel(L10n.text("More"))
        #endif
    }

    @ViewBuilder private func progress(_ music: MusicPlaybackSession) -> some View {
        let total = max(music.duration ?? 0, 1)
        HStack(spacing: 10) {
            Text(MusicTime.text(scrubbing ?? music.seekingTo ?? music.position)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            #if os(tvOS)
            ProgressView(value: min(music.seekingTo ?? music.position, total), total: total).tint(Brand.accent)
            #else
            // While dragging the thumb follows the pointer; on release it stays at the target, since
            // the session holds its position there until the seek lands.
            Slider(value: Binding(get: { scrubbing ?? min(music.seekingTo ?? music.position, total) }, set: { scrubbing = $0 }), in: 0...total) { editing in
                if !editing, let target = scrubbing { music.seek(to: target); scrubbing = nil }
            }
            .tint(Brand.accent)
            .transaction { $0.animation = nil }
            .disabled(!music.canSeek || music.duration == nil)
            .appOnChange(of: music.track?.id) { _, _ in scrubbing = nil }
            .appOnChange(of: music.canSeek) { _, canSeek in if !canSeek { scrubbing = nil } }
            #endif
            Text(music.duration.map(MusicTime.text) ?? "--:--").font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

/// The song's lyrics, following playback: the line being sung is highlighted and kept in view,
/// with its translation under it. Tapping a line plays from there.
struct MusicLyricsView: View {
    @Environment(Store.self) private var store
    #if os(tvOS)
    private let size: CGFloat = 38, translationSize: CGFloat = 26
    #else
    private let size: CGFloat = 22, translationSize: CGFloat = 15
    #endif

    var body: some View {
        WithPerceptionTracking {
            let music = store.music
            MusicSheet(title: music.track?.title ?? L10n.text("Lyrics"), symbol: "quote.bubble") {
                VStack(spacing: 0) {
                Group {
                    if let lyrics = music.lyrics {
                        lines(lyrics, current: music.currentLyric)
                    } else if music.lyricsLoading || music.busy {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        AppContentUnavailableView(L10n.text("No Lyrics"), systemImage: "quote.bubble",
                                               description: Text(L10n.text("No available source returned lyrics for this song.")))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if music.lyrics?.synced == true {
                        Divider()
                        MusicLyricsTiming().padding(.vertical, 10)
                    }
                }
            }
        }
    }

    private func lines(_ lyrics: MusicLyrics, current: Int?) -> some View {
        MusicLyricLines(lyrics: lyrics, current: current, size: size, translationSize: translationSize)
    }
}

/// The lines themselves. The line being sung stays in the middle; scrolling by hand works,
/// and the next line after a drag brings the view back.
struct MusicLyricLines: View {
    @Environment(Store.self) private var store
    let lyrics: MusicLyrics
    let current: Int?
    let size: CGFloat
    let translationSize: CGFloat
    @GestureState private var dragging = false

    var body: some View {
        WithPerceptionTracking {
            ScrollViewReader { reader in
                WithPerceptionTracking {
                    ScrollView {
                        WithPerceptionTracking {
                            LazyVStack(alignment: .leading, spacing: size * 0.8) {
                                WithPerceptionTracking {
                                    ForEach(Array(lyrics.lines.enumerated()), id: \.offset) { index, line in
                                        WithPerceptionTracking {
                                            let active = lyrics.synced && index == current
                                            VStack(alignment: .leading, spacing: 4) {
                                                #if os(tvOS)
                                                // As Music on Apple TV: every line bold and white, the others faded.
                                                Text(line.text.isEmpty ? "♪" : line.text)
                                                    .font(.system(size: size, weight: .bold))
                                                    .foregroundStyle(.white.opacity(active || !lyrics.synced ? 1 : 0.32))
                                                if let translation = line.translation {
                                                    Text(translation).font(.system(size: translationSize, weight: .semibold)).foregroundStyle(.white.opacity(active ? 0.7 : 0.25))
                                                }
                                                if let romanization = line.romanization, !romanization.isEmpty,
                                                   romanization != line.text, romanization != line.translation {
                                                    Text(romanization).font(.system(size: translationSize)).foregroundStyle(.white.opacity(active ? 0.65 : 0.25))
                                                }
                                                #else
                                                Text(line.text.isEmpty ? "♪" : line.text)
                                                    .font(.system(size: size, weight: active ? .bold : .semibold))
                                                    .foregroundStyle(active ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary.opacity(lyrics.synced ? 0.6 : 1)))
                                                if let translation = line.translation {
                                                    Text(translation).font(.system(size: translationSize)).foregroundStyle(active ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                                                }
                                                if let romanization = line.romanization, !romanization.isEmpty,
                                                   romanization != line.text, romanization != line.translation {
                                                    Text(romanization).font(.system(size: translationSize)).foregroundStyle(active ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                                                }
                                                #endif
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .scaleEffect(active ? 1.03 : 1, anchor: .leading)
                                            .animation(.easeOut(duration: 0.25), value: active)
                                            .contentShape(Rectangle())
                                            #if !os(tvOS)
                                            .onTapGesture {
                                                guard lyrics.synced else { return }
                                                store.music.seek(toLyric: line)
                                                withAnimation(.appSmooth(duration: 0.45)) { reader.scrollTo(index, anchor: .center) }
                                            }
                                            #endif
                                            .id(index)
                                        }
                                    }
                                    Text(L10n.text("Lyrics from %@", lyrics.platform.name)).font(.caption).foregroundStyle(.tertiary).padding(.top, 12)
                                }
                            }
                            .padding(.horizontal, Layout.gutter * 1.5).padding(.vertical, 40)
                        }
                    }
                    #if !os(tvOS)
                    .simultaneousGesture(DragGesture().updating($dragging) { _, dragging, _ in dragging = true })
                    #endif
                    // A new song or a reopened panel needs its first scroll after the lines are laid out.
                    .task(id: lyrics) {
                        try? await Task.sleep(for: .milliseconds(60))
                        guard !Task.isCancelled, !dragging else { return }
                        reader.scrollTo(store.music.currentLyric ?? 0, anchor: .center)
                    }
                    .appOnChange(of: current) { _, index in
                        guard !dragging else { return }
                        withAnimation(store.music.seekingTo == nil ? .appSmooth(duration: 0.45) : nil) {
                            reader.scrollTo(index ?? 0, anchor: .center)
                        }
                    }
                    .appOnChange(of: store.music.timelineRevision) { _, _ in
                        guard !dragging else { return }
                        reader.scrollTo(store.music.currentLyric ?? 0, anchor: .center)
                    }
                }
            }
        }
    }
}

/// Every channel tried for the song, what each served, and a way to switch.
struct MusicChannelsView: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        WithPerceptionTracking {
            let music = store.music
            MusicSheet(title: L10n.text("Channels"), symbol: "antenna.radiowaves.left.and.right") {
                List {
                    WithPerceptionTracking {
                        Section {
                            ForEach(Self.rows(music), id: \.candidate.id) { row in
                                WithPerceptionTracking {
                                    let current = row.candidate == music.selection?.candidate && music.failure == nil
                                    Button {
                                        music.choose(row.candidate); dismiss()
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: current ? "speaker.wave.2.fill" : row.symbol)
                                                .font(.body.weight(.semibold))
                                                .foregroundStyle(current ? Brand.accent : row.tint)
                                                .frame(width: 26)
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(row.candidate.name).font(.body.weight(.medium))
                                                Text(row.detail).font(.caption).foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            if current { Image(systemName: "checkmark").foregroundStyle(Brand.accent) }
                                        }
                                        .padding(.vertical, 4)
                                        .contentShape(Rectangle())
                                    }
                                    .glassRow()
                                    .disabled(current)
                                }
                            }
                        } footer: {
                            Text(L10n.text("The quality shown is read from the audio itself, not taken from what a channel claims."))
                        }
                    }
                }
            }
        }
    }

    struct Row {
        var candidate: MusicCandidate
        var detail: String
        var symbol: String
        var tint: Color
    }

    static func rows(_ music: MusicPlaybackSession) -> [Row] {
        var rows = music.attempts.map { attempt in
            switch attempt.outcome {
            case .playable(let probe):
                var detail = probe.format.label
                if probe.completeness == .unknown { detail += " · " + L10n.text("Length unconfirmed") }
                return Row(candidate: attempt.candidate, detail: detail, symbol: probe.format.isLossless ? "waveform" : "waveform.badge.minus", tint: .secondary)
            case .failed(let error):
                return Row(candidate: attempt.candidate, detail: error.localizedDescription, symbol: "exclamationmark.triangle.fill", tint: Brand.amber)
            case .skipped:
                return Row(candidate: attempt.candidate, detail: L10n.text("Not tried yet"), symbol: "circle.dashed", tint: .secondary)
            }
        }
        for candidate in music.selection?.untried ?? [] where !rows.contains(where: { $0.candidate == candidate }) {
            rows.append(Row(candidate: candidate, detail: L10n.text("Not tried yet"), symbol: "circle.dashed", tint: .secondary))
        }
        return rows
    }
}

/// Quality preference and the channels to use.
struct MusicSettingsView: View {
    @Environment(Store.self) private var store
    #if os(iOS)
    // Form cells can be recycled or hosted without a parent UIViewController on iOS 16.
    // Keep the import models, requests and UIKit anchors on the settings page itself.
    @State private var lxSourceModel = MusicLXSourcesModel()
    @State private var extensionModel = MusicExtensionsModel()
    @State private var importingLX = false
    @State private var importingExtension = false
    #endif

    /// Each channel and the services it plays from.
    private static var channels: [(MusicProviderID, String)] {
        [(.migu, L10n.text("Migu Music")),
         (.nianxin, L10n.text("Kuwo Music and NetEase Cloud Music")),
         (.vkeys, L10n.text("QQ Music")),
         (.gdstudio, L10n.text("NetEase Cloud Music")),
         (.xinghai, L10n.text("Kuwo Music and NetEase Cloud Music, when the others fail")),
         (.hyw, L10n.text("QQ Music, when VKeys fails"))]
    }
    private static var qualityNote: String {
        L10n.text("Lossless first plays the best lossy stream, marked as such, when no channel has lossless audio. Lossless only stops instead.")
    }
    private static var channelNotes: [String] {
        [L10n.text("HYW stays off until you enter the key from its published script. GD Music (music.gdstudio.xyz) is for personal, non-commercial use and allows 50 requests every 5 minutes."),
         L10n.text("Xinghai (yy.zddyr.top) asks to be credited and not overused, so it is only asked when the other channels fail.")]
    }

    var body: some View {
        WithPerceptionTracking {
            @AppBindable var music = store.music
            #if os(tvOS)
            // A page like Settings' own, over the whole screen: a tvOS sheet is a small card that cut the
            // channels off. Quality steps through its choices; Menu closes the page.
            TVSettingsSubpage(symbol: "slider.horizontal.3", title: L10n.text("Music Settings")) {
                TVSettingsSection(footer: Self.qualityNote) {
                    TVSettingsAction(title: L10n.text("Audio Quality"), value: music.preferences.quality.name) {
                        let choices = MusicQualityPreference.allCases
                        music.preferences.quality = choices[((choices.firstIndex(of: music.preferences.quality) ?? 0) + 1) % choices.count]
                    }
                }
                TVSettingsSection(title: L10n.text("Channels"), footer: Self.channelNotes.joined(separator: "\n\n")) {
                    ForEach(Self.channels, id: \.0) { provider, detail in
                        WithPerceptionTracking {
                            TVSettingsToggle(title: provider.name, detail: detail, isOn: enabled(provider, music: music))
                        }
                    }
                    TVSettingsField(title: L10n.text("HYW key"), text: $music.preferences.hywKey)
                }
                MusicLXSourcesSection()
                MusicExtensionsSection()
            }
            #else
            MusicSheet(title: L10n.text("Music Settings"), symbol: "slider.horizontal.3") {
                Form {
                    Section {
                        Picker(L10n.text("Audio Quality"), selection: $music.preferences.quality) {
                            ForEach(MusicQualityPreference.allCases, id: \.self) { perceptionArgument0 in WithPerceptionTracking { Text(perceptionArgument0.name).tag(perceptionArgument0) } }
                        }
                    } footer: {
                        Text(Self.qualityNote)
                    }
                    Section {
                        ForEach(Self.channels, id: \.0) { provider, detail in
                            WithPerceptionTracking {
                                Toggle(isOn: enabled(provider, music: music)) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(provider.name)
                                        Text(detail).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .settingsSwitch()
                            }
                        }
                        TextField(L10n.text("HYW key"), text: $music.preferences.hywKey)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    } header: {
                        Text(L10n.text("Channels"))
                    } footer: {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Self.channelNotes, id: \.self) { perceptionArgument0 in WithPerceptionTracking { Text(perceptionArgument0) } }
                        }
                    }
                    #if os(iOS)
                    MusicLXSourcesSection(model: lxSourceModel) { replacing in
                        guard !importingLX, !importingExtension else { return }
                        lxSourceModel.pickerRequested(replacing: replacing)
                        importingLX = true
                    }
                    MusicExtensionsSection(model: extensionModel) { replacing in
                        guard !importingLX, !importingExtension else { return }
                        extensionModel.pickerRequested(replacing: replacing)
                        importingExtension = true
                    }
                    #else
                    MusicLXSourcesSection()
                    MusicExtensionsSection()
                    #endif
                }
                #if os(iOS)
                .onAppear {
                    lxSourceModel.changed = { [store] in store.music.sourcesChanged() }
                    extensionModel.changed = { [store] in
                        store.music.sourcesChanged(); store.musicSearch.refreshSources()
                        Task { await store.musicBrowse.reload(.ext) }
                    }
                }
                .localDocumentImporter(isPresented: $importingLX, kind: .javaScriptFile) { result in
                    switch result {
                    case .success(let selection): lxSourceModel.add(selection: selection)
                    case .failure(let error): lxSourceModel.pickerFailed(error)
                    }
                } cancelled: { lxSourceModel.pickerCancelled() }
                .localDocumentImporter(isPresented: $importingExtension, kind: .javaScriptFile) { result in
                    switch result {
                    case .success(let selection): extensionModel.add(selection: selection)
                    case .failure(let error): extensionModel.pickerFailed(error)
                    }
                } cancelled: { extensionModel.pickerCancelled() }
                #endif
                #if os(macOS)
                .formStyle(.grouped)
                #endif
            }
            #endif
        }
    }

    private func enabled(_ provider: MusicProviderID, music: MusicPlaybackSession) -> Binding<Bool> {
        Binding(get: { !music.preferences.disabled.contains(provider) }, set: { on in
            if on { music.preferences.disabled.remove(provider) } else { music.preferences.disabled.insert(provider) }
        })
    }
}

/// A sheet's frame: on the Mac a header with the sheet's symbol, title and Done, since a navigation
/// bar in a Mac sheet is an empty strip; elsewhere a titled navigation stack.
private struct MusicSheet<Content: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder var content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        WithPerceptionTracking {
            #if os(macOS)
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    IconTile(symbol: symbol, tint: Brand.accent, size: 32)
                    Text(title).font(.title3.weight(.semibold)).lineLimit(1)
                    Spacer()
                    Button(L10n.text("Done")) { dismiss() }.keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, 20).padding(.vertical, 14)
                Divider()
                content
            }
            .frame(minWidth: 480, minHeight: 420)
            #else
            NavigationStack {
                WithPerceptionTracking {
                    content
                        .navigationTitle(title)
                        #if os(iOS)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { WithPerceptionTracking {  ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Done")) { dismiss() } }   }}
                        #endif
                }
            }
            #endif
        }
    }
}

/// Moves the lyrics earlier or later against the audio, in half seconds, remembered per song.
struct MusicLyricsTiming: View {
    @Environment(Store.self) private var store
    var body: some View {
        WithPerceptionTracking {
            let music = store.music
            HStack(spacing: 12) {
                Button { music.adjustLyrics(by: -0.5) } label: { Label(L10n.text("Lyrics Later"), systemImage: "minus") }
                    .controlButton()
                Text(music.lyricsOffset == 0 ? L10n.text("Lyrics in sync") : String(format: "%+.1f s", music.lyricsOffset))
                    .font(.callout.weight(.medium)).monospacedDigit().foregroundStyle(.secondary)
                    .frame(minWidth: 110)
                Button { music.adjustLyrics(by: 0.5) } label: { Label(L10n.text("Lyrics Earlier"), systemImage: "plus") }
                    .controlButton()
                if music.lyricsOffset != 0 {
                    Button(L10n.text("Reset")) { music.resetLyricsOffset() }.controlButton()
                }
            }
            .labelStyle(.titleAndIcon)
            .frame(maxWidth: .infinity)
        }
    }
}

#if !os(tvOS)
/// A thin bar that thickens while dragged, with elapsed and remaining time under it, as in Music.
/// The position follows the finger and holds at the target until the seek lands.
struct MusicScrubber: View {
    @Environment(Store.self) private var store
    @State private var dragging: Double?

    var body: some View {
        WithPerceptionTracking {
            let music = store.music
            let total = music.duration ?? 0
            let position = dragging.map { $0 * total } ?? min(music.seekingTo ?? music.position, total)
            let fraction = total > 0 ? min(1, max(0, position / total)) : 0
            VStack(spacing: 6) {
                GeometryReader { proxy in
                    WithPerceptionTracking {
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.22))
                            Capsule().fill(.white.opacity(dragging == nil ? 0.78 : 1)).frame(width: max(0, proxy.size.width * fraction))
                        }
                        .frame(height: dragging == nil ? 7 : 12)
                        .frame(maxHeight: .infinity)
                        .contentShape(.rect)
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { value in if total > 0 { dragging = min(1, max(0, value.location.x / proxy.size.width)) } }
                            .onEnded { _ in
                                if let dragging { music.seek(to: dragging * total) }
                                dragging = nil
                            })
                        .animation(.easeOut(duration: 0.15), value: dragging == nil)
                    }
                }
                .frame(height: 22)
                HStack {
                    Text(MusicTime.text(position))
                    Spacer()
                    Text(total > 0 ? "-" + MusicTime.text(total - position) : "--:--")
                }
                .font(.caption2.weight(.semibold)).monospacedDigit().foregroundStyle(.secondary)
            }
            .disabled(!music.canSeek || total == 0)
            .appOnChange(of: music.track?.id) { _, _ in dragging = nil }
            .appOnChange(of: music.canSeek) { _, canSeek in if !canSeek { dragging = nil } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.text("Playback Position"))
            .accessibilityValue(MusicTime.text(position) + " / " + MusicTime.text(total))
            .accessibilityAdjustableAction { direction in
                music.skip(by: direction == .increment ? 10 : -10)
            }
        }
    }
}
#endif

/// The LX Music custom sources in Music Settings: add one by address (or from a file on iPhone, iPad and
/// Mac), turn each on or off, remove it. Adding runs the script once to read which catalogs it covers.
@MainActor @Perceptible final class MusicLXSourcesModel {
    private(set) var sources: [LXSource] = LXSourceLibrary.shared.sources
    private(set) var busy = false
    var message: String?
    var failed = false
    private var replacingID: String?
    var changed: () -> Void = {}

    static var note: String {
        "洛雪音乐自定义源用于解析 QQ、网易、酷狗、酷我和咪咕歌曲。支持脚本地址或音源清单地址，更新会保留原有设置。"
    }

    func add(address text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let url = URL(string: trimmed), url.host() != nil, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            report(TVError.invalidURL); return
        }
        guard !busy else { return }
        let revision: UUID
        do { revision = try LXSourceLibrary.shared.importRevision() } catch { report(error); return }
        busy = true; failed = false; message = "正在读取在线音源…"
        Task {
            defer { busy = false }
            do {
                let url = MusicSourceUpdates.canonicalURL(url)
                let text = try await LXSourceLibrary.download(url)
                if let entries = try MusicSourceUpdates.entries(in: text, relativeTo: url) {
                    var successes = 0, failures: [String] = []
                    for (index, entry) in entries.enumerated() {
                        message = "正在导入 \(index + 1) / \(entries.count)：\(entry.name)…"
                        do {
                            let script = try await LXSourceLibrary.download(entry.url)
                            let subscription = MusicSourceSubscription(url: url, entryID: entry.id, name: entry.name)
                            let existing = LXSourceLibrary.shared.sources.first {
                                ($0.subscription?.url == url && $0.subscription?.entryID == entry.id) || $0.origin == entry.url
                            }
                            if let existing { _ = try await LXSourceLibrary.shared.replace(existing.id, script: script, origin: entry.url, subscription: subscription, expectedRevision: revision) }
                            else { _ = try await LXSourceLibrary.shared.add(script: script, origin: entry.url, subscription: subscription, expectedRevision: revision) }
                            successes += 1
                        } catch {
                            if error is CancellationError { throw error }
                            failures.append(entry.name + "：" + error.localizedDescription)
                        }
                        sources = LXSourceLibrary.shared.sources
                    }
                    failed = !failures.isEmpty
                    message = "已导入或更新 \(successes) 个音源" + (failures.isEmpty ? "。" : "，失败 \(failures.count) 个。\n" + failures.joined(separator: "\n"))
                } else {
                    if let existing = LXSourceLibrary.shared.sources.first(where: { $0.origin == url }) {
                        _ = try await LXSourceLibrary.shared.replace(existing.id, script: text, origin: url, subscription: existing.subscription, expectedRevision: revision)
                        message = "音源已更新。"
                    } else {
                        let source = try await LXSourceLibrary.shared.add(script: text, origin: url, expectedRevision: revision)
                        message = L10n.text("Added “%@”.", source.info.name)
                    }
                    sources = LXSourceLibrary.shared.sources
                }
                changed()
            } catch { report(error) }
        }
    }

    func add(file: URL) {
        do { add(selection: try LocalDocumentSelection(urls: [file], kind: .javaScriptFile)) }
        catch { report(error) }
    }

    func add(selection: LocalDocumentSelection) {
        guard !busy else { selection.release(); return }
        let revision: UUID
        do { revision = try LXSourceLibrary.shared.importRevision() } catch { selection.release(); report(error); return }
        let replacement = replacingID; replacingID = nil
        guard replacement == nil || selection.urls.count == 1 else {
            selection.release(); report(TVError.unsupported("更新音源时请选择一个替换脚本。")); return
        }
        busy = true; failed = false
        Task {
            defer { busy = false }
            let report = await selection.importDocuments(progress: { index, total, filename in
                self.message = "正在读取 \(index) / \(total)：「\(filename)」…"
            }) { index, url in
                let filename = url.lastPathComponent
                try MusicScriptImportPolicy.validateFilename(filename)
                let data = try await selection.readData(at: index, maxBytes: MusicScriptImportPolicy.Kind.lx.maximumBytes)
                let script = try MusicScriptImportPolicy.script(data, filename: filename, kind: .lx)
                self.message = "正在验证 \(index + 1) / \(selection.urls.count)：「\(filename)」…"
                Diagnostics.shared.record(.info, "music", "lx file read bytes=\(data.count); initializing")
                await Task.yield()
                let source: LXSource
                if let replacement { source = try await LXSourceLibrary.shared.replace(replacement, script: script, origin: nil, expectedRevision: revision) }
                else { source = try await LXSourceLibrary.shared.add(script: script, origin: nil, expectedRevision: revision) }
                self.sources = LXSourceLibrary.shared.sources
                return replacement == nil ? L10n.text("Added “%@”.", source.info.name) : "已更新「\(source.info.name)」。"
            }
            sources = LXSourceLibrary.shared.sources
            failed = report.failureCount > 0
            message = report.message
            if report.successCount > 0 { changed() }
        }
    }

    func pickerRequested(replacing id: String? = nil) { replacingID = id; failed = false; message = "正在打开文件选择器…" }
    func pickerFailed(_ error: Error) { replacingID = nil; report(error) }
    func pickerCancelled() { guard !busy else { return }; replacingID = nil; failed = false; message = "已取消文件选择" }

    func enabled(_ source: LXSource) -> Binding<Bool> {
        Binding(get: { self.sources.first { $0.id == source.id }?.enabled ?? false }, set: { on in
            LXSourceLibrary.shared.setEnabled(source.id, on)
            self.sources = LXSourceLibrary.shared.sources
            self.changed()
        })
    }

    func remove(_ source: LXSource) {
        LXSourceLibrary.shared.remove(source.id)
        sources = LXSourceLibrary.shared.sources
        message = nil
        changed()
    }

    func refresh(_ source: LXSource) {
        run(progress: "正在更新并验证音源…", updating: true) { try await LXSourceLibrary.shared.refresh(source.id) }
    }
    func move(_ id: String, onto target: String) {
        LXSourceLibrary.shared.move(id, onto: target); sources = LXSourceLibrary.shared.sources; changed()
    }
    func pin(_ source: LXSource) {
        LXSourceLibrary.shared.setPinned(source.id, !source.isPinned); sources = LXSourceLibrary.shared.sources; changed()
    }

    static func detail(_ source: LXSource) -> String {
        ([source.info.version] + [source.platforms.map(\.name).joined(separator: ", ")]).filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func run(progress: String = "正在加载并验证脚本…", updating: Bool = false, _ work: @escaping @MainActor () async throws -> LXSource) {
        guard !busy else { return }
        busy = true; message = progress; failed = false
        Task {
            // Publish progress before provider coordination or script initialization starts.
            await Task.yield()
            do {
                let source = try await work()
                sources = LXSourceLibrary.shared.sources
                message = updating ? "已更新「\(source.info.name)」。" : L10n.text("Added “%@”.", source.info.name)
                changed()
            } catch { report(error) }
            busy = false
        }
    }

    private func report(_ error: Error) {
        failed = true
        Diagnostics.shared.record(.warning, "music", "lx import failed; detail shown in settings")
        message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

#if os(tvOS)
struct MusicLXSourcesSection: View {
    @State private var model = MusicLXSourcesModel()
    @State private var address = ""
    var body: some View {
        WithPerceptionTracking {
            TVSettingsSection(title: L10n.text("LX Music Sources"), footer: [model.message, MusicLXSourcesModel.note].compactMap { $0 }.joined(separator: "\n\n")) {
                ForEach(model.sources) { source in
                    WithPerceptionTracking {
                        TVSettingsToggle(title: source.info.name, detail: MusicLXSourcesModel.detail(source), isOn: model.enabled(source))
                        TVSettingsAction(title: L10n.text("Remove “%@”", source.info.name), destructive: true) { model.remove(source) }
                    }
                }
                // Apple TV has no files to pick: sources come from an address.
                TVSettingsField(title: L10n.text("Add from Address"), text: $address)
                    .disabled(model.busy)
                    .appOnChange(of: address) { _, text in
                        guard !text.isEmpty else { return }
                        model.add(address: text)
                        address = ""
                    }
            }
        }
    }
}
#else
struct MusicLXSourcesSection: View {
    #if os(iOS)
    let model: MusicLXSourcesModel
    let importFile: (String?) -> Void
    #else
    @State private var model = MusicLXSourcesModel()
    @State private var importing = false
    #endif
    @State private var address = ""
    #if os(iOS)
    @State private var reorderSession = LocalSettingsReorderSession()
    #endif
    var body: some View {
        WithPerceptionTracking {
            Section {
                #if os(iOS)
                LocalSettingsReorderList(validIDs: model.sources.map(\.id), enabled: !model.busy, session: $reorderSession,
                    move: { model.move($0, onto: $1) }) {
                    ForEach(model.sources) { source in sourceRow(source).localSettingsReorderRow(id: source.id) }
                }
                #else
                ForEach(model.sources) { sourceRow($0) }
                #endif
                HStack {
                    TextField(L10n.text("Source address"), text: $address)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never).keyboardType(.URL)
                        #endif
                        .onSubmit(add)
                    if model.busy { ProgressView().controlSize(.small) }
                    else { Button(L10n.text("Add"), action: add).disabled(address.trimmingCharacters(in: .whitespaces).isEmpty) }
                }
                importButton
                if let message = model.message {
                    Text(message).font(.caption).foregroundStyle(model.failed ? Brand.amber : Color.secondary)
                }
            } header: {
                Text(L10n.text("LX Music Sources"))
            } footer: {
                Text("长按左侧排序柄拖动调整优先级；置顶音源始终在前。在线音源可更新，本地音源可选择文件替换。\n" + MusicLXSourcesModel.note)
                #if os(iOS)
                Text("本地可多选 JavaScript 音源，选完后点“打开”。逐个验证导入，失败文件不影响其它文件。")
                #endif
            }
        }
    }

    private func sourceRow(_ source: LXSource) -> some View {
        WithPerceptionTracking {
            HStack(spacing: 8) {
                #if os(iOS)
                LocalSettingsReorderHandle(title: source.info.name, id: source.id, enabled: !model.busy, session: $reorderSession)
                #endif
                Toggle(isOn: model.enabled(source)) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            if source.isPinned { Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary) }
                            Text(source.info.name)
                        }
                        Text(MusicLXSourcesModel.detail(source)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }.settingsSwitch()
                Menu {
                    if source.canUpdate { Button { model.refresh(source) } label: { Label("更新音源", systemImage: "arrow.clockwise") } }
                    Button {
                        #if os(iOS)
                        importFile(source.id)
                        #else
                        model.pickerRequested(replacing: source.id); importing = true
                        #endif
                    } label: { Label("选择文件替换…", systemImage: "doc.badge.arrow.up") }
                    Button { model.pin(source) } label: { Label(source.isPinned ? "取消置顶" : "置顶", systemImage: source.isPinned ? "pin.slash" : "pin") }
                    Button(role: .destructive) { model.remove(source) } label: { Label("删除音源", systemImage: "trash") }
                } label: { Image(systemName: "ellipsis.circle").frame(width: 36, height: 44) }
                .buttonStyle(.borderless).disabled(model.busy)
                .accessibilityLabel(source.info.name + "，音源操作")
            }
        }
    }

    private var importButton: some View {
        Button {
            #if os(iOS)
            importFile(nil)
            #else
            importing = true
            #endif
        } label: {
            Text(L10n.text("Add from File…"))
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
            .buttonStyle(.borderless)
            .disabled(model.busy)
            .accessibilityIdentifier("music.lx.import")
            #if !os(iOS)
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
                switch result {
                case .success(let file): model.add(file: file)
                case .failure(let error): model.pickerFailed(error)
                }
            }
            #endif
    }

    private func add() {
        model.add(address: address)
        address = ""
    }
}
#endif

/// The music extensions in Music Settings (Listenify-format scripts such as allfm.js): add one by address (or
/// from a file on iPhone, iPad and Mac), turn each on or off, remove it. Their lists show on the Music page,
/// which reloads their shelves after a change; their songs show in Music search.
@MainActor @Perceptible final class MusicExtensionsModel {
    private(set) var items: [MusicExtension] = MusicExtensionLibrary.shared.extensions
    private(set) var busy = false
    var message: String?
    var failed = false
    private var replacingID: String?
    /// Called after a change, to refresh the Music page's shelves.
    var changed: () -> Void = {}

    static var note: String {
        L10n.text("Scripts in the Listenify music extension format. Their charts and playlists show on the Music page and their songs in Music search; songs play from what the extension gives, or through your LX Music sources when it asks for one. Yingxia includes none: add only extensions you trust.")
    }

    func add(address text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let url = URL(string: trimmed), url.host() != nil, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            report(TVError.invalidURL); return
        }
        guard !busy else { return }
        let revision: UUID
        do { revision = try MusicExtensionLibrary.shared.importRevision() } catch { report(error); return }
        busy = true; failed = false; message = "正在读取在线音源…"
        Task {
            defer { busy = false }
            do {
                let url = MusicSourceUpdates.canonicalURL(url)
                let text = try await MusicExtensionLibrary.download(url)
                if let entries = try MusicSourceUpdates.entries(in: text, relativeTo: url) {
                    var successes = 0, failures: [String] = []
                    for (index, entry) in entries.enumerated() {
                        message = "正在导入 \(index + 1) / \(entries.count)：\(entry.name)…"
                        do {
                            let script = try await MusicExtensionLibrary.download(entry.url)
                            let subscription = MusicSourceSubscription(url: url, entryID: entry.id, name: entry.name)
                            let existing = MusicExtensionLibrary.shared.extensions.first {
                                ($0.subscription?.url == url && $0.subscription?.entryID == entry.id) || $0.origin == entry.url
                            }
                            if let existing { _ = try await MusicExtensionLibrary.shared.replace(existing.id, script: script, origin: entry.url, subscription: subscription, expectedRevision: revision) }
                            else { _ = try await MusicExtensionLibrary.shared.add(script: script, origin: entry.url, subscription: subscription, expectedRevision: revision) }
                            successes += 1
                        } catch {
                            if error is CancellationError { throw error }
                            failures.append(entry.name + "：" + error.localizedDescription)
                        }
                        items = MusicExtensionLibrary.shared.extensions
                    }
                    failed = !failures.isEmpty
                    message = "已导入或更新 \(successes) 个音源" + (failures.isEmpty ? "。" : "，失败 \(failures.count) 个。\n" + failures.joined(separator: "\n"))
                } else {
                    if let existing = MusicExtensionLibrary.shared.extensions.first(where: { $0.origin == url }) {
                        _ = try await MusicExtensionLibrary.shared.replace(existing.id, script: text, origin: url, subscription: existing.subscription, expectedRevision: revision)
                        message = "音源已更新。"
                    } else {
                        let item = try await MusicExtensionLibrary.shared.add(script: text, origin: url, expectedRevision: revision)
                        message = L10n.text("Added “%@”.", item.name)
                    }
                    items = MusicExtensionLibrary.shared.extensions
                }
                changed()
            } catch { report(error) }
        }
    }

    func add(file: URL) {
        do { add(selection: try LocalDocumentSelection(urls: [file], kind: .javaScriptFile)) }
        catch { report(error) }
    }

    func add(selection: LocalDocumentSelection) {
        guard !busy else { selection.release(); return }
        let revision: UUID
        do { revision = try MusicExtensionLibrary.shared.importRevision() } catch { selection.release(); report(error); return }
        let replacement = replacingID; replacingID = nil
        guard replacement == nil || selection.urls.count == 1 else {
            selection.release(); report(TVError.unsupported("更新音源时请选择一个替换脚本。")); return
        }
        busy = true; failed = false
        Task {
            defer { busy = false }
            let report = await selection.importDocuments(progress: { index, total, filename in
                self.message = "正在读取 \(index) / \(total)：「\(filename)」…"
            }) { index, url in
                let filename = url.lastPathComponent
                try MusicScriptImportPolicy.validateFilename(filename)
                let data = try await selection.readData(at: index, maxBytes: MusicScriptImportPolicy.Kind.musicExtension.maximumBytes)
                let script = try MusicScriptImportPolicy.script(data, filename: filename, kind: .musicExtension)
                self.message = "正在验证 \(index + 1) / \(selection.urls.count)：「\(filename)」…"
                Diagnostics.shared.record(.info, "music", "musicExtension file read bytes=\(data.count); initializing")
                await Task.yield()
                let item: MusicExtension
                if let replacement { item = try await MusicExtensionLibrary.shared.replace(replacement, script: script, origin: nil, expectedRevision: revision) }
                else { item = try await MusicExtensionLibrary.shared.add(script: script, origin: nil, expectedRevision: revision) }
                self.items = MusicExtensionLibrary.shared.extensions
                return replacement == nil ? L10n.text("Added “%@”.", item.name) : "已更新「\(item.name)」。"
            }
            items = MusicExtensionLibrary.shared.extensions
            failed = report.failureCount > 0
            message = report.message
            if report.successCount > 0 { changed() }
        }
    }

    func pickerRequested(replacing id: String? = nil) { replacingID = id; failed = false; message = "正在打开文件选择器…" }
    func pickerFailed(_ error: Error) { replacingID = nil; report(error) }
    func pickerCancelled() { guard !busy else { return }; replacingID = nil; failed = false; message = "已取消文件选择" }

    func enabled(_ item: MusicExtension) -> Binding<Bool> {
        Binding(get: { self.items.first { $0.id == item.id }?.enabled ?? false }, set: { on in
            MusicExtensionLibrary.shared.setEnabled(item.id, on)
            self.items = MusicExtensionLibrary.shared.extensions
            self.changed()
        })
    }

    func remove(_ item: MusicExtension) {
        MusicExtensionLibrary.shared.remove(item.id)
        items = MusicExtensionLibrary.shared.extensions
        message = nil
        changed()
    }

    func refresh(_ item: MusicExtension) {
        run(progress: "正在更新并验证音源…", updating: true) { try await MusicExtensionLibrary.shared.refresh(item.id) }
    }
    func move(_ id: String, onto target: String) {
        MusicExtensionLibrary.shared.move(id, onto: target); items = MusicExtensionLibrary.shared.extensions
        changed()
    }
    func pin(_ item: MusicExtension) {
        MusicExtensionLibrary.shared.setPinned(item.id, !item.isPinned); items = MusicExtensionLibrary.shared.extensions
        changed()
    }

    static func detail(_ item: MusicExtension) -> String {
        [item.version, item.summary].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func run(progress: String = "正在加载并验证脚本…", updating: Bool = false, _ work: @escaping @MainActor () async throws -> MusicExtension) {
        guard !busy else { return }
        busy = true; message = progress; failed = false
        Task {
            // Publish progress before provider coordination or script initialization starts.
            await Task.yield()
            do {
                let item = try await work()
                items = MusicExtensionLibrary.shared.extensions
                message = updating ? "已更新「\(item.name)」。" : L10n.text("Added “%@”.", item.name)
                changed()
            } catch { report(error) }
            busy = false
        }
    }

    private func report(_ error: Error) {
        failed = true
        Diagnostics.shared.record(.warning, "music", "musicExtension import failed; detail shown in settings")
        message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

#if os(tvOS)
struct MusicExtensionsSection: View {
    @Environment(Store.self) private var store
    @State private var model = MusicExtensionsModel()
    @State private var address = ""
    var body: some View {
        WithPerceptionTracking {
            TVSettingsSection(title: L10n.text("Music Extensions"), footer: [model.message, MusicExtensionsModel.note].compactMap { $0 }.joined(separator: "\n\n")) {
                ForEach(model.items) { item in
                    WithPerceptionTracking {
                        TVSettingsToggle(title: item.name, detail: MusicExtensionsModel.detail(item), isOn: model.enabled(item))
                        TVSettingsAction(title: L10n.text("Remove “%@”", item.name), destructive: true) { model.remove(item) }
                    }
                }
                // Apple TV has no files to pick: extensions come from an address.
                TVSettingsField(title: L10n.text("Add from Address"), text: $address)
                    .disabled(model.busy)
                    .appOnChange(of: address) { _, text in
                        guard !text.isEmpty else { return }
                        model.add(address: text)
                        address = ""
                    }
            }
            .onAppear { model.changed = { [store] in store.music.sourcesChanged(); store.musicSearch.refreshSources(); Task { await store.musicBrowse.reload(.ext) } } }
        }
    }
}
#else
struct MusicExtensionsSection: View {
    @Environment(Store.self) private var store
    #if os(iOS)
    let model: MusicExtensionsModel
    let importFile: (String?) -> Void
    #else
    @State private var model = MusicExtensionsModel()
    @State private var importing = false
    #endif
    @State private var address = ""
    #if os(iOS)
    @State private var reorderSession = LocalSettingsReorderSession()
    #endif
    var body: some View {
        WithPerceptionTracking {
            Section {
                #if os(iOS)
                LocalSettingsReorderList(validIDs: model.items.map(\.id), enabled: !model.busy, session: $reorderSession,
                    move: { model.move($0, onto: $1) }) {
                    ForEach(model.items) { item in sourceRow(item).localSettingsReorderRow(id: item.id) }
                }
                #else
                ForEach(model.items) { sourceRow($0) }
                #endif
                HStack {
                    TextField(L10n.text("Extension address"), text: $address)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never).keyboardType(.URL)
                        #endif
                        .onSubmit(add)
                    if model.busy { ProgressView().controlSize(.small) }
                    else { Button(L10n.text("Add"), action: add).disabled(address.trimmingCharacters(in: .whitespaces).isEmpty) }
                }
                importButton
                if let message = model.message {
                    Text(message).font(.caption).foregroundStyle(model.failed ? Brand.amber : Color.secondary)
                }
            } header: {
                Text(L10n.text("Music Extensions"))
            } footer: {
                Text("长按左侧排序柄拖动调整搜索优先级；置顶音源始终在前。在线音源可更新，本地音源可选择文件替换。\n" + MusicExtensionsModel.note)
                #if os(iOS)
                Text("本地可多选 JavaScript 音乐扩展，选完后点“打开”。逐个验证导入，失败文件不影响其它文件。")
                #endif
            }
            .onAppear { model.changed = { [store] in store.music.sourcesChanged(); store.musicSearch.refreshSources(); Task { await store.musicBrowse.reload(.ext) } } }
        }
    }

    private func sourceRow(_ item: MusicExtension) -> some View {
        WithPerceptionTracking {
            HStack(spacing: 8) {
                #if os(iOS)
                LocalSettingsReorderHandle(title: item.name, id: item.id, enabled: !model.busy, session: $reorderSession)
                #endif
                Toggle(isOn: model.enabled(item)) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            if item.isPinned { Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary) }
                            Text(item.name)
                        }
                        Text(MusicExtensionsModel.detail(item)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }.settingsSwitch()
                Menu {
                    if item.canUpdate { Button { model.refresh(item) } label: { Label("更新音源", systemImage: "arrow.clockwise") } }
                    Button {
                        #if os(iOS)
                        importFile(item.id)
                        #else
                        model.pickerRequested(replacing: item.id); importing = true
                        #endif
                    } label: { Label("选择文件替换…", systemImage: "doc.badge.arrow.up") }
                    Button { model.pin(item) } label: { Label(item.isPinned ? "取消置顶" : "置顶", systemImage: item.isPinned ? "pin.slash" : "pin") }
                    Button(role: .destructive) { model.remove(item) } label: { Label("删除音源", systemImage: "trash") }
                } label: { Image(systemName: "ellipsis.circle").frame(width: 36, height: 44) }
                .buttonStyle(.borderless).disabled(model.busy)
                .accessibilityLabel(item.name + "，音源操作")
            }
        }
    }

    private var importButton: some View {
        Button {
            #if os(iOS)
            importFile(nil)
            #else
            importing = true
            #endif
        } label: {
            Text(L10n.text("Add from File…"))
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
            .buttonStyle(.borderless)
            .disabled(model.busy)
            .accessibilityIdentifier("music.extension.import")
            #if !os(iOS)
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
                switch result {
                case .success(let file): model.add(file: file)
                case .failure(let error): model.pickerFailed(error)
                }
            }
            #endif
    }

    private func add() {
        model.add(address: address)
        address = ""
    }
}
#endif
