import SwiftUI
import UIKit

/// Emulsion design tokens (Emulsion/tokens.json). Colours resolve per theme: Dark (camera)
/// and Light (library). Type maps to Dynamic Type styles at the tokens' Large sizes.
enum Em {
    // MARK: Colour
    static let bg = color(0x0e0e10, 0xf6f4f0)
    static let surfaceLowest = color(0x09090b, 0xffffff)
    static let surface = color(0x18181b, 0xffffff)
    static let surfaceRaised = color(0x232327, 0xefece6)
    static let line = color(0x2e2e33, 0xddd8cf)
    static let lineStrong = color(0x706d75, 0x8c867d)
    static let ink = color(0xf4f2ee, 0x16151a)
    static let inkMuted = color(0xa3a0a8, 0x5e5a63)
    static let amber = color(0xffa630, 0xa85400)
    static let onAmber = color(0x1a1206, 0xffffff)
    static let amberSoft = color(0x3a2a12, 0xfbe7cc)
    static let amberInk = color(0xffa630, 0x7a3e00)
    static let layerCyan = color(0x3cc8d8, 0x0e7c89)
    static let layerMagenta = color(0xe0559a, 0xb0306e)
    static let layerYellow = color(0xf2c94c, 0x8a6a00)
    static let danger = color(0xff6b5e, 0xc2382b)
    /// The viewfinder's spirit level (camera only, so one value).
    static let level = Color(red: 0.36, green: 0.86, blue: 0.42)
    static let scrim = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(white: 0, alpha: 0.55) : UIColor(red: 22 / 255, green: 21 / 255, blue: 26 / 255, alpha: 0.45) })

    private static func color(_ dark: UInt32, _ light: UInt32) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) })
    }

    // MARK: Type (default Large sizes from the tokens; scale with Dynamic Type)
    static let display = Font.largeTitle.bold()                                   // 34/40 700
    static let title = Font.title2.weight(.semibold)                              // 22/28 600
    static let headline = Font.headline                                           // 17/22 600
    static let body = Font.body                                                   // 17/22 400
    static let callout = Font.subheadline                                         // 15/20 400
    static let label = Font.footnote.weight(.semibold)                            // 13/16 600
    static let labelSm = Font.caption2.weight(.medium)                            // 11/14 500
    static let edge = Font.system(.caption2, design: .monospaced).weight(.semibold) // 11/14 600, tracked, uppercase
    static let readout = Font.system(.subheadline, design: .monospaced).weight(.medium).monospacedDigit() // 15/20 500

    // MARK: Space and shape
    static let space1: CGFloat = 4, space2: CGFloat = 8, space3: CGFloat = 12, space4: CGFloat = 16
    static let space6: CGFloat = 24, space8: CGFloat = 32, tapMin: CGFloat = 44
    static let radiusSm: CGFloat = 8, radiusMd: CGFloat = 14, radiusLg: CGFloat = 22, radiusXl: CGFloat = 24

    /// Category dot colour for a shelf group (logo layer colours; never state or text).
    static func groupDot(_ group: String) -> Color {
        switch group {
        case "Warm & golden": layerYellow
        case "Clean & natural", "Cinema": layerCyan
        case "Vivid", "Slide": layerMagenta
        default: inkMuted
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
        font(Em.edge).tracking(1.3).textCase(.uppercase).foregroundStyle(color)
    }
}

// MARK: Shutter

/// The Camera app's shutter: a 76 pt white ring, a dark gap, a white disc. Pressed: the disc
/// shrinks a little, with a medium haptic. The disc dims during capture. A running timer stays cancellable.
struct EmShutter: View {
    var busy = false
    var cancel = false
    var haptics = true
    var diameter: CGFloat = 76
    let action: () -> Void

