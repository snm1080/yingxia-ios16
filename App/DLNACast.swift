#if os(iOS)
import SwiftUI
import UIKit
import Perception
import TVCore

/// A DLNA TV fetches the stream itself. Sources with request headers or a loopback
/// proxy use this phone's LAN relay while the player remains open.
@MainActor @Perceptible final class CastController {
    static let shared = CastController()
    private(set) var devices: [DLNADevice] = []
    private(set) var searching = false
    private(set) var multicastBlocked = false
    private(set) var device: DLNADevice?
    private(set) var position = 0.0
    private(set) var duration = 0.0
    private(set) var paused = false
    private(set) var relayed = false
    private(set) var volume: Int?
    private(set) var failure: String?
    @PerceptionIgnored private var searchedAt: Date?
    @PerceptionIgnored private var search: Task<Void, Never>?
    @PerceptionIgnored private var poll: Task<Void, Never>?
    @PerceptionIgnored private var cleanup: Task<Void, Never>?
    @PerceptionIgnored private var cleanupRunning = false
    @PerceptionIgnored private var cleanupSequence = 0
    @PerceptionIgnored private var loadingTarget: DLNADevice?
    @PerceptionIgnored private var operation = UUID()
    @PerceptionIgnored private var heldUntil = Date.distantPast
    @PerceptionIgnored private var idleBefore: Bool?

    func refresh(force: Bool = false) {
        guard search == nil else { return }
        if !force, let searchedAt, Date().timeIntervalSince(searchedAt) < 600 { return }
        searching = true
        search = Task { [weak self] in
            let result = await DLNADiscovery.search(seconds: 3)
            guard let self else { return }
            devices = result.devices.filter { device in !["映匣 · ", "Yingxia · "].contains { device.name.hasPrefix($0) } }
            multicastBlocked = result.multicastBlocked
            searchedAt = .now; searching = false; search = nil
        }
    }

    func cast(_ channel: Channel, title: String, from start: Double?, to target: DLNADevice) async throws {
        _ = await stop()
        await waitForCleanup()
        try Task.checkCancellation()
        let active = UUID()
        operation = active
        let renderer = DLNARenderer(target)
        do {
            let stream = try await CastStream.resolve(channel)
            try Task.checkCancellation()
            guard operation == active else { throw CancellationError() }
            let address: URL
            if stream.direct { address = stream.url }
            else {
                address = try await CastRelay.shared.address(for: stream.url, headers: stream.headers,
                    playlist: stream.playlist, towards: target.location.host())
            }
            try Task.checkCancellation()
            guard operation == active else { throw CancellationError() }
            // Remember that the TV may have accepted SetAVTransportURI even if Play fails.
            loadingTarget = target
            try await renderer.load(address, title: title, mime: stream.playlist ? "application/vnd.apple.mpegurl" : DLNA.mime(for: stream.url))
            try Task.checkCancellation()
            guard operation == active else { throw CancellationError() }
            loadingTarget = nil
            device = target; relayed = !stream.direct; position = max(0, start ?? 0)
            duration = 0; paused = false; volume = nil; failure = nil
            if relayed, idleBefore == nil {
                idleBefore = UIApplication.shared.isIdleTimerDisabled
                UIApplication.shared.isIdleTimerDisabled = true
            }
            Diagnostics.shared.record(.info, "cast", "send model=\(target.model) relayed=\(relayed) playlist=\(stream.playlist)")
            follow(target, operation: active, resumeAt: start ?? 0)
        } catch {
            if operation == active {
                _ = await stop()
            }
            throw error
        }
    }

    func togglePause() {
        guard let device else { return }
        let next = !paused
        act({ next ? try await DLNARenderer(device).pause() : try await DLNARenderer(device).play() }, success: { self.paused = next })
    }
    func skip(by seconds: Double) { seek(to: position + seconds) }
    func seek(to seconds: Double) {
        guard let device, seconds.isFinite else { return }
        let target = max(0, duration > 0 ? min(seconds, max(0, duration - 1)) : seconds)
        position = target; heldUntil = Date().addingTimeInterval(3)
        act { try await DLNARenderer(device).seek(to: target) }
    }
    func changeVolume(by step: Int) {
        guard let device, let volume else { return }
        let next = min(100, max(0, volume + step))
        act({ try await DLNARenderer(device).setVolume(next) }, success: { self.volume = next })
    }

