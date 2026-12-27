import Foundation
import QuartzCore

/// Detects sustained loud audio (a crying baby / room noise) from the WebRTC
/// audio level, with smoothing + hysteresis so brief blips don't trigger it and
/// it doesn't flicker on the boundary.
///
/// `audioLevel` from WebRTC inbound-rtp is roughly 0…1 but usually small; the
/// trigger threshold is derived from the user's per-camera sensitivity and can
/// be tuned in Settings. It is measured above the room's steady background, so
/// white noise can't hold an alert on and hide the crying that comes later.
final class CryDetector {
    /// 0 = least sensitive (only very loud), 1 = most sensitive.
    var sensitivity: Double = 0.6
    var onActiveChanged: ((Bool) -> Void)?
    /// The sound is still going on, every `repeatEvery` seconds after the first alert.
    var onStillActive: (() -> Void)?

    private(set) var isActive = false
    private var smoothed: Double = 0
    private var background: Double = 0
    private var lastSample: CFTimeInterval?
    private var aboveSince: CFTimeInterval?
    private var belowSince: CFTimeInterval?
    private var lastAlert: CFTimeInterval = 0

    private let attack: CFTimeInterval = 0.5   // sustained-loud time before triggering
    private let release: CFTimeInterval = 2.5  // sustained-quiet time before clearing
    private let repeatEvery: CFTimeInterval = 30
    private let backgroundRise: CFTimeInterval = 120   // learns a new steady noise in minutes…
    private let backgroundFall: CFTimeInterval = 3     // …and drops back in the first pause

    func reset() {
        smoothed = 0
        background = 0
        lastSample = nil
        aboveSince = nil
        belowSince = nil
        if isActive {
            isActive = false
            onActiveChanged?(false)
        }
    }

    func ingest(level: Double, now: CFTimeInterval = CACurrentMediaTime()) {
        smoothed = smoothed * 0.82 + max(0, level) * 0.18
        let elapsed = min(max(now - (lastSample ?? now), 0), 1)
        lastSample = now
        let pace = smoothed > background ? backgroundRise : backgroundFall
        background += (smoothed - background) * min(elapsed / pace, 1)
        let loudness = smoothed - background

        // More sensitive → lower trigger threshold.
        let high = lerp(0.22, 0.03, sensitivity)
        let low = high * 0.55

        if loudness >= high {
            belowSince = nil
            if aboveSince == nil { aboveSince = now }
            if !isActive, let since = aboveSince, now - since >= attack {
                isActive = true
                lastAlert = now
                onActiveChanged?(true)
            } else if isActive, now - lastAlert >= repeatEvery {
                lastAlert = now
                onStillActive?()
            }
        } else if loudness <= low {
            aboveSince = nil
            if isActive {
                if belowSince == nil { belowSince = now }
                if let since = belowSince, now - since >= release {
                    isActive = false
                    onActiveChanged?(false)
                }
            }
        } else {
            aboveSince = nil
            belowSince = nil
        }
    }

    private func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double {
        a + (b - a) * min(max(t, 0), 1)
    }
}
