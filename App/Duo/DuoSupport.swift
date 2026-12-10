import MetalKit
import SwiftUI
import UIKit

/// Reads the hinge with UIHingeInteraction (iOS 27.1; SwiftUI has no hinge modifier in this SDK).
/// `status` is nil on devices without a hinge. The hinge picks *modes* (waist-level finder);
/// layout comes from reserved regions, never from the angle.
struct HingeReader: UIViewRepresentable {
    let onChange: (UIHinge.Status?, CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onChange: onChange) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        let coordinator = context.coordinator
        view.addInteraction(UIHingeInteraction { _, update in
            coordinator.onChange(update.hinge?.status, update.hinge?.angle ?? 0)
        })
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.onChange = onChange }

    final class Coordinator {
        var onChange: (UIHinge.Status?, CGFloat) -> Void
        init(onChange: @escaping (UIHinge.Status?, CGFloat) -> Void) { self.onChange = onChange }
    }
}

/// What the outer display shows the person being photographed: the live film viewfinder,
/// mirrored like a mirror, the film's name, and the self-timer countdown.
struct SubjectView: View {
    let renderer: LivePreviewRenderer
    let filmName: String
    let countdown: Int?

    var body: some View {
        ZStack {
            Color.black
            SecondaryMetalView(renderer: renderer)
            VStack {
                Spacer()
                Text(filmName)
                    .font(.headline)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(.black.opacity(0.5), in: .capsule)
                    .padding(.bottom, 24)
            }
            if let countdown {
                Text("\(countdown)")
                    .font(.system(size: 180, weight: .bold, design: .rounded))
                    .shadow(radius: 12)
                    .contentTransition(.numericText(countsDown: true))
            }
        }
        .foregroundStyle(.white)
        .ignoresSafeArea()
    }
}

/// A second Metal view of the live viewfinder: 15 fps (heat), mirrored, filling the display.
struct SecondaryMetalView: UIViewRepresentable {
    let renderer: LivePreviewRenderer

    func makeCoordinator() -> SecondaryViewfinder {
        SecondaryViewfinder(renderer: renderer, style: ViewfinderStyle(fill: true, mirrored: true))
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: renderer.device)
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.preferredFramesPerSecond = 15
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {}
}
