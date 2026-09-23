import Foundation
import AVFoundation
import AudioToolbox
import WebRTC

/// App-wide audio session for listen-in, and recovery after interruptions
/// (a phone call) and route changes (headphones unplugged).
///
/// Why this goes through `RTCAudioSession` and not `AVAudioSession` directly:
/// libwebrtc's iOS audio device module owns the session while a peer connection
/// is playing. When playout starts it applies *its own* configuration
/// (`RTCAudioSessionConfiguration.webRTC()`), which is `playAndRecord` +
/// `voiceChat` -- and on an iPhone that routes to the **earpiece**, not the
/// speaker. Build 3 then set `.playback` on the plain AVAudioSession from a
/// route-change handler, so the two fought: the audio unit had been created
/// under one category and the app swapped it underneath. Net result was a
/// monitor that showed video and played nothing you could hear (2026-09-23).
///
/// The fix is a single configuration that both sides use. `RTCFactory` hands it
/// to libwebrtc before the first peer connection exists, and this class applies
/// the very same object through `RTCAudioSession` (which wraps AVAudioSession
/// and keeps libwebrtc's bookkeeping consistent).
final class AudioController {
    static let shared = AudioController()

    /// The one listen-in configuration.
    ///  * `playAndRecord` -- what libwebrtc's VoiceProcessingIO unit needs; also
    ///    not silenced by the ringer switch.
    ///  * `.defaultToSpeaker` -- loudspeaker, never the earpiece.
    ///  * `.allowBluetoothHFP` -- AirPods / car.
    ///  * `.mixWithOthers` -- a white-noise app keeps playing while you listen.
    ///  * mode `.default` -- no FaceTime-style ducking of that other audio.
    static let listenConfiguration: RTCAudioSessionConfiguration = {
        let cfg = RTCAudioSessionConfiguration.webRTC()
        cfg.category = AVAudioSession.Category.playAndRecord.rawValue
        cfg.categoryOptions = [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]
        cfg.mode = AVAudioSession.Mode.default.rawValue
        return cfg
    }()

    private var observersInstalled = false

    private init() {}

    func activate() {
        reactivate(attempt: 0)
        installObservers()
    }

    /// (Re)assert the listen-in session. Retries with backoff because the previous
    /// audio owner (a phone call, Siri, an alarm, another app) may not have fully
    /// released the session yet — without this, an overnight interruption could
    /// leave the monitor silent until someone touches the phone.
    private func reactivate(attempt: Int) {
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        do {
            try session.setConfiguration(Self.listenConfiguration, active: true)
        } catch {
            guard attempt < 4 else { return }
            let delay = 0.25 * pow(2.0, Double(attempt))   // 0.25, 0.5, 1, 2s
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.reactivate(attempt: attempt + 1)
            }
        }
    }

    func deactivate() {
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        try? session.setActive(false)
    }

    /// A short alert tone played when a cry/sound alert fires (if enabled).
    func playChime() {
        AudioServicesPlaySystemSound(1013)
    }

    private func installObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(handleInterruption(_:)),
                           name: AVAudioSession.interruptionNotification, object: nil)
        center.addObserver(self, selector: #selector(handleRouteChange(_:)),
                           name: AVAudioSession.routeChangeNotification, object: nil)
    }

    @objc private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        // On .ended iOS may hint .shouldResume, but for a baby monitor we always
        // try to bring listen-in back (with retries) regardless of the hint.
        if type == .ended {
            reactivate(attempt: 0)
        }
    }

    @objc private func handleRouteChange(_ note: Notification) {
        // Re-assert the session after the route changes (headphones unplugged,
        // Bluetooth dropped, etc.), retrying if the new route isn't ready yet.
        reactivate(attempt: 0)
    }
}