    @discardableResult func stop() async -> Double? {
        let target = device ?? loadingTarget, reached = device == nil ? nil : position
        let previous = cleanup
        end()
        cleanupSequence += 1
        let stoppedSequence = cleanupSequence
        cleanupRunning = true
        // This task is independent of the canceled panel request. Every later
        // cast awaits the same queue before issuing SetAVTransportURI, so an old
        // Stop can never arrive after a new load on the same renderer.
        let work = Task { @MainActor in
            await previous?.value
            await CastRelay.shared.stop()
            if let target { try? await DLNARenderer(target).stop() }
        }
        cleanup = work
        await work.value
        if cleanupSequence == stoppedSequence { cleanupRunning = false }
        return reached
    }

    private func waitForCleanup() async {
        while true {
            let sequence = cleanupSequence, pending = cleanup
            await pending?.value
            if cleanupSequence == sequence { return }
        }
    }

    /// Direct streams can continue on the TV after closing the player. A stream
    /// depending on this phone ends before its playback owner is released.
    func detach() {
        guard !cleanupRunning else { return }
        if relayed || loadingTarget != nil {
            let active = operation
            Task { guard operation == active else { return }; await stop() }
        } else { end() }
    }

    private func end() {
        operation = UUID(); poll?.cancel(); poll = nil
        device = nil; loadingTarget = nil; relayed = false; failure = nil; volume = nil
        if let idleBefore { UIApplication.shared.isIdleTimerDisabled = idleBefore; self.idleBefore = nil }
    }

    private func act(_ action: @escaping @Sendable () async throws -> Void, success: @escaping @MainActor () -> Void = {}) {
        let active = operation
        Task {
            do { try await action(); if operation == active { failure = nil; success() } }
            catch { if operation == active { failure = error.localizedDescription } }
        }
    }

    private func follow(_ target: DLNADevice, operation active: UUID, resumeAt: Double) {
        let renderer = DLNARenderer(target)
        poll = Task { [weak self] in
            var started = false, misses = 0
            let deadline = Date().addingTimeInterval(20)
            if let level = try? await renderer.volume(), self?.operation == active { self?.volume = level }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled, let self, operation == active else { return }
                do {
                    let state = try await renderer.state()
                    let result = try await renderer.position()
                    guard operation == active, !Task.isCancelled else { return }
                    misses = 0
                    if Date() > heldUntil { position = result.position }
                    if result.duration > 0 { duration = result.duration }
                    if state == "PLAYING" || state == "PAUSED_PLAYBACK" { paused = state == "PAUSED_PLAYBACK" }
                    if !started, state == "PLAYING" {
                        started = true
                        if resumeAt > 5, result.position < resumeAt - 5 {
                            heldUntil = Date().addingTimeInterval(3); position = resumeAt
                            try? await renderer.seek(to: resumeAt)
                        }
                    } else if !started, Date() > deadline { started = true }
                } catch {
                    guard operation == active, !Task.isCancelled else { return }
                    misses += 1
                    if misses >= 4 { failure = error.localizedDescription }
                }
            }
        }
    }
}

