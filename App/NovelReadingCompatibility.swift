import SwiftUI
import Perception
import TVCore

struct NovelLineFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] { [:] }
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, last in last })
    }
}

/// Uses the same anchor for chapter progress and bookmarks on every supported iOS version.
/// Only explicit reader commands scroll; observing a swipe never scrolls back to a line boundary.
struct NovelScrollColumn<Content: View>: View {
    let model: NovelReaderModel
    let viewport: CGFloat
    @ViewBuilder let content: () -> Content
    @State private var restoring = false
    var body: some View {
        WithPerceptionTracking {
            ScrollViewReader { proxy in
                WithPerceptionTracking {
                    ScrollView { content() }
                        .coordinateSpace(name: "novel.reading.column")
                        .scrollIndicators(.hidden)
                        .onPreferenceChange(NovelLineFrames.self) { frames in
                            guard !restoring, let next = NovelReadingProgress.topLine(in: frames, viewport: viewport), next != model.anchor else { return }
                            model.anchor = next
                            model.moved()
                        }
                        .task(id: model.scrollRequest) {
                            restoring = true
                            defer { restoring = false }
                            // The chapter's LazyVStack must exist before a saved paragraph can be addressed.
                            await Task.yield()
                            guard !Task.isCancelled, let target = model.anchor else { return }
                            proxy.scrollTo(target, anchor: .top)
                            try? await Task.sleep(for: .milliseconds(180))
                        }
                        .appOnChange(of: model.anchor) { _, _ in model.moved() }
                }
            }
        }
    }
}

extension View {
    func novelSelectionFeedback<Value: Equatable>(trigger: Value) -> some View {
        appOnChange(of: trigger) { _, _ in
            #if os(iOS)
            UISelectionFeedbackGenerator().selectionChanged()
            #endif
        }
    }
}
