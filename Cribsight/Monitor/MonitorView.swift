import SwiftUI

/// The main monitor screen: the active layout of camera panes positioned by
/// normalized frames, glass controls, preset picker, night mode, kiosk lock,
/// and toasts.
struct MonitorView: View {
    @ObservedObject var vm: MonitorViewModel
    @State private var showSettings = false
    @State private var showSaveView = false
    @State private var showSoundEvents = false
    @State private var newViewName = ""
    @State private var vitalsSheet: VitalsSheet?
    @State private var babySheet: BabySheet?

    private struct VitalsSheet: Identifiable {
        let id = UUID()
        let dsn: String
        let title: String
    }

    private struct BabySheet: Identifiable {
        let id = UUID()
        let camera: String
        let title: String
    }

    private func showVitals(_ camera: CameraSettings) {
        guard !vm.locked, !vm.editingLayout else { return }
        guard let dsn = vm.vitals.sock(for: camera)?.dsn else { return }
        vitalsSheet = VitalsSheet(dsn: dsn, title: camera.displayName)
    }

    private func showBabyControls(_ camera: CameraSettings) {
        guard let bridge = camera.bridgeName else { return }
        babySheet = BabySheet(camera: bridge, title: camera.displayName)
    }

    private var fisheyePane: PaneViewModel? {
        vm.panes.first(where: { $0.camera.isFisheye })
    }

    /// The fisheye whose framings sit above the control bar: the one in fullscreen, or one at the
    /// bottom of the screen. Any other shows them in its own pane.
    private var barFisheye: PaneViewModel? {
        if let id = vm.fullscreenPaneID { return fisheyePane?.id == id ? fisheyePane : nil }
        guard let pane = fisheyePane,
              vm.activeLayout.slots.first(where: { $0.id == pane.id })?.touchesBottom == true else { return nil }
        return pane
    }

