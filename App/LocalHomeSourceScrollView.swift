#if os(iOS)
import SwiftUI

/// A home category reveals its current row once. On newer systems SwiftUI
/// resolves lazy targets as part of layout, without looking up a UIKit ancestor.
struct LocalHomeSourceScrollView<Content: View>: View {
    let target: String?
    let content: Content

    init(target: String?, @ViewBuilder content: () -> Content) {
        self.target = target
        self.content = content()
    }

    var body: some View {
        if #available(iOS 17, *) {
            PositionedHomeSourceList(target: target, content: content)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    content.background {
                        IPTVPanelInitialReveal(target: target) { proxy.scrollTo($0, anchor: .center) }
                    }
                }
            }
        }
    }
}

extension View {
    @ViewBuilder func homeSourceScrollTargets() -> some View {
        if #available(iOS 17, *) { scrollTargetLayout() }
        else { self }
    }
}

@available(iOS 17, *)
private struct PositionedHomeSourceList<Content: View>: View {
    let target: String?
    let content: Content
    @State private var position: String?
    @State private var awaitingTarget: Bool

    init(target: String?, content: Content) {
        self.target = target
        self.content = content
        _position = State(initialValue: target)
        _awaitingTarget = State(initialValue: target == nil)
    }

    var body: some View {
        let list = ScrollView { content }
            .scrollPosition(id: $position, anchor: .center)
            .onChange(of: target) { _, id in
                guard awaitingTarget, let id else { return }
                awaitingTarget = false
                position = id
            }
        if #available(iOS 18, *) {
            list.onScrollPhaseChange { _, phase in
                if awaitingTarget && (phase == .tracking || phase == .interacting) { awaitingTarget = false }
            }
        } else {
            list.simultaneousGesture(DragGesture().onChanged { _ in
                if awaitingTarget { awaitingTarget = false }
            }, including: awaitingTarget ? .all : .subviews)
        }
    }
}
#endif
