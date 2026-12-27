import SwiftUI
import UIKit

/// A heart that beats at the measured rate. Core Animation runs it, so it costs the app nothing
/// while it sits on screen all night.
struct BeatingHeart: UIViewRepresentable {
    /// Nil = no reading: it holds still.
    var bpm: Int?
    var color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView(image: UIImage(systemName: "heart.fill"))
        view.contentMode = .scaleAspectFit
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UIImageView, context: Context) {
        view.tintColor = UIColor(color)
        let rate = reduceMotion ? nil : bpm
        guard context.coordinator.rate != rate else { return }
        context.coordinator.rate = rate
        view.layer.removeAnimation(forKey: "beat")
        guard let rate, rate > 0 else { return }
        let beat = CAKeyframeAnimation(keyPath: "transform.scale")
        beat.values = [1, 1.24, 1.02, 1.12, 1, 1]
        beat.keyTimes = [0, 0.14, 0.3, 0.42, 0.6, 1]
        beat.duration = 60 / Double(rate)
        beat.repeatCount = .infinity
        beat.isRemovedOnCompletion = false      // still beating after the app comes back
        view.layer.add(beat, forKey: "beat")
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIImageView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 20, height: 20))
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var rate: Int? }
}
