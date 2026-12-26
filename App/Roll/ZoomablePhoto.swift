import SwiftUI
import UIKit

/// Develop's photo, zoomable as in Photos: pinch, double-tap to zoom in on a spot (again to fit),
/// drag to look around while zoomed. Touch and hold reports a press (hold to compare). The zoom
/// survives re-renders of the same picture (slider moves) and resets when its shape changes
/// (crop, rotate) or the space it's shown in does.
struct ZoomablePhoto: UIViewRepresentable {
    let image: CGImage
    var cornerRadius: CGFloat = 0
    var onPress: ((Bool) -> Void)?
    var onZoom: ((CGFloat) -> Void)?
    var requestedZoom: CGFloat? = nil
    var onAdjustment: ((CGPoint?, CGFloat) -> Void)? = nil

    func makeUIView(context: Context) -> ZoomingImageView {
        let view = ZoomingImageView()
        view.cornerRadius = cornerRadius
        return view
    }

    func updateUIView(_ view: ZoomingImageView, context: Context) {
        view.onPress = onPress
        view.onZoom = onZoom
        view.onAdjustment = onAdjustment
        view.cornerRadius = cornerRadius
        view.show(image)
        if let requestedZoom, requestedZoom != view.lastRequest {
            view.lastRequest = requestedZoom
            DispatchQueue.main.async { [weak view] in
                view?.setZoomScale(requestedZoom, animated: !UIAccessibility.isReduceMotionEnabled)
            }
        }
    }

    @MainActor static func dismantleUIView(_ view: ZoomingImageView, coordinator: ()) {
        view.onPress?(false)
        view.onAdjustment?(nil, view.bounds.width)
    }
}

final class ZoomingImageView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var pixelSize = CGSize.zero
    private var fittedFor = CGSize.zero
    private var pressing = false
    var onAdjustment: ((CGPoint?, CGFloat) -> Void)?
    private let adjustmentPan = UIPanGestureRecognizer()
    var lastRequest: CGFloat?
    var onPress: ((Bool) -> Void)?
    var onZoom: ((CGFloat) -> Void)?
    var cornerRadius: CGFloat = 0 { didSet { updateCorners() } }

    init() {
        super.init(frame: .zero)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 8
        bouncesZoom = true
        alwaysBounceVertical = false
        alwaysBounceHorizontal = false
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        backgroundColor = .clear
        clipsToBounds = true
        imageView.contentMode = .scaleToFill
        imageView.layer.masksToBounds = true
        imageView.layer.cornerCurve = .continuous
        imageView.layer.minificationFilter = .trilinear
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)

        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.minimumPressDuration = 0.25
        hold.allowableMovement = 12
        addGestureRecognizer(hold)
        adjustmentPan.maximumNumberOfTouches = 1
        adjustmentPan.addTarget(self, action: #selector(adjustPhoto(_:)))
        addGestureRecognizer(adjustmentPan)
        panGestureRecognizer.require(toFail: adjustmentPan)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// A new render of the photo. Same shape: swap the pixels and keep the zoom.
    func show(_ cg: CGImage) {
        if imageView.image?.cgImage === cg { return }
        let size = CGSize(width: cg.width, height: cg.height)
        let sameShape = pixelSize.width > 0 && abs(size.width / size.height - pixelSize.width / pixelSize.height) < 0.01
        imageView.image = UIImage(cgImage: cg)
        pixelSize = size
        if !sameShape { refit() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != fittedFor { refit() }
    }

    /// Back to the whole picture, fitted and centred.
    private func refit() {
        guard bounds.width > 0, bounds.height > 0, pixelSize.width > 0 else { return }
        fittedFor = bounds.size
        setZoomScale(1, animated: false)
        let scale = min(bounds.width / pixelSize.width, bounds.height / pixelSize.height)
        let fit = CGSize(width: (pixelSize.width * scale).rounded(), height: (pixelSize.height * scale).rounded())
        imageView.frame = CGRect(origin: .zero, size: fit)
        contentSize = fit
        centre()
        updateCorners()
        onZoom?(1)
    }

    /// Keeps a picture smaller than the view in its middle.
    private func centre() {
        let dx = max((bounds.width - contentSize.width) / 2, 0)
        let dy = max((bounds.height - contentSize.height) / 2, 0)
        contentInset = UIEdgeInsets(top: dy, left: dx, bottom: dy, right: dx)
    }

    /// The same rounded corners on screen at any zoom.
    private func updateCorners() {
        imageView.layer.cornerRadius = cornerRadius / max(zoomScale, 1)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centre()
        updateCorners()
        onZoom?(zoomScale)
    }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        if zoomScale > 1.01 {
            setZoomScale(1, animated: !UIAccessibility.isReduceMotionEnabled)
            return
        }
        let target = min(2.5, maximumZoomScale)
        let p = tap.location(in: imageView)
        let size = CGSize(width: bounds.width / target, height: bounds.height / target)
        zoom(to: CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2, width: size.width, height: size.height),
             animated: !UIAccessibility.isReduceMotionEnabled)
    }

    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        if gesture === adjustmentPan { return onAdjustment != nil && zoomScale <= 1.01 && !pressing && !isZooming }
        return super.gestureRecognizerShouldBegin(gesture)
    }

    @objc private func adjustPhoto(_ gesture: UIPanGestureRecognizer) {
        let moving = gesture.state == .began || gesture.state == .changed
        onAdjustment?(moving ? gesture.translation(in: self) : nil, bounds.width)
    }

    @objc private func held(_ hold: UILongPressGestureRecognizer) {
        switch hold.state {
        case .began: setPressing(true)
        case .ended, .cancelled, .failed: setPressing(false)
        default: break
        }
    }

    private func setPressing(_ on: Bool) {
        guard on != pressing else { return }
        pressing = on
        onPress?(on)
    }
}
