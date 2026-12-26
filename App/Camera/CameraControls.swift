import SwiftUI

// Pieces of the camera's controls, in every layout: film tiles with their name up a coloured
// band, and the ruler that sets exposure, ISO and shutter (upright, or laid across).

/// One film: its name runs up a band down the tile's left side, over a block of the film's
/// shelf colour; the rest is the picture (a live view through that film). The loaded film's
/// band is white.
struct FilmTile<Picture: View>: View {
    let name: String
    let accent: Color
    let selected: Bool
    var spectral = false
    var height: CGFloat = 72
    var bandWidth: CGFloat = 24
    @ViewBuilder let picture: () -> Picture

    var body: some View {
        let accentHeight = (height * 0.18).rounded()
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                Text(name)
                    .font(.system(size: bandWidth * 0.56, weight: .bold).width(.condensed))
                    .foregroundStyle(selected ? Color.black : Em.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    // Laid out across, then turned to read bottom to top, starting by the colour block.
                    .frame(width: height - accentHeight - 8, height: bandWidth, alignment: .leading)
                    .rotationEffect(.degrees(-90))
                    .frame(width: bandWidth, height: height - accentHeight)
                accent.frame(height: accentHeight)
            }
            .frame(width: bandWidth)
            .background(selected ? Color.white : Em.surfaceRaised.mix(with: accent, by: 0.28))

            picture()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .overlay(alignment: .topTrailing) {
                    if spectral { SpectralMark(iconOnly: true).padding(4) }
                }
        }
        .frame(height: height)
        .clipShape(.rect(cornerRadius: 12))
        .contentShape(.rect(cornerRadius: 12))
    }
}

/// A ruler that slides under a fixed amber mark: drag it to set a value. Up (or right, laid
/// across) is always brighter (more exposure, higher ISO, a longer shutter). Full stops get a
/// longer tick and their label; the value itself shows elsewhere (the settings or the EV tile).
struct RulerDial: View {
    let stops: [ExposureStops.Stop]
    let index: Int
    let label: String
    var axis: Axis = .vertical
    let onChange: (Int) -> Void
    var onReset: (() -> Void)?

    /// Where the ruler is while a finger moves it (fractional index); nil at rest.
    @State private var live: Double?
    @State private var dragStart: Double?

    /// Laid across, the labels need more room between them.
    private var spacing: CGFloat { axis == .vertical ? 10 : 14 }

    var body: some View {
        let position = live ?? Double(index)
        let across = axis == .horizontal
        Canvas { context, size in
            let mid = CGPoint(x: size.width / 2, y: size.height / 2)
            let half = across ? mid.x : mid.y
            let first = max(0, Int((position - Double(half / spacing)).rounded(.down)) - 1)
            let last = min(stops.count - 1, Int((position + Double(half / spacing)).rounded(.up)) + 1)
            guard first <= last else { return }
            for i in first...last {
                // Along the ruler: higher stops up (vertical) or to the right (across).
                let along = CGFloat(Double(i) - position) * spacing
                let point = across ? CGPoint(x: mid.x + along, y: mid.y - 6) : CGPoint(x: mid.x, y: mid.y - along)
                let stop = stops[i]
                let w: CGFloat = stop.major ? 26 : 14
                // Fade towards the ends, as a ruler going round a drum.
                let fade = max(0, 1 - abs(along) / half)
                var tick = Path()
                if across {
                    tick.move(to: CGPoint(x: point.x, y: point.y - w / 2))
                    tick.addLine(to: CGPoint(x: point.x, y: point.y + w / 2))
                } else {
                    tick.move(to: CGPoint(x: point.x - w / 2, y: point.y))
                    tick.addLine(to: CGPoint(x: point.x + w / 2, y: point.y))
                }
                context.stroke(tick, with: .color(.white.opacity((stop.major ? 0.85 : 0.45) * fade)), lineWidth: stop.major ? 1.5 : 1)
                if stop.major, abs(along) > (across ? 16 : 8) {
                    let text = Text(stop.label).font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.7 * fade))
                    if across {
                        context.draw(text, at: CGPoint(x: point.x, y: point.y + w / 2 + 4), anchor: .top)
                    } else {
                        context.draw(text, at: CGPoint(x: point.x + w / 2 + 6, y: point.y), anchor: .leading)
                    }
                }
            }
            var mark = Path()
            if across {
                mark.move(to: CGPoint(x: mid.x, y: mid.y - 6 - 20))
                mark.addLine(to: CGPoint(x: mid.x, y: mid.y - 6 + 20))
            } else {
                mark.move(to: CGPoint(x: mid.x - 22, y: mid.y))
                mark.addLine(to: CGPoint(x: mid.x + 22, y: mid.y))
            }
            context.stroke(mark, with: .color(Em.amber), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
        }
        .contentShape(.rect)
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { g in
                    let start = dragStart ?? Double(index)
                    dragStart = start
                    // Up, or right: brighter stops come to the mark.
                    let travel = across ? g.translation.width : -g.translation.height
                    let p = min(max(start + Double(travel / spacing), 0), Double(stops.count - 1))
                    live = p
                    let snapped = Int(p.rounded())
                    if snapped != index { onChange(snapped) }
                }
                .onEnded { _ in
                    withAnimation(.snappy(duration: 0.2)) { live = nil }
                    dragStart = nil
                }
        )
        .onTapGesture(count: 2) { onReset?() }
        .sensoryFeedback(.selection, trigger: index)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(stops.indices.contains(index) ? stops[index].label : "")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: if index < stops.count - 1 { onChange(index + 1) }
            case .decrement: if index > 0 { onChange(index - 1) }
            @unknown default: break
            }
        }
    }
}

