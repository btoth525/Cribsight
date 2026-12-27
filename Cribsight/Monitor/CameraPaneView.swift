import SwiftUI
import UIKit

/// A single camera pane: the Metal video, gestures (fisheye PTZ), label,
/// connection/health badge, VU meter, cry flash, and quick controls.
struct CameraPaneView: View {
    @ObservedObject var pane: PaneViewModel
    var isFullscreen: Bool
    var controlsVisible: Bool
    /// When false (e.g. while arranging the layout), the pane's own PTZ gestures
    /// and quick controls are suppressed so drag-to-move/resize wins.
    var interactive: Bool = true
    /// Live vitals source for the Baby Mode HUD (the overlay observes it directly so
    /// polling refreshes only the pill, not the video). Nil hides the HUD.
    var vitalsService: VitalsService? = nil
    /// Where the vitals card is; it can be pulled off the picture.
    var widget: VitalsWidgetModel? = nil
    /// Fullscreen: the cameras that aren't showing, so nothing about them goes unseen.
    var others: [PaneViewModel] = []
    /// Show the fisheye's saved framings inside the pane.
    var showsPresets = false
    var onToggleFullscreen: () -> Void
    var onToast: (String) -> Void
    var onShowVitals: (() -> Void)? = nil
    /// Open the talk + lullaby controls (Owlet-bridge cameras only).
    var onBabyControls: (() -> Void)? = nil

    // Which gesture the running totals belong to: SwiftUI can drop a gesture without ending it, and
    // the next one must not start from the old one's leftovers.
    @State private var dragStart: CGPoint?
    @State private var lastDrag: CGSize = .zero
    @State private var pinchStart: CGPoint?
    @State private var lastZoom: CGFloat = 1

    private var corner: CGFloat { isFullscreen ? 0 : Theme.paneCornerRadius }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black

                if interactive {
                    MetalDewarpView(renderer: pane.renderer)
                        .gesture(dragGesture(geo.size))
                        .onTapGesture(count: 2) { onToggleFullscreen() }
                } else {
                    MetalDewarpView(renderer: pane.renderer)
                        .allowsHitTesting(false)
                }

                if pane.trouble?.hidesPicture == true {
                    offlineVeil
                }

                if pane.cryActive {
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .strokeBorder(Theme.danger, lineWidth: 4)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }

                overlays(geo: geo)
                    .padding(14)
            }
            // On the whole pane, not just the video: a finger that lands on the vitals or a button
            // still counts towards the pinch.
            .simultaneousGesture(magnifyGesture(geo.size), including: interactive ? .all : .subviews)
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: isFullscreen ? 0 : 1)
            )
        }
    }

    // MARK: Overlays

    private func overlays(geo: GeometryProxy) -> some View {
        // Vitals and buttons side by side need the room; on a phone the buttons go underneath, so
        // her heart rate and oxygen stay readable.
        let hasVitals = pane.camera.babyMode && vitalsService != nil
        let roomy = geo.size.width >= 700 && geo.size.height >= 300
        let narrow = geo.size.width < 560
        let controlsBelow = hasVitals && narrow
        return VStack {
            // Top: label (left), and status + per-pane controls (right). Keeping the
            // controls up here means they never collide with the global control bar
            // that floats over the bottom-center on a side-by-side layout.
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    labelBadge
                    if !narrow { vitals(large: roomy) }
                    if !narrow { otherPills }
                }
                .layoutPriority(narrow ? 0 : 1)
                Spacer()
                VStack(alignment: .trailing, spacing: 8) {
                    statusBadge
                    if controlsVisible && !controlsBelow {
                        quickControls(geo: geo)
                            .transition(.opacity)     // no sliding: a button must be where the finger lands
                    }
                }
            }
            if narrow {     // the full width, so the numbers can be big
                vitals(large: false).frame(maxWidth: .infinity, alignment: .leading)
            }
            if controlsVisible && controlsBelow {
                HStack {
                    Spacer()
                    quickControls(geo: geo)
                }
                .transition(.opacity)
            }
            // A row of its own on a phone: beside the buttons it would push them off the screen.
            if narrow && !others.isEmpty {
                VStack(alignment: .leading, spacing: 8) { otherPills }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Spacer()
            if controlsVisible && showsPresets && pane.camera.isFisheye {
                PresetPicker(pane: pane).transition(.opacity)
            }
            HStack {
                if pane.isMuted {
                    note("Muted", icon: "speaker.slash.fill")
                } else {
                    VUMeter(level: min(1, pane.stats.audioLevel * 6))
                }
                if let trouble = pane.trouble, !trouble.hidesPicture {
                    note(trouble.text, icon: "exclamationmark.triangle.fill")
                }
                Spacer()
            }
        }
        .animation(.easeInOut(duration: 0.25), value: controlsVisible)
    }

    @ViewBuilder
    private func vitals(large: Bool) -> some View {
        if pane.camera.babyMode, let vitalsService, let widget {
            DockedVitals(model: widget, service: vitalsService, camera: pane.camera, large: large,
                         controlsVisible: controlsVisible, interactive: interactive) { onShowVitals?() }
                .transition(.opacity)
        }
    }

    private var otherPills: some View {
        ForEach(others) { other in
            OtherCameraPill(pane: other, service: vitalsService, widget: widget) { onToggleFullscreen() }
        }
    }

    private func note(_ text: String, icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
            Text(text)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(Theme.warn)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .glassPill()
    }

    private var labelBadge: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(pane.camera.displayName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .glassPill()
    }

    private var statusBadge: some View {
        HStack(spacing: 6) {
            Text(statusText)
                .font(.caption.weight(.semibold))
                .foregroundStyle(statusColor)
            if statusText == "Live" && pane.stats.fps > 0 {
                Text("· \(Int(pane.stats.fps)) fps")
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassPill()
    }

    private func quickControls(geo: GeometryProxy) -> some View {
        // On a small tile show only the essentials so the row never overflows.
        let tiny = geo.size.width < 160
        let compact = geo.size.width < 240
        return HStack(spacing: 8) {
            if !tiny {
                GlassIconButton(systemName: pane.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                active: !pane.isMuted, size: 44,
                                label: pane.isMuted ? "Unmute" : "Mute") {
                    pane.toggleMute()
                }
            }
            if !tiny && pane.camera.bridgeName != nil && onBabyControls != nil {
                GlassIconButton(systemName: "music.mic", size: 44, label: "Sound machine") {
                    onBabyControls?()
                }
            }
            if !compact {
                GlassIconButton(systemName: "arrow.counterclockwise", size: 44, label: "Reset view") {
                    pane.resetView()
                }
            }
            if !compact {
                GlassIconButton(systemName: "camera.fill", size: 44, label: "Save snapshot") {
                    takeSnapshot(size: geo.size)
                }
            }
            GlassIconButton(systemName: isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                            size: 44,
                            label: isFullscreen ? "Exit fullscreen" : "Fullscreen") {
                onToggleFullscreen()
            }
        }
    }

    private var offlineVeil: some View {
        ZStack {
            Color.black.opacity(0.55)
            VStack(spacing: 12) {
                if case .failed(let message) = pane.connectionState {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(Theme.warn)
                    Text(pane.connectionState.label)
                        .font(.headline)
                        .foregroundStyle(Theme.textPrimary)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                } else {
                    ProgressView()
                        .tint(Theme.accent)
                    Text(pane.connectionState.isLive ? "Waiting for the picture…" : pane.connectionState.label)
                        .font(.headline)
                        .foregroundStyle(Theme.textPrimary)
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// "Live" only when a picture is really arriving.
    private var statusText: String {
        pane.connectionState.isLive && pane.trouble == .picture ? "No picture" : pane.connectionState.label
    }

    private var statusColor: Color {
        switch pane.connectionState {
        case .live: return pane.trouble == nil ? Theme.live : Theme.warn
        case .connecting, .reconnecting: return Theme.warn
        case .failed: return Theme.danger
        case .idle: return Theme.textTertiary
        }
    }

    // MARK: Actions

    private func takeSnapshot(size: CGSize) {
        let scale = UIScreen.main.scale
        let target = CGSize(width: max(640, size.width * scale), height: max(360, size.height * scale))
        guard let image = pane.snapshot(size: target) else {
            onToast("Snapshot unavailable")
            return
        }
        SnapshotService.save(image) { result in
            switch result {
            case .saved: Haptics.success(); onToast("Saved to Photos")
            case .denied: onToast("Allow Photos access to save")
            case .failed: onToast("Couldn't save snapshot")
            }
        }
    }

    // MARK: Gestures

    private func dragGesture(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 8)     // a shaky tap is still a tap
            .onChanged { value in
                if dragStart != value.startLocation {
                    dragStart = value.startLocation
                    lastDrag = value.translation
                }
                let dx = Float((value.translation.width - lastDrag.width) / max(1, size.width))
                let dy = Float((value.translation.height - lastDrag.height) / max(1, size.height))
                lastDrag = value.translation
                pane.applyDrag(dx: dx, dy: dy, view: Self.aspect(size))
            }
            .onEnded { _ in dragStart = nil; pane.endInteraction() }
    }

    private static func aspect(_ size: CGSize) -> Float { Float(max(1, size.width) / max(1, size.height)) }

    private func magnifyGesture(_ size: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if pinchStart != value.startLocation {
                    pinchStart = value.startLocation
                    lastZoom = 1
                }
                let delta = value.magnification / max(0.01, lastZoom)
                lastZoom = value.magnification
                pane.applyZoom(Float(delta),
                               at: SIMD2(Float(value.startAnchor.x), Float(value.startAnchor.y)),
                               view: Self.aspect(size))
            }
            .onEnded { _ in pinchStart = nil; pane.endInteraction() }
    }
}