enum CastStream {
    struct Resolved: Sendable { var url: URL; var headers: [String: String]; var direct: Bool; var playlist: Bool }
    static func resolve(_ channel: Channel) async throws -> Resolved {
        guard channel.playback?.audioURL == nil, DashStreams.files(for: channel.url)?.audio.isEmpty != false else {
            throw TVError.unsupported("当前视频使用独立音轨，电视投屏暂不支持。请选择音画合一的播放线路。")
        }
        guard !DiscPlayback.canHandle(url: channel.url, format: channel.playback?.format, formatDeclared: channel.playback?.formatDeclared) else {
            throw TVError.unsupported("原盘内容暂不能通过 DLNA 投屏，请选择普通视频线路。")
        }
        var address = channel.url, headers = channel.headers
        if let upstream = LiveRepair.upstream(address) {
            headers.merge(LiveRepair.headers(for: address)) { _, value in value }
            address = upstream
        }
        if address.scheme == "http", ["127.0.0.1", "localhost"].contains(address.host ?? ""),
           let moved = await EmbeddedNodeHost.shared.relocate(address) { address = moved }
        if CloudFiles.isFile(address) { address = try await CloudFiles.prepare(address) }
        if let source = await CloudStreams.source(for: address) {
            address = source.url; headers.merge(source.headers) { _, value in value }
        }
        if address.scheme == HongguoStreams.scheme { address = try await HongguoStreams.playbackURL(for: address) }
        if await address.scheme == DownloadLibrary.scheme {
            address = try await DownloadLibrary.shared.playbackAddress(for: address, preserveContainer: true) { _ in }
        }
        if let media = await CatPawOpen.proxiedMedia(address, headers: headers) {
            let source = await CatPawOpen.directMedia(media) ?? media
            address = source.url; headers = source.headers
        }
        try Task.checkCancellation()
        guard ["http", "https"].contains(address.scheme?.lowercased() ?? "") else {
            throw TVError.unsupported("当前视频只能在本机播放，不能发送给电视。请选择 HTTP 或 HTTPS 视频线路。")
        }
        let playlist = await DLNA.isPlaylist(address, headers: headers, format: channel.playback?.format)
        try Task.checkCancellation()
        return Resolved(url: address, headers: headers, direct: headers.isEmpty && PlayOn.isPortable(address), playlist: playlist)
    }
}

struct CastPanel: View {
    let playHere: () -> Void
    @State private var scrub: Double?
    var body: some View {
        WithPerceptionTracking {
            let cast = CastController.shared
            VStack(spacing: 14) {
                Image(systemName: "tv").font(.system(size: 42, weight: .light))
                Text("正在电视播放：\(cast.device?.name ?? "")").font(.callout)
                if cast.duration > 0 {
                    VStack(spacing: 4) {
                        Slider(value: Binding(get: { min(scrub ?? cast.position, cast.duration) }, set: { scrub = $0 }), in: 0...max(1, cast.duration)) { editing in
                            if !editing, let scrub { cast.seek(to: scrub); self.scrub = nil }
                        }
                        HStack { Text(Self.time(scrub ?? cast.position)); Spacer(); Text(Self.time(cast.duration)) }.font(.caption.monospacedDigit())
                    }.frame(maxWidth: 360)
                }
                HStack(spacing: 20) {
                    button("gobackward.10", "后退 10 秒") { cast.skip(by: -10) }
                    button(cast.paused ? "play.fill" : "pause.fill", cast.paused ? "播放" : "暂停") { cast.togglePause() }
                    button("goforward.10", "前进 10 秒") { cast.skip(by: 10) }
                    if cast.volume != nil {
                        button("speaker.wave.1.fill", "减小音量") { cast.changeVolume(by: -5) }
                        button("speaker.wave.3.fill", "增大音量") { cast.changeVolume(by: 5) }
                    }
                }.font(.title2)
                if cast.relayed { Text("投屏期间请保持映匣打开，退出播放器会停止电视播放。").font(.caption).opacity(0.75) }
                if let failure = cast.failure { Text(failure).font(.caption).foregroundStyle(.orange).lineLimit(3) }
                Button("停止投屏并在本机播放", action: playHere).controlButton().accessibilityIdentifier("player.playHere")
            }.foregroundStyle(.white.opacity(0.85)).multilineTextAlignment(.center).padding(24)
                .accessibilityIdentifier("player.castPanel")
        }
    }
    private func button(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 36, height: 36).contentShape(Rectangle()) }
            .buttonStyle(.plain).accessibilityLabel(label)
    }
    private static func time(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.isFinite ? seconds : 0))
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}
#endif
