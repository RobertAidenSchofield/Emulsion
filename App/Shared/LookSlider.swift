import SwiftUI
import UIKit

/// The ink slider (Emulsion InkSlider, after Negs): label left, value right ("Default" when
/// unchanged); a thin rail with a tick at the default and an amber fill from the default to
/// the knob only once changed. Double-tap resets (light haptic); crossing the default ticks.
///
/// Scrolling past a slider never moves it: the slider only takes a drag that starts sideways
/// (a vertical one goes to the scroll view around it), and it moves by how far the finger
/// travels, not to where it lands, so touching it doesn't change it either. The whole row,
/// label included, is the handle.
struct LookSlider: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    let format: String
    let neutral: Double
    let onChange: (Double) -> Void

    init(_ title: String, value: Double, range: ClosedRange<Double>, step: Double, format: String,
         neutral: Double, onChange: @escaping (Double) -> Void) {
        self.title = title; self.value = value; self.range = range; self.step = step
        self.format = format; self.neutral = neutral; self.onChange = onChange
    }

    /// Set by an editor that wants to know when a slider is being dragged (Develop's Reset waits
    /// for the finger to lift).
    @Environment(SliderActivity.self) private var activity: SliderActivity?
    @State private var resets = 0
    @State private var crossings = 0
    @State private var trackWidth: CGFloat = 1
    /// The value when the drag started; nil while not dragging.
    @State private var dragStart: Double?
    private var changed: Bool { abs(value - neutral) > step / 2 }
    private var readout: String { changed ? String(format: format, value) : "Default" }

    var body: some View {
        VStack(alignment: .leading, spacing: Em.space2) {
            HStack {
                Text(title).font(Em.label).foregroundStyle(Em.ink).lineLimit(1)
                Spacer(minLength: Em.space1)
                Text(readout).font(Em.readout).foregroundStyle(changed || dragStart != nil ? Em.ink : Em.inkMuted)
                    .lineLimit(1).minimumScaleFactor(0.75)
            }
            GeometryReader { geo in
                let w = geo.size.width
                let x = { (v: Double) in CGFloat((v - range.lowerBound) / (range.upperBound - range.lowerBound)) * w }
                ZStack(alignment: .leading) {
                    Capsule().fill(Em.lineStrong).frame(height: 2)
                    Rectangle().fill(Em.inkMuted).frame(width: 1.5, height: 10).offset(x: x(neutral) - 0.75)
                    if changed {
                        Capsule().fill(Em.amber)
                            .frame(width: abs(x(value) - x(neutral)), height: 4)
                            .offset(x: min(x(value), x(neutral)))
                    }
                    Circle().fill(Em.ink).frame(width: 24, height: 24)
                        .scaleEffect(dragStart != nil ? 1.15 : 1)
                        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                        .offset(x: x(value) - 12)
                        .animation(.easeOut(duration: 0.12), value: dragStart != nil)
                }
                .frame(height: 28)
            }
            .frame(height: 28)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { trackWidth = max($0, 1) }
        }
        .padding(.vertical, 6)
        .contentShape(.rect)
        .gesture(SidewaysPan(
            onBegan: { dragStart = value; activity?.dragging = true },
            onChanged: { dx in
                guard let start = dragStart else { return }
                let span = range.upperBound - range.lowerBound
                let raw = min(max(start + Double(dx / trackWidth) * span, range.lowerBound), range.upperBound)
                let snapped = (raw / step).rounded() * step
                guard snapped != value else { return }
                if (value - neutral) * (snapped - neutral) < 0 || (snapped == neutral && value != neutral) { crossings += 1 }
                onChange(snapped)
            },
            onEnded: { dragStart = nil; activity?.dragging = false }))
        .onTapGesture(count: 2) { resets += 1; onChange(neutral) }
        .padding(.vertical, -6)
        .sensoryFeedback(.impact(weight: .light), trigger: resets)
        .sensoryFeedback(.selection, trigger: crossings)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(readout)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onChange(min(value + step * 2, range.upperBound))
            case .decrement: onChange(max(value - step * 2, range.lowerBound))
            @unknown default: break
            }
        }
    }
}

/// Whether one of the sliders under it is being dragged: inject with `.environment(_:)`.
@Observable final class SliderActivity {
    var dragging = false
}

/// A one-finger pan that only starts when the finger moves sideways. Any scroll view under the
/// same touch waits for it to give up, so a vertical drag still scrolls and a sideways one
/// never does. Reports the horizontal travel since the touch went down.
struct SidewaysPan: UIGestureRecognizerRepresentable {
    var onBegan: () -> Void
    var onChanged: (CGFloat) -> Void
    var onEnded: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        switch pan.state {
        case .began:
            onBegan()
            onChanged(pan.translation(in: pan.view).x)
        case .changed:
            onChanged(pan.translation(in: pan.view).x)
        case .ended, .cancelled, .failed:
            onEnded()
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        /// Sideways means clearly more across than up or down, by distance and by speed.
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let t = pan.translation(in: pan.view), v = pan.velocity(in: pan.view)
            return abs(t.x) > abs(t.y) * 1.3 && abs(v.x) >= abs(v.y)
        }

        /// Scroll views wait for this pan to fail before they scroll.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other.view is UIScrollView && other is UIPanGestureRecognizer
        }
    }
}
