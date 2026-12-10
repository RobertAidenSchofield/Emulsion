import CoreMotion
import SwiftUI

/// A level across the middle of the viewfinder. It shows only when the iPhone is near level
/// (within 10°), like a spirit level: a thin green line, broken where level is, that turns into one solid line,
/// with a tick, once the horizon is within half a degree. Hidden when the iPhone points up or
/// down (shooting a table top or the sky), where a horizon means nothing.
///
/// Gravity comes from the motion sensors, which measure relative to the phone's body. That is
/// not the display's frame on iPhone Duo: the inner display faces the other way from the outer
/// one and its UI can be in any orientation. So the display mapping comes from the camera's
/// rotation coordinator, which already knows the display the viewfinder is on:
/// - `captureAngle` (quantised to 90°, relative to gravity) plus the sensors' fine residual gives
///   the exact angle that would make the camera's image level;
/// - the difference from `previewAngle` (what the viewfinder applies on this display) is how far
///   the horizon is turned on screen.
struct LevelIndicator: View {
    let captureAngle: CGFloat
    let previewAngle: CGFloat
    /// The camera's static angle for a phone held upright, port down.
    let portraitAngle: CGFloat
    @State private var motion = LevelMotion()

    /// The horizon's angle on screen, degrees clockwise; nil when pointing up or down.
    private var horizon: Double? {
        guard let roll = motion.roll else { return nil }
        let capture = Double(captureAngle)
        // AVFoundation's angles: 90° upright, 0° with the top to the left, 180° to the right, so
        // the angle that levels the image grows with a clockwise roll.
        let exact = capture + Self.wrap(Double(portraitAngle) + roll - capture, 90)
        // The viewfinder applies `previewAngle`; the world sits turned by the difference.
        return Self.wrap(Double(previewAngle) - exact, 360)
    }

    var body: some View {
        GeometryReader { geo in
            let w = min(geo.size.width, geo.size.height) * 0.6
            if let horizon {
                let tilt = Self.wrap(horizon, 90)          // from the nearest square-on orientation
                let base = horizon - tilt
                if abs(tilt) < 10 {
                    let level = abs(tilt) < 0.5
                    ZStack {
                        // Fixed outer stubs: where level is.
                        HStack {
                            Capsule().frame(width: w * 0.1, height: 1)
                            Spacer()
                            Capsule().frame(width: w * 0.1, height: 1)
                        }
                        .frame(width: w * 1.3)
                        .opacity(level ? 0 : 1)
                        // The horizon, turned with the real one.
                        Capsule().frame(width: w, height: level ? 1.5 : 1)
                            .rotationEffect(.degrees(level ? 0 : tilt))
                    }
                    .rotationEffect(.degrees(base))
                    .foregroundStyle(Em.level.opacity(level ? 1 : 0.75))
                    .shadow(color: .black.opacity(0.4), radius: 1)
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                    .animation(.easeOut(duration: 0.1), value: tilt)
                    .sensoryFeedback(.selection, trigger: level) { _, now in now }
                    .accessibilityElement()
                    .accessibilityLabel(level ? "Level" : String(format: "Tilted %.0f degrees", abs(tilt)))
                }
            }
        }
        .allowsHitTesting(false)
        .onAppear { motion.start() }
        .onDisappear { motion.stop() }
    }

    /// `x` wrapped into (−period/2, period/2].
    static func wrap(_ x: Double, _ period: Double) -> Double {
        let r = x - (x / period).rounded() * period
        return r <= -period / 2 ? r + period : r
    }
}

@MainActor @Observable
private final class LevelMotion {
    /// The phone body's roll from upright (port down), degrees clockwise; nil when pointing up or down.
    private(set) var roll: Double?
    private let manager = CMMotionManager()

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 30
        manager.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let g = data?.gravity else { return }
            MainActor.assumeIsolated { self?.update(g) }
        }
    }

    func stop() { manager.stopDeviceMotionUpdates() }

    private func update(_ g: CMAcceleration) {
        guard abs(g.z) < 0.8 else { roll = nil; return }   // facing the floor or the sky
        roll = atan2(g.x, -g.y) * 180 / .pi
    }
}
