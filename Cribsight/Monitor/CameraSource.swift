import Foundation
import Combine

/// One physical camera: a single WebRTC connection feeding a shared `FrameSink`,
/// plus its audio, cry detection, stats and reconnection. Several `PaneViewModel`s
/// (layout slots) can share one source, so a fisheye stream is decoded once and
/// rendered into many independently-aimed panes.
final class CameraSource: ObservableObject, Identifiable {
    let id: UUID

    @Published private(set) var camera: CameraSettings
    @Published private(set) var connectionState: PaneConnectionState = .idle
    @Published private(set) var stats = PaneStats()
    @Published private(set) var isMuted: Bool
    @Published private(set) var cryActive = false

    /// Shared decoded-frame source. Renderers read `latest` from here.
    let sink = FrameSink()

    /// What's wrong with this camera right now (nil = picture and sound are both arriving). This,
    /// not the connection state, is what the screen and the alarm go by: a connection can be up
    /// with a frozen picture or no sound.
    enum Trouble: Equatable {
        case connection, picture, sound, soundPaused

        var hidesPicture: Bool { self == .connection || self == .picture }

        var text: String {
            switch self {
            case .connection: return "Lost connection"
            case .picture: return "No picture"
            case .sound: return "No sound"
            case .soundPaused: return "Sound paused by a call or alarm"
            }
        }
    }
    @Published private(set) var trouble: Trouble? = .connection
    private(set) var troubleSince: Date?
    /// It has worked since the app opened, so losing it now is news.
    private(set) var hasWorked = false
    /// The app is in the background, listening only.
    var soundOnly = false {
        didSet { reconnect?.watchesPicture = !soundOnly }
    }
    /// Sound arrives but iOS isn't playing any, and waking the audio session didn't help.
    var onSpeakerStuck: (() -> Void)?

    private var healthTimer: Timer?
    private var liveSince = Date()
    private var packets = Progress(), samples = Progress()
    private var soundBroken = false
    private var nextSoundRepair = Date.distantPast
    /// Around a mute the level and the volume it's scaled by don't match for a moment.
    private var detectAfter = Date.distantPast
    private var soundRepairGap: TimeInterval = 30

    private struct Progress {
        var value = 0.0
        var movedAt = Date()
        mutating func update(_ new: Double) {
            if new > value { movedAt = Date() }
            value = new
        }
    }

    /// Called (with the camera display name) when a cry/sound alert fires.
    var onCry: ((String) -> Void)?

    private var connection: ConnectionSettings
    private var cryAlertsEnabled: Bool
    private var cryChimeEnabled: Bool

    /// The user muted or unmuted this camera (remembered for next time).
    var onMuteChanged: ((UUID, Bool) -> Void)?

    private var client: WebRTCClient?
    private var reconnect: ReconnectController?
    private var statsMonitor: StatsMonitor?
    private let cryDetector = CryDetector()
    private(set) var isRunning = false

