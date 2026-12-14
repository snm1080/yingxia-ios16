#if os(iOS)
import SwiftUI
import UIKit

extension View {
    /// Apply inside the settings ScrollView so only that scroll view is configured.
    func localSettingsTouchResponse() -> some View {
        background(alignment: .topLeading) {
            LocalSettingsTouchResponse().frame(width: 0, height: 0).allowsHitTesting(false)
        }
    }
}

private struct LocalSettingsTouchResponse: UIViewRepresentable {
    func makeUIView(context: Context) -> LocalSettingsTouchView { LocalSettingsTouchView(frame: .zero) }
    func updateUIView(_ view: LocalSettingsTouchView, context: Context) { view.attach() }
    static func dismantleUIView(_ view: LocalSettingsTouchView, coordinator: ()) { view.detach() }
}

/// Avoid UIScrollView's initial touch hold for settings buttons. UIKit still owns
/// tap/drag arbitration; no additional gesture recognizer or global appearance change.
private final class LocalSettingsTouchView: UIView {
    private weak var scrollView: UIScrollView?
    private var previousDelay: Bool?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToSuperview() { super.didMoveToSuperview(); attach() }
    override func didMoveToWindow() { super.didMoveToWindow(); attach() }
    override func layoutSubviews() { super.layoutSubviews(); attach() }

    func attach() {
        guard window != nil else { detach(); return }
        var ancestor = superview
        while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
        let candidate = ancestor as? UIScrollView
        guard candidate !== scrollView else { return }
        detach()
        if let candidate {
            scrollView = candidate
            previousDelay = candidate.delaysContentTouches
            candidate.delaysContentTouches = false
        }
    }

    func detach() {
        if let scrollView, let previousDelay, !scrollView.delaysContentTouches {
            scrollView.delaysContentTouches = previousDelay
        }
        scrollView = nil
        previousDelay = nil
    }
}
#endif
