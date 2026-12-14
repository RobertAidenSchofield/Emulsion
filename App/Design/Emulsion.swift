import SwiftUI
import UIKit

/// Emulsion design tokens. Colours resolve per theme: Dark (camera & darkroom)
/// and Light (library/shelf when system is light). Type maps to Dynamic Type styles.
enum Em {
    // MARK: Colour
    static let bg = color(0x121415, 0xF9F9FA)
    static let surfaceLowest = color(0x0C0E0F, 0xFFFFFF)
    static let surfaceLow = color(0x1A1C1D, 0xF3F3F4)
    static let surface = color(0x1E2021, 0xEEEEEF)
    static let surfaceRaised = color(0x282A2B, 0xE8E8E9)
    static let surfaceHighest = color(0x333536, 0xE2E2E3)
    static let line = color(0x524534, 0xD7C3AE)
    static let lineStrong = color(0x9F8E7A, 0x857462)
    static let ink = color(0xE2E2E3, 0x1A1C1D)
    static let inkMuted = color(0xD7C3AE, 0x524534)
    static let amber = color(0xF5A623, 0xF5A623)
    static let onAmber = color(0x452B00, 0x644000)
    static let amberSoft = color(0x3A2A12, 0xF4DFC9)
    static let amberInk = color(0xFFC880, 0x835500)
    static let shutterWhite = Color(uiColor: UIColor(hex: 0xF7F7F8))
    static let layerCyan = color(0x3CC8D8, 0x0E7C89)
    static let layerMagenta = color(0xFAB3C8, 0x854E60)
    static let layerYellow = color(0xF0CC93, 0x755A2C)
    static let danger = color(0xFFB4AB, 0xBA1A1A)
    /// The viewfinder's spirit level (camera only, so one value).
    static let level = Color(red: 0.36, green: 0.86, blue: 0.42)
    static let scrim = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 12 / 255, green: 14 / 255, blue: 15 / 255, alpha: 0.82)
        : UIColor(red: 26 / 255, green: 28 / 255, blue: 29 / 255, alpha: 0.50) })

    private static func color(_ dark: UInt32, _ light: UInt32) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) })
    }

    // MARK: Type (scales with Dynamic Type)
    static let display = Font.system(.title, design: .default).weight(.semibold)             // ~28/34 600
    static let title = Font.title2.weight(.semibold)                                         // 22/28 600
    static let headline = Font.headline                                                      // 17/22 600
    static let body = Font.subheadline                                                       // 15/20 400
    static let callout = Font.subheadline                                                    // 15/20 400
    static let label = Font.footnote.weight(.semibold)                                       // 13/18 600
    static let labelSm = Font.caption2.weight(.medium)                                       // 11/14 500
    static let edge = Font.system(.caption2, design: .monospaced).weight(.medium).monospacedDigit()
    static let readout = Font.system(.subheadline, design: .monospaced).weight(.medium).monospacedDigit()

    // MARK: Space and shape
    static let space1: CGFloat = 4, space2: CGFloat = 8, space3: CGFloat = 12, space4: CGFloat = 16
    static let space6: CGFloat = 24, space8: CGFloat = 32, tapMin: CGFloat = 44
    static let radiusSm: CGFloat = 6, radiusMd: CGFloat = 12, radiusLg: CGFloat = 16, radiusXl: CGFloat = 24

    /// Category dot colour for a shelf group (logo layer colours; never state or text).
    static func groupDot(_ group: String) -> Color {
        switch group {
        case "Warm & golden": layerYellow
        case "Clean & natural", "Cinema": layerCyan
        case "Vivid", "Slide": layerMagenta
        default: lineStrong
        }
    }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                  blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }
}

extension View {
    /// The film-edge style: mono, uppercase, tracked. For numbers and codes, never sentences.
    func emEdge(_ color: Color = Em.inkMuted) -> some View {
        font(Em.edge).tracking(0.8).textCase(.uppercase).foregroundStyle(color)
    }
}

// MARK: Shutter

