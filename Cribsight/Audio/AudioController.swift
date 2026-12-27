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
    /// This class holds one activation of the shared session (RTCAudioSession counts them, and only
    /// really deactivates on the last one).
    private var held = false
    private var wanted = false
    /// A call, Siri or an alarm has the speaker right now.
    private(set) var isInterrupted = false
    /// iOS restarted its audio system: every connection has to be made again to be heard.
    var onMediaReset: (() -> Void)?
    private var tone: AVAudioPlayer?

    private init() {}

    func activate() {
        wanted = true
        reactivate(attempt: 0)
        installObservers()
    }

    /// (Re)assert the listen-in session. Retries with backoff because the previous
    /// audio owner (a phone call, Siri, an alarm, another app) may not have fully
    /// released the session yet — without this, an overnight interruption could
    /// leave the monitor silent until someone touches the phone.
    private func reactivate(attempt: Int) {
        guard wanted else { return }
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        do {
            if held {
                try session.setConfiguration(Self.listenConfiguration)
            } else {
                try session.setConfiguration(Self.listenConfiguration, active: true)
                held = true
            }
            // RTCAudioSession skips this when it believes the session is still active, which can be
            // wrong after a call or a while in the background.
            try AVAudioSession.sharedInstance().setActive(true)
            // Otherwise iOS mutes alert sounds and vibration while the microphone unit is open.
            try? AVAudioSession.sharedInstance().setAllowHapticsAndSystemSoundsDuringRecording(true)
            isInterrupted = false
        } catch {
            guard attempt < 4 else { return }
            let delay = 0.25 * pow(2.0, Double(attempt))   // 0.25, 0.5, 1, 2s
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.reactivate(attempt: attempt + 1)
            }
        }
    }

    func deactivate() {
        wanted = false
        guard held else { return }
        held = false
        let session = RTCAudioSession.sharedInstance()
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        try? session.setActive(false)
    }

    /// Two soft notes, played like the cameras' own sound: from the speaker, silent switch or not.
    func playChime() { play(notes: [784, 1047], volume: 0.6) }

    /// Lost contact with a camera: three falling notes, clearly not the chime.
    func playAlarm() { play(notes: [988, 784, 622, 988, 784, 622], volume: 1) }

    private func play(notes: [Double], volume: Float) {
        guard let player = try? AVAudioPlayer(data: Self.wave(notes: notes)) else {
            AudioServicesPlaySystemSound(1013); return
        }
        player.volume = volume
        tone = player
        if !player.play() { AudioServicesPlaySystemSound(1013) }
    }

    /// A small 16-bit WAV, made here so there's no sound file to go missing.
    static func wave(notes: [Double]) -> Data {
        let rate = 22_050.0, length = 0.28
        var samples: [Int16] = []
        for note in notes {
            let count = Int(rate * length)
            for i in 0..<count {
                let t = Double(i) / rate
                let shape = min(t / 0.01, 1) * exp(-t * 7)
                samples.append(Int16(sin(2 * .pi * note * t) * shape * 26_000))
            }
        }
        var data = Data()
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        data.append(Data("RIFF".utf8)); add(36 + bytes); data.append(Data("WAVEfmt ".utf8))
        add(UInt32(16)); add(UInt16(1)); add(UInt16(1)); add(UInt32(rate)); add(UInt32(rate) * 2)
        add(UInt16(2)); add(UInt16(16)); data.append(Data("data".utf8)); add(bytes)
        samples.forEach { add($0) }
        return data
    }

    private func installObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(handleInterruption(_:)),
                           name: AVAudioSession.interruptionNotification, object: nil)
        center.addObserver(self, selector: #selector(handleRouteChange(_:)),
                           name: AVAudioSession.routeChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(handleMediaReset(_:)),
                           name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
    }

    @objc private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        // On .ended iOS may hint .shouldResume, but for a baby monitor we always
        // try to bring listen-in back (with retries) regardless of the hint.
        DispatchQueue.main.async {
            if type == .ended {
                self.reactivate(attempt: 0)
            } else {
                self.isInterrupted = true
            }
        }
    }

    @objc private func handleRouteChange(_ note: Notification) {
        // Re-assert the session after the route changes (headphones unplugged,
        // Bluetooth dropped, etc.), retrying if the new route isn't ready yet.
        DispatchQueue.main.async { self.reactivate(attempt: 0) }
    }

    @objc private func handleMediaReset(_ note: Notification) {
        DispatchQueue.main.async {
            self.held = false
            self.reactivate(attempt: 0)
            self.onMediaReset?()
        }
    }
}
