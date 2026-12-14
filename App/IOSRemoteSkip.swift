#if os(iOS)
import Foundation
import Perception
import TVCore

/// Optional metadata/network work never blocks picture readiness or the local skip clock.
@MainActor @Perceptible final class NativeRemoteSkip {
    private(set) var segments: [RemoteEpisodeSkipSegment] = []
    private(set) var status = ""
    private(set) var notice: PlayerNotice?
    struct Action: Sendable {
        let id: UUID
        let target: Double
        let kind: String
        fileprivate let generation: UUID
    }
    @PerceptionIgnored private var pendingAction: UUID?
    @PerceptionIgnored private var panelRequested = false
    @PerceptionIgnored private var channel: Channel?
    @PerceptionIgnored private var live = false
    @PerceptionIgnored private var lookup = TMDBLookup()
    @PerceptionIgnored private var task: Task<Void, Never>?
    @PerceptionIgnored private var generation = UUID()
    @PerceptionIgnored private var input: Input?
    @PerceptionIgnored private var remote: [RemoteEpisodeSkipSegment] = []
    @PerceptionIgnored private var pass = RemoteEpisodeSkipPass()
    @PerceptionIgnored private var timelineRevision: Int?
    @PerceptionIgnored private var retryAt = Date.distantPast
    @PerceptionIgnored private var attempts = 0
    private struct Input: Equatable {
        let session: String
        let settings: EpisodeSkipSettings
        let duration: Double
        let chapters: [RemoteEpisodeSkipChapter]
    }
    // Matching status belongs in the skip panel. Only a completed seek posts a player notice.
    private func setStatus(_ message: String) {
        guard status != message else { return }
        status = message
    }

    func begin(channel: Channel, isLive: Bool) {
        stop(); self.channel = channel; live = isLive
    }
    func stop() {
        generation = UUID(); task?.cancel(); task = nil; input = nil
        remote = []; segments = []; status = ""; notice = nil; pendingAction = nil; panelRequested = false; channel = nil; lookup = TMDBLookup()
        pass = RemoteEpisodeSkipPass(); timelineRevision = nil; attempts = 0; retryAt = .distantPast
    }
    func requestMatch() { panelRequested = true }
    func settingsChanged() {
        generation = UUID(); task?.cancel(); task = nil; input = nil
        pendingAction = nil
        pass = RemoteEpisodeSkipPass(); lookup = TMDBLookup(); attempts = 0; retryAt = .distantPast
    }
    func tick(settings: EpisodeSkipSettings, duration: Double, chapters: [KSPlaybackChapter], sessionID: String, ready: Bool) {
        guard duration.isFinite, duration > 0, !live else { return }
        let chapters = chapters.map { RemoteEpisodeSkipChapter(time: $0.start, title: $0.title, end: $0.end) }
        let next = Input(session: sessionID, settings: settings, duration: duration.rounded(), chapters: chapters)
        if input != next {
            generation = UUID(); task?.cancel(); task = nil; input = next; lookup = TMDBLookup()
            pendingAction = nil
            remote = []; attempts = 0; retryAt = .distantPast
        }
        let local = RemoteEpisodeSkipPlan.local(settings: settings, duration: duration, chapters: chapters)
        segments = RemoteEpisodeSkipPlan.merging(local: local, remote: remote, duration: duration)
        guard settings.enabled || panelRequested else { setStatus("自动跳过已关闭"); return }
        guard !Set(local.map(\.kind)).isSuperset(of: ["opening", "ending"]) else { setStatus("已采用手动或章节片头片尾时间"); return }
        guard ready, !sessionID.isEmpty, task == nil, attempts < 2, Date() >= retryAt else { return }
        guard let context = channel?.historyContext, !TMDBMatch.skipsSource(key: context.sourceKey, api: "") else {
            setStatus(local.isEmpty ? "尚未识别作品，可手动记录片头片尾" : "已采用章节时间"); return
        }
        let active = generation
        attempts += 1
        setStatus("正在匹配片头片尾")
        task = Task { [weak self] in
            guard let self else { return }
            defer { if active == self.generation { self.task = nil } }
            do {
                guard let identity = try await self.identity(context) else {
                    guard active == self.generation, !Task.isCancelled else { return }
                    self.setStatus("作品或季集不明确，可手动记录片头片尾")
                    self.attempts = 2; return
                }
                guard active == self.generation, !Task.isCancelled else { return }
                let params: [String: JSONValue] = ["sessionId": .string(sessionID), "mediaVersion": .number(0),
                    "duration": .number(duration), "identity": .object(identity.identity), "metadata": .object(identity.metadata),
                    "preferences": .object(["openingOverride": .number(settings.introEnd), "endingOverride": .number(settings.outroLength)]),
                    "chapters": .array(chapters.map { chapter in
                        var row: [String: JSONValue] = ["time": .number(chapter.time), "title": .string(chapter.title)]
                        if let end = chapter.end { row["end"] = .number(end) }; return .object(row)
                    })]
                // The skip provider receives public IDs only; playback URLs, cookies and configured API keys stay local.
                let result = try await MobileMediaServices.call("intro.plan", params)
                guard active == self.generation, !Task.isCancelled else { return }
                let data = try JSONEncoder().encode(result.object?["segments"] ?? .array([]))
                let all = try JSONDecoder().decode([RemoteEpisodeSkipSegment].self, from: data)
                self.remote = all.filter { !["手动", "章节"].contains($0.source) }
                self.segments = RemoteEpisodeSkipPlan.merging(local: local, remote: self.remote, duration: duration)
                let message = result.object?["message"]?.string ?? ""
                self.setStatus(self.remote.isEmpty ? (message.isEmpty ? "没有匹配的远程片段，已保留本地时间" : message) : "已匹配片头片尾 · " + Array(Set(self.remote.map(\.source))).sorted().joined(separator: " / "))
                if result.object?["retryable"] == .bool(true) {
                    self.retryAt = Date().addingTimeInterval(15)
                    self.setStatus(self.attempts < 2 ? "部分在线信息暂不可用，稍后重试；已保留可用时间" : "在线匹配暂不可用，已保留可用时间")
                } else { self.attempts = 2 }
            } catch {
                guard active == self.generation, !Task.isCancelled else { return }
                self.setStatus("在线匹配暂不可用，已保留本地时间")
                self.retryAt = Date().addingTimeInterval(15)
            }
        }
    }
    func target(time: Double, duration: Double, playing: Bool, enabled: Bool) -> Double? {
        pass.target(time: time, duration: duration, playing: playing, enabled: enabled, segments: segments)
    }
    func observeTimeline(time: Double, revision: Int, automatic: Bool) {
        defer { timelineRevision = revision }
        guard let previous = timelineRevision, previous != revision, !automatic else { return }
        pass.userSeek(to: time)
    }
    func nextAction(time: Double, duration: Double, playing: Bool, enabled: Bool) -> Action? {
        guard pendingAction == nil,
              let target = pass.target(time: time, duration: duration, playing: playing, enabled: enabled, segments: segments),
              let segment = segments.first(where: { time >= $0.start && time < $0.end && abs(min($0.end, duration - 0.05) - target) < 0.1 }) else { return nil }
        let action = Action(id: UUID(), target: target, kind: segment.kind, generation: generation)
        pendingAction = action.id
        return action
    }
    func complete(_ action: Action, succeeded: Bool) {
        guard action.generation == generation, pendingAction == action.id else { return }
        pendingAction = nil
        let name = action.kind == "ending" ? "片尾" : "片头"
        // Emit only after the actual native seek callback, never when a plan chooses a target.
        notice = PlayerNotice(message: succeeded ? "已自动跳过" + name : "自动跳过" + name + "失败，可手动重试",
                              kind: succeeded ? .success : .warning)
    }

