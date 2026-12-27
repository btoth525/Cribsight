import Foundation
import SwiftUI
import UIKit
import Combine

/// Top-level monitor state: per-camera sources, per-slot panes for the active
/// layout, Frigate login, fullscreen, kiosk lock, control auto-hide, night mode
/// and toasts.
final class MonitorViewModel: ObservableObject {
    @Published private(set) var panes: [PaneViewModel] = []
    @Published private(set) var activeLayout: PaneLayout
    @Published var fullscreenPaneID: UUID? {
        didSet { widget.fullscreen = fullscreenPaneID != nil }
    }
    @Published var controlsVisible = true
    @Published var locked = false
    @Published var nightActive = false
    @Published var editingLayout = false
    @Published var toast: String?
    /// Recent cry/sound alerts (newest first), so a parent can check what
    /// happened overnight. Session-scoped, capped.
    @Published private(set) var soundEvents: [SoundEvent] = []

    struct SoundEvent: Identifiable, Equatable {
        let id = UUID()
        let date: Date
        let cameraName: String
        var what = "Sound detected"
    }

    /// A camera that was working and has been gone for a while: shown, and heard, until it's back.
    struct LostCamera: Identifiable, Equatable {
        let id: UUID
        let name: String
        let problem: String
        let since: Date
    }
    @Published private(set) var lost: [LostCamera] = []
    @Published private(set) var alarmSilenced = false
    /// Battery percentage while an iPad runs without its charger.
    @Published private(set) var onBattery: Int?

    private var watchTimer: Timer?
    private let lostAfter: TimeInterval = 45
    private var nextAlarm = Date.distantPast
    private var alarmsPlayed = 0
    private var listeningInBackground = false
    private var nextFullRestart = Date.distantPast
    private var fullRestartGap: TimeInterval = 60
    /// The moon button, until the schedule next changes.
    private var nightOverride: Bool?
    private var scheduledNight: Bool?

    let config: AppConfig

    /// One source per distinct camera used by the active layout.
    private var sources: [UUID: CameraSource] = [:]

    /// Live Owlet sock + room vitals from the bridge (Baby Mode). The HUD overlay
    /// observes this directly, so polling refreshes only the pill — it does NOT
    /// re-render the video panes.
    let vitals = VitalsService()

    /// Where the vitals card is and how big. Views observe it directly, like `vitals`.
    let widget: VitalsWidgetModel

    /// The dark bedside screen. It gives way to the cameras for a while when a room gets loud.
    @Published private(set) var nightstand = false
    @Published private(set) var nightstandAwake = false
    private var awakeUntil = Date.distantPast
    var nightstandShown: Bool { nightstand && !nightstandAwake }

    /// The camera the vitals belong to.
    var babyCamera: CameraSettings? {
        panes.first { $0.camera.babyMode }?.camera ?? config.cameras.first { $0.babyMode }
    }

    /// One pane per camera.
    var rooms: [PaneViewModel] {
        var seen = Set<UUID>()
        return panes.filter { seen.insert($0.source.id).inserted }
    }

    private var nightTimer: Timer?
    #if DEBUG
    private var testTimer: Timer?
    private let openedAt = ProcessInfo.processInfo.systemUptime
    #endif
    private var controlsHideWork: DispatchWorkItem?
    private var toastWork: DispatchWorkItem?

    // Charger guard for a wall-mounted / always-on monitor.
    private var batteryObservers: [NSObjectProtocol] = []
    private var lastBatteryState: UIDevice.BatteryState = .unknown
    private var lowBatteryWarnedAt: Int = 100   // lowest % already warned about

    init(config: AppConfig) {
        self.config = config
        self.activeLayout = config.activeLayout
        self.widget = VitalsWidgetModel(stacked: config.settings.vitalsWidget,
                                        fullscreen: config.settings.vitalsWidgetFullscreen) {
            config.settings.vitalsWidget = $0
            config.settings.vitalsWidgetFullscreen = $1
        }
        Haptics.isEnabled = config.settings.hapticsEnabled
        rebuildPanes()
        evaluateNightMode()
        AudioController.shared.onMediaReset = { [weak self] in self?.restartSources() }
    }

    /// Talk + lullaby actions against the Owlet bridge (nil if the bridge isn't set up).
    var owletControl: OwletControl? { OwletControl(settings: config.settings.owlet) }