    var body: some View {
        let inner = max(diameter - 14, 44)
        Button(action: action) {
            ZStack {
                Circle().strokeBorder(.white, lineWidth: 4).frame(width: diameter, height: diameter)
                Circle().fill(.white.opacity(busy ? 0.55 : 1)).frame(width: inner, height: inner)
            }
            .overlay { if cancel { Text("Cancel").font(Em.label).foregroundStyle(.black).frame(width: inner - 4).lineLimit(1).minimumScaleFactor(0.4) } }
            .contentShape(.circle)
        }
        .buttonStyle(ShutterPress())
        .sensoryFeedback(.impact(weight: .medium), trigger: busy) { old, new in haptics && !old && new }
        .accessibilityLabel(cancel ? "Cancel timer" : (busy ? "Capturing" : "Shutter"))
    }

    private struct ShutterPress: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.scaleEffect(configuration.isPressed ? 0.92 : 1)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
        }
    }
}

// MARK: Spectral label

/// Marks a film that runs the spectral engine (the full spektrafilm simulation). `iconOnly` for
/// small round swatches; everywhere else it says "Spectral".
struct SpectralMark: View {
    var iconOnly = false

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "rainbow").symbolRenderingMode(.multicolor)
                .font(.system(size: iconOnly ? 10 : 9, weight: .bold))
            if !iconOnly { Text("Spectral").font(.system(size: 9, weight: .bold, design: .monospaced)).tracking(0.8).textCase(.uppercase) }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, iconOnly ? 4 : 6).padding(.vertical, 3)
        .background(.black.opacity(0.62), in: .capsule)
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
        .foregroundStyle(selected ? Em.amberInk : Em.ink)
        .background(selected ? Em.amberSoft : Em.surfaceRaised, in: .capsule)
        .overlay(Capsule().strokeBorder(selected ? Em.amber : Em.lineStrong, lineWidth: 1))
    }
}

// MARK: Collection navigation

enum EmTab: String, CaseIterable { case camera = "Camera", shelf = "Shelf", roll = "Roll", library = "Library" }

struct CollectionHeader: View {
    @Binding var selection: EmTab

    var body: some View {
        HStack {
            Button { selection = .camera } label: {
                Image(systemName: "chevron.down").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Back to camera")
            Spacer()
            if selection != .shelf {
                Button {
                    selection = selection == .roll ? .library : .roll
                } label: {
                    Label(selection == .roll ? "Library" : "Roll",
                          systemImage: selection == .roll ? "photo.on.rectangle" : "film")
                        .font(.subheadline).frame(minHeight: 44)
                }
                .foregroundStyle(Em.amber)
            }
        }
        .padding(.horizontal, 16)
        .overlay {
            Text(selection == .shelf ? "Films" : selection.rawValue)
                .font(.headline).accessibilityAddTraits(.isHeader)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .background(.black)
    }
}

// MARK: Buttons

/// Pill buttons: one primary (amber) per screen; default; plain.
struct EmButtonStyle: ButtonStyle {
    enum Kind { case primary, standard, plain }
    var kind: Kind = .standard

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Em.headline)
            .padding(.horizontal, Em.space4)
            .frame(minHeight: Em.tapMin)
            .foregroundStyle(kind == .primary ? Em.onAmber : Em.ink)
            .background {
                switch kind {
                case .primary: Capsule().fill(Em.amber)
                case .standard: Capsule().fill(Em.surfaceRaised).overlay(Capsule().strokeBorder(Em.lineStrong, lineWidth: 1))
                case .plain: Color.clear
                }
            }
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// A round 44 pt icon button on the camera (flash, flip).
struct EmIconButton: View {
    let symbol: String
    let label: String
    var active = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(active ? Em.amber : Em.ink)
                .frame(width: Em.tapMin, height: Em.tapMin)
                .background(Em.surfaceRaised, in: .circle)
        }
        .accessibilityLabel(label)
    }
}

/// Compact 36 pt circular icon button (44 pt accessible tap area) used in settings/export sheets.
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

struct TactileScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.easeOut(duration: 0.09), value: configuration.isPressed)
    }
}

/// Develop owns its navigation controls while editing.
struct HidesCollectionHeaderKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}
