import Foundation
import Perception
import TVCore

/// A search belongs to its navigation route. Pushing a detail never cancels or restarts its work.
@MainActor @Perceptible final class NovelSearchSession {
    typealias Answer = (source: NovelSource, result: Result<[NovelBook], Error>)
    typealias Search = (String, [NovelSource]) -> AsyncStream<Answer>

    var query = ""
    private(set) var submitted = ""
    private(set) var hits: [NovelSearchHit] = []
    private(set) var searched = 0
    private(set) var failed = 0
    private(set) var total = 0
    private(set) var running = false
    @PerceptionIgnored private var task: Task<Void, Never>?
    @PerceptionIgnored private var generation = UUID()
    @PerceptionIgnored private let search: Search

    init(search: @escaping Search = { NovelBooks.search($0, in: $1) }) {
        self.search = search
    }

    deinit { task?.cancel() }

    func submit(_ text: String, sources: [NovelSource], force: Bool = false) {
        let keyword = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, force || keyword != submitted else { return }
        stop()
        query = keyword; submitted = keyword
        hits = []; searched = 0; failed = 0; total = sources.count
        running = !sources.isEmpty
        guard running else { return }
        let request = generation
        let answers = search(keyword, sources)
        let work = NovelSearchWork(answers: answers, keyword: keyword)
        task = Task { [weak self] in
            defer { work.task.cancel() }
            await withTaskCancellationHandler {
                var revision = 0
                for await snapshot in work.snapshots {
                    guard !Task.isCancelled, let self, self.generation == request else { break }
                    if snapshot.revision != revision {
                        self.hits = snapshot.hits
                        revision = snapshot.revision
                    }
                    self.searched = snapshot.searched
                    self.failed = snapshot.failed
                    self.running = !snapshot.finished
                    // A burst replaces the pending snapshot, never queues hundreds of UI updates.
                    // The last snapshot is always delivered, including when every source failed.
                    if !snapshot.finished { try? await Task.sleep(for: .milliseconds(100)) }
                }
            } onCancel: {
                work.task.cancel()
            }
            guard let self, self.generation == request else { return }
            self.running = false
            self.task = nil
        }
    }

    func stop() {
        generation = UUID()
        task?.cancel(); task = nil
        running = false
    }

    func reset() {
        stop()
        query = ""; submitted = ""; hits = []
        searched = 0; failed = 0; total = 0
    }
}

/// The worker owns merge/sort CPU work outside the UI actor. Only cumulative snapshots cross back.
private struct NovelSearchWork: Sendable {
    struct Snapshot: Sendable {
        var hits: [NovelSearchHit] = []
        var revision = 0
        var searched = 0
        var failed = 0
        var finished = false
    }
    let snapshots: AsyncStream<Snapshot>
    let task: Task<Void, Never>

    init(answers: AsyncStream<NovelSearchSession.Answer>, keyword: String) {
        let (snapshots, continuation) = AsyncStream.makeStream(of: Snapshot.self, bufferingPolicy: .bufferingNewest(1))
        self.snapshots = snapshots
        task = Task.detached(priority: .userInitiated) {
            defer { continuation.finish() }
            var snapshot = Snapshot()
            for await answer in answers {
                guard !Task.isCancelled else { return }
                snapshot.searched += 1
                switch answer.result {
                case .success(let books):
                    if !books.isEmpty {
                        NovelBooks.merge(books, into: &snapshot.hits, keyword: keyword)
                        snapshot.revision += 1
                    }
                case .failure: snapshot.failed += 1
                }
                continuation.yield(snapshot)
            }
            guard !Task.isCancelled else { return }
            snapshot.finished = true
            continuation.yield(snapshot)
        }
        let task = task
        continuation.onTermination = { _ in task.cancel() }
    }
}
