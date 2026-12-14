#if os(iOS)
import SwiftUI

/// A three-line preview with inline expansion and a separate full-text action.
struct LocalSynopsisCard: View {
    let overview: String
    let open: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false
    @State private var collapsedHeight: CGFloat = 66
    @State private var expandedHeight: CGFloat = 66
    @State private var reveal: CGFloat = 0
    @State private var dragOrigin: Double?
    @State private var dragTranslation = 0.0
    @State private var ignoresCurrentDrag = false
    @State private var presentation = LocalCardPresentation()
    @GestureState private var dragging = false

    private var travel: CGFloat { max(0, expandedHeight - collapsedHeight) }
    var body: some View {
        HStack(spacing: 0) {
            Button(action: open) {
                preview
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(overview)
            .accessibilityHint("查看完整简介")
            .accessibilityIdentifier("detail.overview.full")

            if travel > 1 {
                Button(action: toggle) {
                    arrow.rotationEffect(.degrees(90 * Double(reveal)))
                        .frame(width: 44, height: 44, alignment: .trailing).contentShape(Rectangle())
                }
                .accessibilityLabel(expanded ? "收起简介" : "展开简介")
                .accessibilityValue(expanded ? "已展开" : "已收起")
                .accessibilityIdentifier("detail.overview.expand")
                .gesture(headerDrag)
            } else {
                Button(action: open) {
                    arrow.frame(width: 44, height: 44, alignment: .trailing).contentShape(Rectangle())
                }
                .accessibilityHidden(true)
            }
        }
        .buttonStyle(.plain)
        .transaction { if reduceMotion { $0.animation = nil } }
        .appOnChange(of: dragging) { _, active in
            if !active {
                ignoresCurrentDrag = false
                if dragOrigin != nil { settle(expanded, velocity: 0) }
            }
        }
        .appOnChange(of: overview) { _, _ in
            // Metadata can replace the fallback text while the same finger is
            // still down. Its cumulative translation belongs to the old text.
            ignoresCurrentDrag = ignoresCurrentDrag || dragging || dragOrigin != nil
            dragOrigin = nil; expanded = false
            track(0)
        }
        .appOnChange(of: reduceMotion) { _, reduced in
            if reduced, dragOrigin == nil { track(expanded ? 1 : 0) }
        }
    }

    private var arrow: some View {
        Image(systemName: "chevron.forward").font(.subheadline.weight(.semibold))
    }

    private var preview: some View {
        excerpt(lines: 12)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                updateHeight(height, expanded: true)
            }
            .modifier(LocalSynopsisReveal(progress: reveal, collapsedHeight: collapsedHeight,
                                         travel: travel, presentation: presentation))
            .clipped()
            .background(alignment: .top) {
                excerpt(lines: 3).hidden().accessibilityHidden(true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        updateHeight(height, expanded: false)
                    }
            }
    }

    private func excerpt(lines: Int) -> some View {
        Text(overview).font(.subheadline).lineSpacing(3).lineLimit(lines)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var headerDrag: some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .updating($dragging) { value, state, transaction in
                if ignoresCurrentDrag { state = true; return }
                guard travel > 1, dragOrigin != nil || abs(value.translation.height) > abs(value.translation.width) else { return }
                transaction.animation = nil
                state = true
            }
            .onChanged { value in
                guard !ignoresCurrentDrag else { return }
                guard travel > 1, dragOrigin != nil || abs(value.translation.height) > abs(value.translation.width) else { return }
                let start = dragOrigin ?? presentation.value
                dragOrigin = start
                dragTranslation = Double(value.translation.height)
                track(LocalCardMotion.dragProgress(origin: start, translation: Double(value.translation.height), travel: Double(travel)))
            }
            .onEnded { value in
                if ignoresCurrentDrag { ignoresCurrentDrag = false; return }
                guard let start = dragOrigin, travel > 1 else { return }
                let final = LocalCardMotion.dragProgress(origin: start, translation: Double(value.translation.height), travel: Double(travel))
                // iOS 16 prediction contains a quarter second of release motion.
                let velocity = Double(value.predictedEndTranslation.height - value.translation.height) * 4
                settle(LocalCardMotion.expandedAfterRelease(progress: final, velocity: velocity, wasExpanded: expanded), velocity: velocity)
            }
    }

    private func toggle() { settle(!expanded, velocity: 0) }

    private func track(_ progress: Double) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { reveal = CGFloat(progress) }
        presentation.record(progress)
    }

    private func settle(_ open: Bool, velocity: Double) {
        dragOrigin = nil
        let target = open ? 1.0 : 0.0
        let relative = LocalCardMotion.relativeVelocity(velocity, remaining: (target - presentation.value) * Double(travel))
        let spring = velocity == 0 ? Animation.appCardSpring : .appCardSpring(initialVelocity: relative)
        // The height and chevron share this transaction and its velocity.
        withAnimation(reduceMotion ? nil : spring) {
            expanded = open
            reveal = CGFloat(target)
        }
        if reduceMotion { presentation.record(target) }
    }

    private func updateHeight(_ height: CGFloat, expanded: Bool) {
        let value = expanded ? expandedHeight : collapsedHeight
        guard height.isFinite, height > 0, abs(value - height) > 0.5 else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if expanded { expandedHeight = height } else { collapsedHeight = height }
            if dragOrigin != nil {
                if travel > 1 {
                    // A width/font change remeasures text while the finger may
                    // remain still. Rebase so its old cumulative translation is
                    // not applied again using the new measured travel.
                    dragOrigin = Double(reveal) - dragTranslation / Double(travel)
                } else {
                    ignoresCurrentDrag = true
                    dragOrigin = nil
                    track(self.expanded ? 1 : 0)
                }
            }
        }
    }
}

/// SwiftUI delivers the interpolated value through AnimatableData. Capturing it
/// here lets a new drag continue from the visible height, including during a
/// reversal. No state is mutated during rendering and no timer is installed.
private struct LocalSynopsisReveal: AnimatableModifier {
    nonisolated var progress: CGFloat
    let collapsedHeight: CGFloat
    let travel: CGFloat
    nonisolated let presentation: LocalCardPresentation
    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue; presentation.record(Double(newValue)) }
    }
    func body(content: Content) -> some View {
        content.frame(height: collapsedHeight + travel * min(1, max(0, progress)), alignment: .top)
    }
}
#endif