/// Tactile shutter button: an 80 pt shutter-white ring with a shutter-white disc inside.
/// Pressed: scales to 0.90 in 90 ms ease-out with optional medium haptic feedback.
struct EmShutter: View {
    var busy = false
    var hapticsEnabled = true
    var diameter: CGFloat = 80
    let action: () -> Void

    var body: some View {
        let inner = max(diameter - 16, 44)
        Button(action: action) {
            ZStack {
                Circle()
                    .strokeBorder(Em.shutterWhite.opacity(0.9), lineWidth: 4)
                    .frame(width: diameter, height: diameter)
                Circle()
                    .fill(Em.shutterWhite.opacity(busy ? 0.55 : 1))
                    .frame(width: inner, height: inner)
            }
            .contentShape(.circle)
        }
        .buttonStyle(ShutterPress())
        .sensoryFeedback(.impact(weight: .medium), trigger: busy) { old, new in
            hapticsEnabled && !old && new
        }
        .accessibilityLabel("Take photo")
    }

    private struct ShutterPress: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .scaleEffect(configuration.isPressed ? 0.90 : 1)
                .animation(.easeOut(duration: 0.09), value: configuration.isPressed)
        }
    }
}

// MARK: Spectral label

/// Marks a film that runs the spectral engine (the full spektrafilm simulation).
struct SpectralMark: View {
    var iconOnly = false

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "rainbow").symbolRenderingMode(.multicolor)
                .font(.system(size: iconOnly ? 10 : 9, weight: .bold))
            if !iconOnly {
                Text("Spectral")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .tracking(0.6)
                    .textCase(.uppercase)
            }
        }
        .foregroundStyle(Em.shutterWhite)
        .padding(.horizontal, iconOnly ? 5 : 7).padding(.vertical, 3)
        .background(Em.surfaceLowest.opacity(0.85), in: .capsule)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Spectral engine")
    }
}

// MARK: Roll chip

/// One roll in the bag: a live round swatch of the viewfinder on that stock, and its short name.
struct EmRollChip<Swatch: View>: View {
    let name: String
    let selected: Bool
    @ViewBuilder let swatch: () -> Swatch

    var body: some View {
        HStack(spacing: Em.space2) {
            swatch()
                .frame(width: 28, height: 28)
                .clipShape(.circle)
            Text(name).font(Em.label).lineLimit(1)
        }
        .padding(.leading, 6).padding(.trailing, 14)
        .frame(minHeight: Em.tapMin)
        .foregroundStyle(selected ? Em.onAmber : Em.ink)
        .background(selected ? Em.amber : Em.surfaceRaised, in: .capsule)
        .overlay(Capsule().strokeBorder(selected ? Em.amber : Em.line, lineWidth: 1))
    }
}

// MARK: Tab bar

enum EmTab: String, CaseIterable { case camera = "Camera", shelf = "Shelf", roll = "Roll", library = "Library" }

/// The app's primary bottom navigation pill: Camera / Shelf / Roll / Library.
/// Active tab sits on `surfaceHighest` with a 2 pt amber bottom bar.
struct EmTabBar: View {
    @Binding var selection: EmTab