/// The settings' readouts: a small label over an amber value, in a narrow face, like the
/// printing on a camera's top plate. `active`: its dial is open. `compact`: in a row across a
/// phone's picture.
struct SideReadout: View {
    let title: String?
    let value: String
    var active = false
    var dimmed = false
    var compact = false

    var body: some View {
        VStack(spacing: compact ? 0 : 2) {
            if let title {
                Text(title).font(.system(size: compact ? 10 : 13, weight: .medium).width(.condensed)).foregroundStyle(Em.amber.opacity(0.85))
            }
            Text(value)
                .font(.system(size: compact ? 16 : 22, weight: .medium).width(.condensed).monospacedDigit())
                .foregroundStyle(dimmed ? Em.inkMuted : Em.amber)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .padding(.horizontal, compact ? 4 : 6).padding(.vertical, compact ? 2 : 6)
        .frame(minWidth: compact ? 48 : 72, minHeight: Em.tapMin)
        .background(active ? Em.amber.opacity(0.18) : .clear, in: .rect(cornerRadius: 10))
        .contentShape(.rect)
    }
}

/// Rule-of-thirds lines, dashed.
struct DashedThirds: View {
    var body: some View {
        ThirdsGrid()
            .stroke(.white.opacity(0.5), style: StrokeStyle(lineWidth: 0.75, dash: [5, 5]))
            .shadow(color: .black.opacity(0.25), radius: 0.5)
            .allowsHitTesting(false)
    }
}

/// A fixed scale for exposure and a moving scale for Develop. Both use the same drag distance.
struct AdjustmentScale: View {
    let value: Double
    let limit: Double
    let step: Double
    let label: String
    let readout: String
    var fixed = false
    let change: (Double) -> Void
    @State private var start: Double?

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width - 34, 1)
            Canvas { context, size in
                let center = size.width / 2
                let offset = CGFloat(value / limit) * width / 2
                let middle = fixed ? center : center - offset
                for i in -20...20 {
                    let x = middle + CGFloat(i) * width / 40
                    let major = i.isMultiple(of: 10)
                    let y: CGFloat = fixed ? 27 : 20
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: y))
                    line.addLine(to: CGPoint(x: x, y: y + (major ? 13 : 7)))
                    context.stroke(line, with: .color(.white.opacity(major ? 0.95 : 0.53)), lineWidth: 1)
                    if fixed && major {
                        let text = Text(String(format: "%+d", i / 10).replacingOccurrences(of: "+0", with: "0"))
                            .font(.system(size: 13).monospacedDigit()).foregroundStyle(.white)
                        context.draw(text, at: CGPoint(x: x, y: 12))
                    }
                }
                let x = fixed ? center + offset : center
                let y: CGFloat = fixed ? 23 : 11
                context.fill(Path(CGRect(x: x - 1, y: y, width: 2, height: fixed ? 19 : 30)), with: .color(Em.amber))
            }
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 2).onChanged { drag in
                if start == nil { start = value }
                let next = (start ?? value) + Double(drag.translation.width / width) * 2 * limit
                update(next)
            }.onEnded { _ in start = nil })
            .onTapGesture(count: 2) { change(0) }
        }
        .frame(height: 46)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(readout)
        .accessibilityAdjustableAction { direction in update(value + (direction == .increment ? step : -step)) }
        .accessibilityAction(named: "Reset") { change(0) }
    }

    private func update(_ next: Double) {
        let snapped = min(limit, max(-limit, (next / step).rounded() * step))
        if abs(snapped - value) > step / 2 { change(snapped) }
    }
}