    func pane(forSlot slotID: UUID) -> PaneViewModel? {
        panes.first { $0.id == slotID }
    }

    var fisheyePanes: [PaneViewModel] { panes.filter { $0.camera.isFisheye } }

    // MARK: Lifecycle

    func start() {
        AudioController.shared.activate()
        UIApplication.shared.isIdleTimerDisabled = config.settings.keepAwake
        startSources()
        vitals.update(settings: config.settings.owlet)
        startNightTimer()
        evaluateNightMode()
        scheduleControlsHide()
        startBatteryMonitoring()
        startWatch()
    }

    func stop() {
        sources.values.forEach { $0.stop() }
        vitals.stop(clear: true)
        nightTimer?.invalidate(); nightTimer = nil
        stopWatch()
        UIApplication.shared.isIdleTimerDisabled = false
        AudioController.shared.deactivate()
    }

    func pauseForBackground() {
        vitals.stop(clear: true)
        nightTimer?.invalidate(); nightTimer = nil
        // Locked, or another app in front: keep listening. iOS keeps the app running for as long
        // as it's playing sound; pictures stop.
        if config.settings.listenInBackground, sources.values.contains(where: { $0.isRunning && !$0.isMuted }) {
            listeningInBackground = true
            sources.values.forEach { $0.soundOnly = true }
            return
        }
        sources.values.forEach { $0.stop() }
        stopWatch()
        // Symmetric with resume: don't leak the keep-awake or audio session.
        UIApplication.shared.isIdleTimerDisabled = false
        AudioController.shared.deactivate()
    }

    func resumeFromForeground() {
        guard config.settings.hasCompletedOnboarding, config.isConfigured else { return }
        AudioController.shared.activate()
        UIApplication.shared.isIdleTimerDisabled = config.settings.keepAwake
        if listeningInBackground {
            // Pictures can't be trusted to pick up where they stopped: connect again.
            listeningInBackground = false
            sources.values.forEach { $0.stop(); $0.soundOnly = false }
        }
        startSources()
        vitals.update(settings: config.settings.owlet)
        startNightTimer()
        evaluateNightMode()
        startWatch()
    }

    private func restartSources() {
        for source in sources.values where source.isRunning { source.stop(); source.start() }
    }

    // MARK: Lost cameras

