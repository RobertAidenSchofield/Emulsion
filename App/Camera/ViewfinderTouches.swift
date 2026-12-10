import SwiftUI
import UIKit

/// Every touch on the viewfinder, as in the Camera app:
/// - tap: focus and meter there;
/// - touch and hold: AE/AF lock there;
/// - drag up or down while the focus square shows: brighter or darker;
/// - swipe sideways: the next or previous roll in the bag;
/// - pinch: in or out a lens (.5× ↔ 1×).
/// Lives under the viewfinder's buttons, so they keep their own taps.
struct ViewfinderTouchSurface: UIViewRepresentable {
    var onTap: (CGPoint, CGSize) -> Void
    var onHold: (CGPoint, CGSize) -> Void
    /// Whether an up/down drag adjusts exposure right now (the focus square is showing).
    var canAdjustExposure: () -> Bool
    /// An up/down drag: began, then the travel in points (down positive), then ended (nil).
    var onExposureDrag: (CGFloat?) -> Void
    var onExposureDragBegan: () -> Void
    /// A sideways swipe, once it ends: its travel.
    var onSwipe: (CGSize) -> Void
    /// A pinch past a lens: true to zoom in, false to zoom out. At most once per pinch.
    var onPinch: (Bool) -> Void

    func makeUIView(context: Context) -> TouchView { TouchView() }

    func updateUIView(_ view: TouchView, context: Context) { view.handlers = self }

    final class TouchView: UIView, UIGestureRecognizerDelegate {
        var handlers: ViewfinderTouchSurface?
        private var panIsExposure = false
        private var pinchFired = false
        private let tap = UITapGestureRecognizer()
        private let hold = UILongPressGestureRecognizer()
        private let pan = UIPanGestureRecognizer()
        private let pinch = UIPinchGestureRecognizer()

        init() {
            super.init(frame: .zero)
            backgroundColor = .clear
            isMultipleTouchEnabled = true
            tap.addTarget(self, action: #selector(tapped(_:)))
            hold.addTarget(self, action: #selector(held(_:)))
            hold.minimumPressDuration = 0.5
            hold.allowableMovement = 10
            pan.addTarget(self, action: #selector(panned(_:)))
            pan.maximumNumberOfTouches = 1
            pinch.addTarget(self, action: #selector(pinched(_:)))
            tap.require(toFail: hold)     // a hold isn't also a tap
            for g in [tap, hold, pan, pinch] as [UIGestureRecognizer] {
                g.delegate = self
                addGestureRecognizer(g)
            }
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        @objc private func tapped(_ g: UITapGestureRecognizer) {
            handlers?.onTap(g.location(in: self), bounds.size)
        }

        @objc private func held(_ g: UILongPressGestureRecognizer) {
            if g.state == .began { handlers?.onHold(g.location(in: self), bounds.size) }
        }

        @objc private func panned(_ g: UIPanGestureRecognizer) {
            let t = g.translation(in: self)
            switch g.state {
            case .began:
                panIsExposure = abs(t.y) >= abs(t.x)
                if panIsExposure { handlers?.onExposureDragBegan(); handlers?.onExposureDrag(t.y) }
            case .changed:
                if panIsExposure { handlers?.onExposureDrag(t.y) }
            case .ended, .cancelled:
                if panIsExposure { handlers?.onExposureDrag(nil) } else if g.state == .ended { handlers?.onSwipe(CGSize(width: t.x, height: t.y)) }
            default:
                break
            }
        }

        @objc private func pinched(_ g: UIPinchGestureRecognizer) {
            switch g.state {
            case .began: pinchFired = false
            case .changed:
                guard !pinchFired else { return }
                if g.scale > 1.25 { pinchFired = true; handlers?.onPinch(true) }
                else if g.scale < 0.8 { pinchFired = true; handlers?.onPinch(false) }
            default: break
            }
        }

        /// Sideways always pans (to swipe rolls); up and down only while there's an exposure to move.
        override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard g === pan else { return true }
            let t = pan.translation(in: self)
            return abs(t.x) > abs(t.y) || (handlers?.canAdjustExposure() ?? false)
        }

        /// After an AE/AF lock, the same finger can drag the exposure.
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            (g === hold && other === pan) || (g === pan && other === hold)
        }
    }
}

/// The focus square (Camera app style): lands a little large and settles, with the exposure
/// sun beside it, which rides up and down with the exposure. Dims after a moment; without a lock
/// it goes after a few seconds (`onExpire`), with one it stays, dimmed, until the next tap.
struct FocusReticle: View {
    let locked: Bool
    /// −2…+2 EV: where the sun sits beside the square.
    let bias: Float
    let dragging: Bool
    let onExpire: () -> Void
    @State private var settled = false
    @State private var dim = false

    private let side: CGFloat = 76

    var body: some View {
        let sunY = -CGFloat(max(min(bias, 2), -2)) / 2 * (side / 2 + 6)
        RoundedRectangle(cornerRadius: 4)
            .strokeBorder(Em.amber, lineWidth: 1.5)
            .frame(width: side, height: side)
            .overlay(alignment: .trailing) {
                ZStack {
                    if dragging {
                        Rectangle().fill(Em.amber.opacity(0.8)).frame(width: 1, height: side + 12)
                    }
                    Image(systemName: "sun.max.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Em.amber)
                        .shadow(color: .black.opacity(0.5), radius: 2)
                        .offset(y: sunY)
                }
                .frame(width: 24)
                .offset(x: 28)
            }
            .scaleEffect(settled ? 1 : 1.35)
            .opacity(dim && !dragging ? 0.5 : 1)
            .animation(.easeOut(duration: 0.12), value: dragging)
            .task(id: dragging) {
                if !settled { withAnimation(.snappy(duration: 0.25)) { settled = true } }
                guard !dragging else { dim = false; return }
                withAnimation(.easeOut(duration: 0.2)) { dim = false }
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.4)) { dim = true }
                guard !locked else { return }
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { onExpire() }
            }
            .allowsHitTesting(false)
    }
}

/// "AE/AF LOCK", across the top of the viewfinder while focus and exposure are held.
struct LockBanner: View {
    var body: some View {
        Text("AE/AF Lock")
            .emEdge(Em.onAmber)
            .padding(.horizontal, Em.space2).padding(.vertical, 4)
            .background(Em.amber, in: .rect(cornerRadius: 4))
            .allowsHitTesting(false)
            .accessibilityLabel("Focus and exposure locked")
    }
}