    private func identity(_ context: PlaybackHistoryContext) async throws -> (identity: [String: JSONValue], metadata: [String: JSONValue])? {
        let lookup = self.lookup
        let key = TMDBMatchStore.key(source: context.sourceKey, video: context.videoID)
        if !(await lookup.prepare(key: key)) {
            let video = Video(id: context.videoID, name: context.videoName, year: context.year,
                episodes: [Episode(id: context.episodeID, name: context.episodeName, address: "", flag: context.episodeFlag)])
            // Omit SourceRef: this is an identity lookup, not a submission of a source/URL association.
            await lookup.run(key: key, request: TMDBMatch.Request(video: video))
        }
        try Task.checkCancellation()
        if lookup.phase == .failed { throw TVError.unsupported("作品信息暂不可用") }
        guard let details = lookup.details, details.id > 0, lookup.phase == .matched,
              !LocalDetailEpisodeNumbers.isExtra(context.episodeName),
              RemoteEpisodeSkipIdentity.matches(title: context.videoName, year: context.year, episodeName: context.episodeName,
                matchedTitle: details.name, originalTitle: details.originalName, matchedYear: details.year, chosen: lookup.chosen) else { return nil }
        var result: [String: JSONValue] = ["tmdbId": .number(Double(details.id)), "mediaType": .string(details.mediaType.rawValue)]
        var releaseMetadata: [String: JSONValue] = [:]
        if details.mediaType == .tv {
            let seasons = details.seasons.filter { $0.number > 0 }
            let selected = lookup.chosen ? details.season?.number : nil
            guard Set(seasons.map(\.number)).count == seasons.count,
                  let match = RemoteEpisodeSkipIdentity.episode(title: context.videoName, name: context.episodeName,
                    flag: context.episodeFlag, seasons: Dictionary(uniqueKeysWithValues: seasons.map { ($0.number, $0.episodeCount) }),
                    selectedSeason: selected, offset: lookup.offset, absolute: lookup.numbering == .absolute) else { return nil }
            result["season"] = .number(Double(match.season)); result["episode"] = .number(Double(match.episode))
            if let year = seasons.first(where: { $0.number == match.season })?.year {
                releaseMetadata["seasonYear"] = .number(Double(year))
            }
            if let season = details.season, season.number == match.season {
                if let year = season.year { releaseMetadata["seasonYear"] = .number(Double(year)) }
                if let date = season.episodes.first(where: { $0.number == match.episode })?.airDate,
                   date.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil,
                   let year = Int(date.prefix(4)) { releaseMetadata["episodeYear"] = .number(Double(year)) }
            }
        }
        let aliases = [details.name, details.originalName].flatMap { name in
            [name, name.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? name,
             name.applyingTransform(StringTransform("Simplified-Traditional"), reverse: false) ?? name]
        }
        var metadata: [String: JSONValue] = ["title": .string(details.name), "originalTitle": .string(details.originalName),
                                           "titleAliases": .array(Array(Set(aliases)).sorted().map(JSONValue.string))]
        metadata.merge(releaseMetadata) { _, new in new }
        if let year = details.year { metadata["year"] = .number(Double(year)) }
        if let trailer = details.trailer, trailer.site == "IMDb", trailer.key.range(of: #"^tt\d+$"#, options: .regularExpression) != nil {
            metadata["imdbId"] = .string(trailer.key)
        }
        return (result, metadata)
    }
}
#endif