    init(camera: CameraSettings,
         connection: ConnectionSettings,
         cryAlertsEnabled: Bool,
         cryChimeEnabled: Bool) {
        self.id = camera.id
        self.camera = camera
        self.isMuted = camera.startMuted
        self.connection = connection
        self.cryAlertsEnabled = cryAlertsEnabled
        self.cryChimeEnabled = cryChimeEnabled
        self.cryDetector.sensitivity = camera.crySensitivity

        cryDetector.onActiveChanged = { [weak self] active in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.cryActive = active
                if active { self.alertSound() }
            }
        }
        cryDetector.onStillActive = { [weak self] in
            DispatchQueue.main.async { self?.alertSound() }
        }
    }

    private func alertSound() {
        Haptics.alert()
        // Muted, the crying itself can't be heard, so the chime always plays.
        if cryChimeEnabled || isMuted { AudioController.shared.playChime() }
        onCry?(camera.displayName)
    }

    // MARK: Lifecycle

    func start() {
        guard !isRunning else { return }
        isRunning = true

        let signaling = SignalingProvider(connection: connection).make()
        let client = WebRTCClient(streamName: camera.streamName,
                                  startMuted: isMuted,
                                  signaling: signaling)
        client.add(renderer: sink)
        client.onStateChange = { [weak self] state in
            guard let self = self else { return }
            if state.isLive && !self.connectionState.isLive { self.liveSince = Date() }
            self.connectionState = state
            if !state.isLive {
                self.stats.audioLevel = 0
                self.cryDetector.reset()
            }
            self.reconnect?.noteState(state)
            self.checkHealth()
        }

        let reconnect = ReconnectController(client: client)
        reconnect.lastFrameAge = { [weak self] in self?.sink.ageSeconds ?? .infinity }
        reconnect.watchesPicture = !soundOnly

        let stats = StatsMonitor(client: client)
        stats.onUpdate = { [weak self] snapshot in
            guard let self = self, self.connectionState.isLive else { return }
            self.stats = snapshot
            self.packets.update(snapshot.audioPackets)
            self.samples.update(snapshot.audioSamples)
            if self.cryAlertsEnabled, Date() >= self.detectAfter { self.cryDetector.ingest(level: snapshot.audioLevel) }
        }

        self.client = client
        self.reconnect = reconnect
        self.statsMonitor = stats

        reconnect.start()
        stats.start()
        client.setMuted(isMuted)

        troubleSince = Date()
        soundBroken = false
        soundRepairGap = 30
        healthTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.checkHealth() }
        RunLoop.main.add(timer, forMode: .common)
        healthTimer = timer
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        healthTimer?.invalidate(); healthTimer = nil
        troubleSince = nil
        trouble = .connection
        sink.clear()
        statsMonitor?.stop()
        reconnect?.stop()
        cryDetector.reset()
        client = nil
        reconnect = nil
        statsMonitor = nil
        connectionState = .idle
    }

    // MARK: Health

    private func checkHealth() {
        guard isRunning else { return }
        let now = Date()
        var found: Trouble?
        if !connectionState.isLive {
            found = .connection
        } else {
            var pictureAge = sink.ageSeconds
            #if DEBUG
            if let drop = HouseSetup.testDrop, camera.showsSock, now.timeIntervalSince(liveSince) > drop { pictureAge = .infinity }
            #endif
            let arriving = now.timeIntervalSince(max(packets.movedAt, liveSince)) < 6
            let playing = now.timeIntervalSince(max(samples.movedAt, liveSince)) < 6
            if !arriving || !playing {
                soundBroken = true
                repairSound(arriving: arriving, now: now)
            } else if packets.movedAt > liveSince, samples.movedAt > liveSince {
                if soundBroken { soundBroken = false }
                if now.timeIntervalSince(liveSince) > 60 { soundRepairGap = 30 }
            }
            if !soundOnly, pictureAge > 3 {
                found = .picture
            } else if AudioController.shared.isInterrupted {
                found = .soundPaused
            } else if soundBroken {
                found = .sound
            }
        }
        if found == nil {
            hasWorked = true
            troubleSince = nil
        } else if troubleSince == nil {
            troubleSince = now
        }
        if found != trouble { trouble = found }
    }

    /// No sound arriving: connect this camera again. Arriving but not played: wake the audio
    /// session, then ask for everything to be restarted. Less and less often, so a camera that
    /// simply has no sound keeps its picture.
    private func repairSound(arriving: Bool, now: Date) {
        guard now >= nextSoundRepair, !AudioController.shared.isInterrupted else { return }
        nextSoundRepair = now.addingTimeInterval(soundRepairGap)
        soundRepairGap = min(soundRepairGap * 2, 600)
        if !arriving {
            reconnect?.reconnectNow()
        } else {
            AudioController.shared.activate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                guard let self, self.isRunning, self.soundBroken,
                      Date().timeIntervalSince(self.samples.movedAt) > 6 else { return }
                self.onSpeakerStuck?()
            }
        }
    }

    // MARK: Audio

    func toggleMute() {
        setMuted(!isMuted)
        onMuteChanged?(id, isMuted)
        Haptics.tap()
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        client?.setMuted(muted)
        cryDetector.reset()
        detectAfter = Date().addingTimeInterval(2)
    }

    // MARK: Config

    func updateConfig(camera: CameraSettings, connection: ConnectionSettings,
                      cryAlertsEnabled: Bool, cryChimeEnabled: Bool) {
        let needsReconnect = camera.streamName != self.camera.streamName || connection != self.connection
        self.camera = camera
        self.connection = connection
        self.cryAlertsEnabled = cryAlertsEnabled
        self.cryChimeEnabled = cryChimeEnabled
        self.cryDetector.sensitivity = camera.crySensitivity
        if !cryAlertsEnabled { cryDetector.reset() }
        if needsReconnect && isRunning {
            stop()
            start()
        }
    }
}
