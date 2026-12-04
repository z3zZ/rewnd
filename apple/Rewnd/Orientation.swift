import SwiftUI
#if os(iOS)
import CoreMotion
import UIKit
#endif

/// Which way up an iPhone is being held, as the angle its interface has to turn to stay upright:
/// 0 upright, 90 with the top of the phone pointing left, -90 pointing right, 180 upside down.
///
/// The iPhone interface is fixed to portrait and the record screen turns its own contents, the way
/// the Camera app does. Read from the accelerometer, so it also works with Portrait Orientation
/// Lock on. Always 0 on iPad (the system rotates the interface there) and on the Mac.
@MainActor
final class DeviceTilt: ObservableObject {
    @Published private(set) var angle: Double = 0

    #if os(iOS)
    private let motion = CMMotionManager()

    func start() {
        guard UIDevice.current.userInterfaceIdiom == .phone,
              motion.isAccelerometerAvailable, !motion.isAccelerometerActive else { return }
        motion.accelerometerUpdateInterval = 0.2
        motion.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
            guard let a = data?.acceleration else { return }
            MainActor.assumeIsolated { self?.update(x: a.x, y: a.y) }
        }
    }

    func stop() {
        motion.stopAccelerometerUpdates()
    }

    private func update(x: Double, y: Double) {
        // Lying flat, or half way between two sides: keep the last answer.
        let next: Double
        if abs(y) > 0.5, abs(y) > abs(x) + 0.25 {
            next = y < 0 ? 0 : 180
        } else if abs(x) > 0.5, abs(x) > abs(y) + 0.25 {
            next = x < 0 ? 90 : -90
        } else {
            return
        }
        if next != angle { angle = next }
    }
    #else
    func start() {}
    func stop() {}
    #endif
}

/// Lays its content out for a container turned by `angle` (a multiple of 90°) and turns it to match,
/// so a phone held on its side gets a real landscape layout inside a portrait interface.
struct Turned<Content: View>: View {
    let angle: Double
    @ViewBuilder var content: Content

    var body: some View {
        GeometryReader { geo in
            let sideways = abs(angle) == 90
            content
                .frame(width: sideways ? geo.size.height : geo.size.width,
                       height: sideways ? geo.size.width : geo.size.height)
                .rotationEffect(.degrees(angle))
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .animation(.easeInOut(duration: 0.25), value: angle)
    }
}
