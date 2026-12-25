import BraceletCore
import SwiftUI
import UIKit

/// A card swiped to the left to delete it: the gesture is enough, with no button or confirmation.
/// The context menu and the accessibility action do the same; sending is the caller's job.
struct SwipeToDelete<Content: View>: View {
    let isDeleting: Bool
    let error: String?
    let requestDelete: () -> Void
    @ViewBuilder let content: Content
    /// Position during the swipe; zero at rest.
    @State private var offset: CGFloat = 0

    /// Far enough to delete on release.
    private var armed: Bool { Double(offset) <= -SwipeReveal.deleteDistance }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            content
                .contentShape(Rectangle())
                .contextMenu {
                    if !isDeleting {
                        Button(role: .destructive, action: requestDelete) { Label("Delete", systemImage: "trash") }
                    }
                }
                .disabled(isDeleting)
                .opacity(isDeleting ? 0.4 : 1)
                .overlay {
                    if isDeleting { ProgressView("Deleting…").tint(.white).textStyle(13, .bold) }
                }
                .accessibilityAction(named: "Delete") { if !isDeleting { requestDelete() } }
                .background { SwipeRecognizer(isEnabled: !isDeleting, changed: drag, ended: release) }
                .offset(x: offset)
                .background(alignment: .trailing) { if offset < 0 { trail } }
            if let error {
                Text(verbatim: error).textStyle(13, .regular, Theme.redBright)
            }
        }
        .sensoryFeedback(.impact, trigger: armed) { _, now in now }
    }

    /// The red band uncovered by the card; it lights up when releasing will delete.
    private var trail: some View {
        VStack(spacing: 5) {
            Image(systemName: armed ? "trash.fill" : "trash").font(.system(size: 18, weight: .semibold))
            if armed { Text("Release").font(.system(size: 12, weight: .bold)).lineLimit(1).minimumScaleFactor(0.6) }
        }
        .foregroundStyle(.white)
        // On an expanded, very tall card, the icon stays at the top, near the title.
        .padding(.top, 22)
        .frame(width: max(-offset - 8, 0))
        .frame(maxHeight: .infinity, alignment: .top)
        .background(armed ? Theme.redBright : Theme.red, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .clipped()
        .accessibilityHidden(true)
    }

    private func drag(_ translation: CGFloat) {
        offset = CGFloat(SwipeReveal.offset(translation: Double(translation)))
    }

    /// `velocity` nil: gesture cancelled by the system, nothing is deleted.
    private func release(_ velocity: CGFloat?) {
        let delete = velocity.map { SwipeReveal.deletes(offset: Double(offset), velocityX: Double($0)) } ?? false
        withAnimation(.snappy(duration: 0.22)) { offset = 0 }
        if delete { requestDelete() }
    }
}

/// A SwiftUI `DragGesture` can block the scrolling of a `ScrollView`. Here, a `UIPanGestureRecognizer`
/// placed on the scrolling view: it only receives touches made on this card, and only starts for a
/// horizontal gesture. Scrolling waits until it has given up, which it does as soon as a gesture goes vertical.
/// When it starts, the current touch is cancelled: no button of the card fires.
private struct SwipeRecognizer: UIViewRepresentable {
    let isEnabled: Bool
    let changed: (CGFloat) -> Void
    let ended: (CGFloat?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Marker {
        let marker = Marker()
        marker.isUserInteractionEnabled = false
        marker.coordinator = context.coordinator
        context.coordinator.marker = marker
        return marker
    }

    func updateUIView(_ marker: Marker, context: Context) {
        let coordinator = context.coordinator
        coordinator.changed = changed
        coordinator.ended = ended
        coordinator.pan.isEnabled = isEnabled
        marker.attach()
    }

    static func dismantleUIView(_ marker: Marker, coordinator: Coordinator) { coordinator.detach() }

    /// Takes exactly the card's place (without following its offset) and serves as the touch reference.
    final class Marker: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { coordinator?.detach() } else { attach() }
        }

        func attach() {
            guard window != nil, let coordinator else { return }
            var view = superview
            while let current = view, !(current is UIScrollView) { view = current.superview }
            if let scroll = view as? UIScrollView { coordinator.attach(to: scroll) }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var marker: UIView?
        var changed: (CGFloat) -> Void = { _ in }
        var ended: (CGFloat?) -> Void = { _ in }
        lazy var pan: UIPanGestureRecognizer = {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handle))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            return pan
        }()

        func attach(to scroll: UIScrollView) {
            guard pan.view !== scroll else { return }
            detach()
            scroll.addGestureRecognizer(pan)
            scroll.panGestureRecognizer.require(toFail: pan)
        }

        func detach() { pan.view?.removeGestureRecognizer(pan) }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let marker, marker.window != nil else { return false }
            return marker.bounds.contains(touch.location(in: marker))
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            let velocity = pan.velocity(in: pan.view)
            return SwipeReveal.shouldBegin(velocityX: velocity.x, velocityY: velocity.y)
        }

        @objc private func handle() {
            switch pan.state {
            case .began, .changed: changed(pan.translation(in: pan.view).x)
            case .ended: ended(pan.velocity(in: pan.view).x)
            case .cancelled, .failed: ended(nil)
            default: break
            }
        }
    }
}