    var body: some View {
        ZStack {
            Theme.canvas.ignoresSafeArea()

            paneLayer

            if vm.panes.isEmpty {
                emptyState
            }

            if !vm.editingLayout, let camera = vm.babyCamera {
                FloatingVitals(model: vm.widget, service: vm.vitals, camera: camera,
                               controlsVisible: vm.controlsVisible && !vm.locked,
                               interactive: !vm.locked) { showVitals(camera) }
            }

            bottomControls

            if vm.nightstandShown {
                NightstandView(service: vm.vitals, camera: vm.babyCamera, rooms: vm.rooms,
                               wakesOnSound: vm.config.settings.cryAlertsEnabled) {
                    if vm.locked { vm.revealControls() } else { vm.setNightstand(false) }
                }
                .transition(.opacity)
            }

            if vm.locked && vm.controlsVisible {
                lockChip
                    .transition(.opacity)
            }

            if let toast = vm.toast {
                VStack {
                    ToastView(message: toast)
                        .padding(.top, 14)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .coordinateSpace(.monitor)
        .contentShape(Rectangle())
        .onTapGesture { vm.toggleControls() }
        .onLongPressGesture(minimumDuration: 0.7) {
            if vm.locked {
                vm.setLocked(false)
                vm.showToast("Unlocked")
            }
        }
        .nightMode(enabled: vm.nightActive, dim: vm.nightDim, warmth: vm.nightWarmth)
        // Outside the night dimming, and at the bottom, where they can't cover the baby's numbers.
        .overlay(alignment: .bottom) { warnings }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showSettings, onDismiss: { vm.applySettingsChange() }) {
            SettingsView(config: vm.config)
        }
        .sheet(item: $vitalsSheet) { sheet in
            VitalsHistoryView(service: vm.vitals, dsn: sheet.dsn, title: sheet.title)
        }
        .sheet(item: $babySheet) { sheet in
            if let control = vm.owletControl {
                BabyControlsView(control: control, camera: sheet.camera, title: sheet.title)
            }
        }
        .sheet(isPresented: $showSoundEvents) {
            SoundEventsView(vm: vm)
        }
        .alert("Save view", isPresented: $showSaveView) {
            TextField("View name", text: $newViewName)
            Button("Save") {
                vm.config.saveCurrentAsNewLayout(name: newViewName)
                vm.rebuildPanes()
                newViewName = ""
                vm.showToast("View saved")
            }
            Button("Cancel", role: .cancel) { newViewName = "" }
        } message: {
            Text("Name this camera arrangement so you can switch back to it anytime from the Views menu.")
        }
    }

    // MARK: Warnings

    @ViewBuilder
    private var warnings: some View {
        VStack(spacing: 8) {
            if !vm.lost.isEmpty {
                LostBanner(lost: vm.lost, silenced: vm.alarmSilenced || !vm.config.settings.lostAlarmEnabled) { vm.silenceAlarm() }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let level = vm.onBattery {
                Label("On battery · \(level)%", systemImage: level <= 20 ? "battery.25" : "battery.75")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(level <= 20 ? Theme.danger : Theme.warn)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .glassPill()
                    .allowsHitTesting(false)
            }
        }
        .padding(.bottom, !vm.controlsVisible ? 14 : barFisheye == nil ? 94 : 150)
        .padding(.horizontal, 16)
        .animation(.easeInOut(duration: 0.25), value: vm.controlsVisible)
    }

    // MARK: Panes

    @ViewBuilder
    private var paneLayer: some View {
        GeometryReader { geo in
            if let id = vm.fullscreenPaneID,
               let pane = vm.panes.first(where: { $0.id == id }) {
                CameraPaneView(pane: pane,
                               isFullscreen: true,
                               controlsVisible: vm.controlsVisible && !vm.locked,
                               interactive: !vm.locked,
                               vitalsService: vm.vitals,
                               widget: vm.widget,
                               others: vm.panes.filter { $0.source.id != pane.source.id },
                               onToggleFullscreen: { vm.toggleFullscreen(pane.id) },
                               onToast: { vm.showToast($0) },
                               onShowVitals: { showVitals(pane.camera) },
                               onBabyControls: { showBabyControls(pane.camera) })
                    .ignoresSafeArea()
            } else {
                LayoutCanvas(vm: vm, size: geo.size,
                             onShowVitals: { showVitals($0) },
                             onShowBabyControls: { showBabyControls($0) })
            }
        }
    }

    // MARK: Controls

    @ViewBuilder
    private var bottomControls: some View {
        if vm.editingLayout {
            VStack {
                Spacer()
                LayoutEditorBar(vm: vm, onSaveView: { showSaveView = true })
            }
            .padding(.bottom, 18)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if !vm.locked && vm.controlsVisible {
            VStack(spacing: 12) {
                Spacer()
                if let fisheye = barFisheye { PresetPicker(pane: fisheye) }
                ControlBar(vm: vm,
                           onOpenSettings: { showSettings = true },
                           onSaveView: { showSaveView = true },
                           onShowEvents: { showSoundEvents = true })
            }
            // Using the controls keeps them up.
            .simultaneousGesture(TapGesture().onEnded { vm.scheduleControlsHide() })
            .padding(.bottom, 18)
            .transition(.opacity)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "video.slash")
                .font(.system(size: 42, weight: .semibold))
                .foregroundStyle(Theme.textTertiary)
            Text("No cameras yet")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
            Text("Open Settings to connect to Frigate and add your cameras.")
                .font(.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
            Button { showSettings = true } label: {
                Label("Open Settings", systemImage: "gearshape.fill")
            }
            .glassButton(prominent: true)
            .padding(.top, 4)
        }
        .padding(40)
    }

    private var lockChip: some View {
        VStack {
            Spacer()
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.caption.weight(.semibold))
                Text("Locked · long-press to unlock")
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .glassPill()
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { vm.setLocked(false) }
            .padding(.bottom, 18)
        }
    }
}
