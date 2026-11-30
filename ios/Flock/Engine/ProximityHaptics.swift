import UIKit

/// Taps that speed up and get stronger as you get closer, like a Geiger
/// counter. Silent beyond 100 m. Only works while the app is on screen.
final class ProximityHaptics {
    private let generator = UIImpactFeedbackGenerator(style: .rigid)
    private var timer: Timer?
    private var distance: Double?
    private var active = false

    func start() {
        guard !active else { return }
        active = true
        generator.prepare()
        tick()
    }

    func stop() {
        active = false
        timer?.invalidate()
        timer = nil
    }

    func update(distance: Double?) {
        self.distance = distance
    }

    private func tick() {
        guard active else { return }
        var next = 1.0
        if let d = distance, d <= 100 {
            let t = min(d, 60) / 60          // 0 = touching, 1 = 60 m or more
            generator.impactOccurred(intensity: CGFloat(1.0 - t * 0.7))
            next = 0.12 + t * 1.6            // ~8 taps/s close, one every ~1.7 s far
        }
        timer = Timer.scheduledTimer(withTimeInterval: next, repeats: false) { [weak self] _ in
            self?.tick()
        }
    }
}