    var body: some View {
        HStack(spacing: Em.space1) {
            ForEach(EmTab.allCases, id: \.self) { tab in
                let on = tab == selection
                Button {
                    withAnimation(.easeOut(duration: 0.14)) { selection = tab }
                } label: {
                    Text(tab.rawValue)
                        .font(Em.labelSm.weight(.semibold))
                        .foregroundStyle(on ? Em.ink : Em.inkMuted)
                        .padding(.horizontal, Em.space3)
                        .frame(minHeight: 34)
                        .background {
                            if on {
                                Capsule()
                                    .fill(Em.surfaceHighest)
                                    .overlay(alignment: .bottom) {
                                        Capsule()
                                            .fill(Em.amber)
                                            .frame(height: 2)
                                            .padding(.horizontal, 10)
                                    }
                            }
                        }
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(Em.space1)
        .background(Em.surfaceLow, in: .capsule)
        .overlay(Capsule().strokeBorder(Em.line, lineWidth: 1))
    }
}

// MARK: Shared Utility Controls (Redesigned Chrome)

/// Compact 36 pt circular icon button (44 pt accessible tap area) matching the redesign chrome.
struct EmCircleButton: View {
    let symbol: String
    let label: String
    var active = false
    var size: CGFloat = 36
    var hitSize: CGFloat = Em.tapMin
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size > 40 ? 18 : 15, weight: .medium))
                .foregroundStyle(active ? Em.amber : Em.ink)
                .frame(width: size, height: size)
                .background(Em.surface, in: .circle)
                .overlay(Circle().strokeBorder(Em.line, lineWidth: 1))
                .frame(minWidth: hitSize, minHeight: hitSize)
                .contentShape(.circle)
        }
        .buttonStyle(TactileScaleStyle())
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// Compact pill chip for utility toggles (aspect ratio, RAW, AUTO/MANUAL, Select, Develop).
struct EmUtilityChip: View {
    let title: String
    var mono = true
    var active = false
    var filled = false
    var compact = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(mono ? Em.edge : Em.labelSm.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .foregroundStyle(filled ? Em.onAmber : (active ? Em.amber : Em.ink))
                .padding(.horizontal, compact ? Em.space2 : Em.space3)
                .frame(minHeight: compact ? 30 : 32)
                .background(filled ? Em.amber : (active ? Em.surfaceRaised : Em.surface), in: .capsule)
                .overlay(Capsule().strokeBorder(filled ? Em.amber : Em.line, lineWidth: 1))
                .frame(minHeight: compact ? 36 : Em.tapMin)
                .contentShape(.capsule)
        }
        .buttonStyle(TactileScaleStyle())
    }
}

/// Full-width 2-segment pill switcher (`Contact sheet | Best frames`, `All Photos | Albums`).
struct EmSegmentedPill: View {
    let leftTitle: String
    let rightTitle: String
    @Binding var isRightSelected: Bool

    var body: some View {
        HStack(spacing: Em.space1) {
            segment(leftTitle, selected: !isRightSelected) {
                withAnimation(.easeOut(duration: 0.14)) { isRightSelected = false }
            }
            segment(rightTitle, selected: isRightSelected) {
                withAnimation(.easeOut(duration: 0.14)) { isRightSelected = true }
            }
        }
        .padding(Em.space1)
        .background(Em.surfaceLow, in: .capsule)
        .overlay(Capsule().strokeBorder(Em.line, lineWidth: 1))
    }

    private func segment(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(Em.label)
                .foregroundStyle(selected ? Em.amber : Em.inkMuted)
                .frame(maxWidth: .infinity, minHeight: 36)
                .background(selected ? Em.surfaceHighest : .clear, in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct TactileScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.easeOut(duration: 0.09), value: configuration.isPressed)
    }
}

// MARK: Buttons

/// Pill buttons: one primary (amber) per screen; default; plain.
struct EmButtonStyle: ButtonStyle {
    enum Kind { case primary, standard, plain }
    var kind: Kind = .standard

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Em.label)
            .padding(.horizontal, Em.space4)
            .frame(minHeight: Em.tapMin)
            .foregroundStyle(kind == .primary ? Em.onAmber : Em.ink)
            .background {
                switch kind {
                case .primary: Capsule().fill(Em.amber)
                case .standard: Capsule().fill(Em.surface).overlay(Capsule().strokeBorder(Em.line, lineWidth: 1))
                case .plain: Color.clear
                }
            }
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.09), value: configuration.isPressed)
    }
}

/// A round 44 pt icon button on the camera (flash, flip).
struct EmIconButton: View {
    let symbol: String
    let label: String
    var active = false
    let action: () -> Void

    var body: some View {
        EmCircleButton(symbol: symbol, label: label, active: active, size: 44, action: action)
    }
}

/// Screens that hide the tab bar (Develop opens from a photo, never under the tabs).
struct HidesTabBarKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}