    private func startWatch() {
        watchTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.watch() }
        RunLoop.main.add(timer, forMode: .common)
        watchTimer = timer
    }

    private func stopWatch() {
        watchTimer?.invalidate(); watchTimer = nil
        if !lost.isEmpty { lost = [] }
        alarmSilenced = false
        alarmsPlayed = 0
    }

    // MARK: Nightstand

    func setNightstand(_ on: Bool) {
        withAnimation(.easeInOut(duration: 0.5)) {
            nightstand = on
            nightstandAwake = false
            if on { fullscreenPaneID = nil; controlsVisible = false }
        }
        if on { controlsHideWork?.cancel() } else { revealControls() }
        Haptics.tap()
    }

    /// A loud room brings its camera up, full screen, until it has been quiet for a while.
    private func watchNightstand(_ now: Date) {
        guard nightstand else { return }
        var loud = rooms.filter(\.cryActive)
        #if DEBUG
        if let at = HouseSetup.testLoud, (at..<(at + 5)).contains(ProcessInfo.processInfo.systemUptime - openedAt) {
            loud = rooms.filter(\.camera.babyMode)
        }
        #endif
        if !loud.isEmpty {
            awakeUntil = now.addingTimeInterval(45)
            let show = loud.count == 1 ? loud[0].id : nil
            if !nightstandAwake || (show == nil && fullscreenPaneID != nil) {
                withAnimation(.easeInOut(duration: 0.4)) { nightstandAwake = true; fullscreenPaneID = show }
            }
        } else if nightstandAwake, now >= awakeUntil {
            withAnimation(.easeInOut(duration: 1)) {
                nightstandAwake = false
                fullscreenPaneID = nil
                controlsVisible = false
            }
        }
    }

    private func watch() {
        let now = Date()
        watchNightstand(now)
        let gone: [LostCamera] = sources.values.compactMap { source in
            // A muted camera's sound isn't being listened to, so its loss isn't worth waking anyone.
            guard source.hasWorked, let trouble = source.trouble, let since = source.troubleSince,
                  now.timeIntervalSince(since) >= lostAfter,
                  !(source.isMuted && !trouble.hidesPicture) else { return nil }
            return LostCamera(id: source.id, name: source.camera.displayName, problem: trouble.text, since: since)
        }.sorted { $0.name < $1.name }

        let before = Set(lost.map(\.id)), after = Set(gone.map(\.id))
        if gone != lost { withAnimation { lost = gone } }
        for camera in gone where !before.contains(camera.id) {
            log(SoundEvent(date: camera.since, cameraName: camera.name, what: camera.problem))
            alarmSilenced = false
            alarmsPlayed = 0
            nextAlarm = now
        }
        if gone.isEmpty {
            if !before.isEmpty {
                showToast("Back to normal")
                alarmSilenced = false
                alarmsPlayed = 0
            }
            return
        }
        if before.isSubset(of: after) == false { alarmsPlayed = 0 }
        guard config.settings.lostAlarmEnabled, !alarmSilenced, alarmsPlayed < 10, now >= nextAlarm else { return }
        AudioController.shared.playAlarm()
        Haptics.alert()
        alarmsPlayed += 1
        nextAlarm = now.addingTimeInterval(30)
    }

    func silenceAlarm() {
        alarmSilenced = true
        Haptics.tap()
    }

    /// Every camera connects on its own and keeps retrying; signing in to Frigate happens inside
    /// the connection (`BridgeGate`), so one failed login can't leave a camera dark all night.
    private func startSources() {
        for source in sources.values where !source.isRunning { source.start() }
    }

    // MARK: Sources & panes

    /// Create/refresh/remove `CameraSource`s so exactly the cameras used by the
    /// active layout have a live connection.
    private func ensureSources() {
        let neededIDs = Set(config.activeLayout.slots.map { $0.cameraID })   // saved by `rebuildPanes`

        for (id, source) in sources where !neededIDs.contains(id) {
            source.stop()
            sources[id] = nil
        }
        for id in neededIDs {
            guard let cam = config.camera(for: id) else { continue }
            // Each camera streams from its own connection: Frigate or the Owlet bridge.
            let conn = config.connection(for: cam)
            if let existing = sources[id] {
                existing.updateConfig(camera: cam, connection: conn,
                                      cryAlertsEnabled: config.settings.cryAlertsEnabled,
                                      cryChimeEnabled: config.settings.cryChimeEnabled)
            } else {
                let source = CameraSource(camera: cam, connection: conn,
                                          cryAlertsEnabled: config.settings.cryAlertsEnabled,
                                          cryChimeEnabled: config.settings.cryChimeEnabled)
                source.onCry = { [weak self] name in
                    self?.recordSoundEvent(camera: name)
                    self?.showToast("Sound detected · \(name)")
                }
                source.onSpeakerStuck = { [weak self] in
                    guard let self, Date() >= self.nextFullRestart else { return }
                    self.nextFullRestart = Date().addingTimeInterval(self.fullRestartGap)
                    self.fullRestartGap = min(self.fullRestartGap * 2, 900)
                    self.restartSources()
                }
                source.onMuteChanged = { [weak self] id, muted in
                    guard let self,
                          let i = self.config.settings.cameras.firstIndex(where: { $0.id == id }) else { return }
                    self.config.settings.cameras[i].startMuted = muted
                }
                sources[id] = source
            }
        }
    }

    /// Rebuild the per-slot panes to match the active layout, reusing sources and
    /// (when the slot set is unchanged) the existing panes.
    func rebuildPanes() {
        // With no saved view this is a freshly made grid, with new ids each time it's asked for:
        // save it, or the panes below never match the ones on screen.
        let layout = config.activeLayout
        if !config.settings.layouts.contains(layout) { config.saveLayout(layout) }
        ensureSources()
        let existing = Dictionary(panes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        panes = layout.slots.compactMap { slot in
            guard let source = sources[slot.cameraID] else { return nil }
            // Reuse the pane for this slot if its camera is unchanged, so the
            // Metal view and current aim survive add/remove of other panes.
            // Refresh its uniforms so edited settings (fisheye calibration,
            // flips) take effect immediately, not on the next gesture.
            if let pane = existing[slot.id], pane.source.id == slot.cameraID {
                pane.refreshCameraParams()
                return pane
            }
            let pane = PaneViewModel(slotID: slot.id, source: source, initialView: slot.view)
            pane.onAimChanged = { [weak self] sid, view in
                self?.persistSlotAim(slotID: sid, view: view)
            }
            return pane
        }
        activeLayout = layout
        if let id = fullscreenPaneID, !panes.contains(where: { $0.id == id }) { fullscreenPaneID = nil }
    }

    /// Apply edited settings coming back from the Settings sheet.
    func applySettingsChange() {
        Haptics.isEnabled = config.settings.hapticsEnabled
        rebuildPanes()
        startSources()
        vitals.update(settings: config.settings.owlet)
        UIApplication.shared.isIdleTimerDisabled = config.settings.keepAwake
        evaluateNightMode()
        scheduleControlsHide()
    }

    // MARK: Layout editing

    func setEditingLayout(_ editing: Bool) {
        withAnimation(.easeInOut(duration: 0.25)) { editingLayout = editing }
        if editing {
            fullscreenPaneID = nil
            controlsVisible = true
            controlsHideWork?.cancel()
        } else {
            scheduleControlsHide()
        }
        Haptics.tap()
    }

    /// Persist a layout edited in the canvas (drag/resize/add/remove) and rebuild
    /// panes if its slot set changed.
    func commitLayout(_ layout: PaneLayout) {
        config.saveLayout(layout)
        rebuildPanes()
        startSources()
    }

    func selectLayout(_ id: UUID) {
        config.selectLayout(id)
        rebuildPanes()
        startSources()
        Haptics.selection()
    }

    /// Save a slot's fisheye framing without rebuilding panes.
    private func persistSlotAim(slotID: UUID, view: SlotView) {
        var layout = config.activeLayout
        guard let i = layout.slots.firstIndex(where: { $0.id == slotID }) else { return }
        layout.slots[i].view = view
        config.saveLayout(layout)
        activeLayout = config.activeLayout
    }

    // MARK: Controls

    func toggleFullscreen(_ id: UUID) {
        guard !editingLayout else { return }
        if nightstandAwake { nightstand = false; nightstandAwake = false }   // taken over by hand
        withAnimation(.spring(response: 0.4, dampingFraction: 0.82)) {
            fullscreenPaneID = (fullscreenPaneID == id) ? nil : id
        }
        if controlsVisible { scheduleControlsHide() }
        Haptics.tap()
    }

    func revealControls() {
        withAnimation(.easeOut(duration: 0.25)) { controlsVisible = true }
        scheduleControlsHide()
    }

    func toggleControls() {
        if editingLayout { return }
        if nightstandAwake { awakeUntil = max(awakeUntil, Date().addingTimeInterval(45)) }   // still looking
        // When locked, a tap just briefly re-shows the "Locked" hint, then it fades.
        if locked { revealControls(); return }
        if controlsVisible {
            withAnimation(.easeIn(duration: 0.25)) { controlsVisible = false }
            controlsHideWork?.cancel()
        } else {
            revealControls()
        }
    }

    func scheduleControlsHide() {
        guard !editingLayout else { return }
        controlsHideWork?.cancel()
        // VoiceOver has no way to tap an empty spot to bring them back.
        guard !UIAccessibility.isVoiceOverRunning else { return }
        // User-tunable in Settings (Fast/Normal/Slow); 0 = keep controls up.
        let seconds = config.settings.controlsHideSeconds
        guard seconds > 0 else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.editingLayout else { return }
            withAnimation(.easeIn(duration: 0.4)) { self.controlsVisible = false }
        }
        controlsHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func setLocked(_ locked: Bool) {
        self.locked = locked
        if locked { editingLayout = false }
        // Show the hint/controls briefly, then they fade for a clean full-bleed view.
        withAnimation(.easeInOut(duration: 0.3)) { controlsVisible = true }
        scheduleControlsHide()
        Haptics.rigid()
    }

    // MARK: Night mode

    private func startNightTimer() {
        #if DEBUG
        startTestReport()
        #endif
        nightTimer?.invalidate()
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            self?.evaluateNightMode()
        }
        RunLoop.main.add(timer, forMode: .common)
        nightTimer = timer
    }

    func evaluateNightMode() {
        let hour = Calendar.current.component(.hour, from: Date())
        let scheduled = config.settings.nightMode.isActive(hour: hour)
        if scheduled != scheduledNight {
            scheduledNight = scheduled
            nightOverride = nil
        }
        let active = nightOverride ?? scheduled
        if active != nightActive {
            withAnimation { nightActive = active }
        }
    }

    func toggleNight() {
        nightOverride = !nightActive
        evaluateNightMode()
        Haptics.tap()
    }

    var nightDim: Double { min(config.settings.nightMode.dim, 0.7) }
    var nightWarmth: Double { config.settings.nightMode.warmth }

    // MARK: Sound events

    private func recordSoundEvent(camera: String) {
        log(SoundEvent(date: Date(), cameraName: camera))
    }

    private func log(_ event: SoundEvent) {
        soundEvents.insert(event, at: 0)
        if soundEvents.count > 200 { soundEvents.removeLast(soundEvents.count - 200) }
    }

    func clearSoundEvents() {
        soundEvents = []
        Haptics.tap()
    }

    // MARK: Battery / charger guard

    /// An always-on nursery monitor dying quietly on battery is the worst failure
    /// mode, so surface charger disconnects and low battery as toasts + haptics.
    private func startBatteryMonitoring() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        lastBatteryState = UIDevice.current.batteryState
        updateOnBattery()
        guard batteryObservers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [UIDevice.batteryStateDidChangeNotification,
                     UIDevice.batteryLevelDidChangeNotification] {
            batteryObservers.append(center.addObserver(forName: name, object: nil,
                                                       queue: .main) { [weak self] _ in
                self?.batteryChanged()
            })
        }
    }

    private func updateOnBattery() {
        let device = UIDevice.current
        let show = device.userInterfaceIdiom == .pad && device.batteryState == .unplugged && device.batteryLevel >= 0
            && config.settings.batteryAlertsEnabled
        let level = show ? Int((device.batteryLevel * 100).rounded()) : nil
        if level != onBattery { onBattery = level }
    }

    private func batteryChanged() {
        updateOnBattery()
        let device = UIDevice.current
        let state = device.batteryState
        // Track state transitions even while alerts are off, so re-enabling
        // doesn't fire a stale "charger disconnected".
        defer { lastBatteryState = state }
        guard config.settings.batteryAlertsEnabled else { return }
        guard device.batteryLevel >= 0 else { return }   // unknown (e.g. simulator)
        let level = Int((device.batteryLevel * 100).rounded())

        switch state {
        case .unplugged:
            // Only announce the unplug itself when we were previously on power —
            // a handheld phone that's simply not charging shouldn't nag on launch.
            if lastBatteryState == .charging || lastBatteryState == .full {
                showToast("Charger disconnected · running on battery")
                Haptics.alert()
                AudioController.shared.playChime()
            } else if level <= 10, lowBatteryWarnedAt > 10 {
                showToast("Battery low · \(level)% · plug in the charger")
                Haptics.alert()
                AudioController.shared.playChime()
                lowBatteryWarnedAt = 10
            } else if level <= 20, lowBatteryWarnedAt > 20 {
                showToast("Battery at \(level)% · plug in the charger")
                AudioController.shared.playChime()
                lowBatteryWarnedAt = 20
            }
        case .charging, .full:
            lowBatteryWarnedAt = 100
        default:
            break
        }
    }

    #if DEBUG
    /// One line per camera every 5 s, for test runs without a person watching.
    private func startTestReport() {
        guard HouseSetup.testHost != nil, testTimer == nil else { return }
        testTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            var line = "\(Int(Date().timeIntervalSince1970))"
            for source in self.sources.values.sorted(by: { $0.camera.displayName < $1.camera.displayName }) {
                line += " | \(source.camera.displayName) \(source.connectionState.label) \(Int(source.stats.fps))fps \(source.stats.resolutionText)"
                    + String(format: " frame %.2fs ago, held v%.0f/a%.0f ms, sound %.4f", source.sink.ageSeconds,
                              source.stats.videoDelayMs, source.stats.audioDelayMs, source.stats.audioLevel)
            }
            let v = self.config.cameras.first.flatMap { self.vitals.vitals(for: $0) }
            line += " | owlet room \(v?.roomTemp ?? -1) sock battery \(v?.battery ?? -1)\n"
            var request = URLRequest(url: URL(string: "http://\(HouseSetup.testHost ?? ""):8971/report")!)
            request.httpMethod = "POST"
            request.httpBody = Data(line.utf8)
            URLSession.shared.dataTask(with: request).resume()
        }
    }
    #endif

    // MARK: Toast

    func showToast(_ message: String) {
        toastWork?.cancel()
        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { toast = message }
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.4)) { self?.toast = nil }
        }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }
}
