import SwiftUI

/// The crop tool's canvas: the whole picture, the area outside the crop dimmed, thirds inside the
/// frame. Drag a corner to resize (keeping the locked aspect), drag inside to move.
struct CropCanvas: View {
    let image: CGImage
    /// Normalised, top-left origin.
    let rect: CGRect
    /// Width ÷ height in pixels, nil = free.
    let aspect: Double?
    let onChange: (CGRect) -> Void

    @State private var start: CGRect?
    private let minSide: CGFloat = 0.08

    var body: some View {
        GeometryReader { geo in
            let fit = fitted(in: geo.size)
            let r = CGRect(x: fit.minX + rect.minX * fit.width, y: fit.minY + rect.minY * fit.height,
                           width: rect.width * fit.width, height: rect.height * fit.height)
            ZStack(alignment: .topLeading) {
                Image(decorative: image, scale: 1).resizable()
                    .frame(width: fit.width, height: fit.height)
                    .offset(x: fit.minX, y: fit.minY)
                // Dim outside the frame.
                Path { p in p.addRect(fit); p.addRect(r) }
                    .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                    .allowsHitTesting(false)
                ThirdsGrid().stroke(.white.opacity(0.35), lineWidth: 0.5)
                    .frame(width: r.width, height: r.height).offset(x: r.minX, y: r.minY)
                    .allowsHitTesting(false)
                Rectangle().strokeBorder(.white, lineWidth: 1.5)
                    .frame(width: r.width, height: r.height).offset(x: r.minX, y: r.minY)
                    .contentShape(.rect)
                    .gesture(drag(fit: fit) { s, d in moved(s, d) })
                    .accessibilityLabel("Crop frame")
                ForEach(Corner.allCases, id: \.self) { corner in
                    let p = corner.point(in: r)
                    CornerMark(corner: corner)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                        .position(p)
                        .gesture(drag(fit: fit) { s, d in resized(s, d, corner: corner, fit: fit) })
                        .accessibilityHidden(true)
                }
            }
        }
    }

    /// The picture fitted (aspect-fit) and centred in the canvas.
    private func fitted(in size: CGSize) -> CGRect {
        let inset: CGFloat = 12    // room for the corner handles
        let avail = CGSize(width: max(size.width - 2 * inset, 1), height: max(size.height - 2 * inset, 1))
        let a = CGFloat(image.width) / CGFloat(max(image.height, 1))
        let w = min(avail.width, avail.height * a), h = w / a
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    private func drag(fit: CGRect, _ update: @escaping (CGRect, CGSize) -> CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { g in
                let s = start ?? rect
                if start == nil { start = rect }
                let d = CGSize(width: g.translation.width / fit.width, height: g.translation.height / fit.height)
                onChange(update(s, d))
            }
            .onEnded { _ in start = nil }
    }

    private func moved(_ s: CGRect, _ d: CGSize) -> CGRect {
        CGRect(x: min(max(s.minX + d.width, 0), 1 - s.width), y: min(max(s.minY + d.height, 0), 1 - s.height),
               width: s.width, height: s.height)
    }

    private func resized(_ s: CGRect, _ d: CGSize, corner: Corner, fit: CGRect) -> CGRect {
        let anchor = corner.opposite.point(in: s)
        let moving = corner.point(in: s)
        let p = CGPoint(x: min(max(moving.x + d.width, 0), 1), y: min(max(moving.y + d.height, 0), 1))
        var w = max(abs(p.x - anchor.x), minSide), h = max(abs(p.y - anchor.y), minSide)
        if let aspect {
            let n = CGFloat(aspect) * fit.height / fit.width        // width ÷ height in 0–1 units
            if w / h > n { w = h * n } else { h = w / n }
        }
        let x = p.x < anchor.x ? anchor.x - w : anchor.x
        let y = p.y < anchor.y ? anchor.y - h : anchor.y
        let r = CGRect(x: x, y: y, width: w, height: h)
        // Keep inside the picture (the aspect keeps its shape by shrinking, never by spilling over).
        guard r.minX >= -0.0001, r.minY >= -0.0001, r.maxX <= 1.0001, r.maxY <= 1.0001 else { return rect }
        return r
    }

    enum Corner: CaseIterable {
        case topLeading, topTrailing, bottomLeading, bottomTrailing

        func point(in r: CGRect) -> CGPoint {
            switch self {
            case .topLeading: CGPoint(x: r.minX, y: r.minY)
            case .topTrailing: CGPoint(x: r.maxX, y: r.minY)
            case .bottomLeading: CGPoint(x: r.minX, y: r.maxY)
            case .bottomTrailing: CGPoint(x: r.maxX, y: r.maxY)
            }
        }

        var opposite: Corner {
            switch self {
            case .topLeading: .bottomTrailing
            case .topTrailing: .bottomLeading
            case .bottomLeading: .topTrailing
            case .bottomTrailing: .topLeading
            }
        }
    }

    /// An L-shaped corner handle.
    private struct CornerMark: View {
        let corner: Corner
        var body: some View {
            Canvas { ctx, size in
                let c = CGPoint(x: size.width / 2, y: size.height / 2)
                let l: CGFloat = 16
                let dx: CGFloat = (corner == .topLeading || corner == .bottomLeading) ? 1 : -1
                let dy: CGFloat = (corner == .topLeading || corner == .topTrailing) ? 1 : -1
                var p = Path()
                p.move(to: CGPoint(x: c.x, y: c.y + dy * l))
                p.addLine(to: c)
                p.addLine(to: CGPoint(x: c.x + dx * l, y: c.y))
                ctx.stroke(p, with: .color(.white), style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
            }
        }
    }
}
