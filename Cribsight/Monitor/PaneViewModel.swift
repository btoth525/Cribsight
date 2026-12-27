import Foundation
import SwiftUI
import UIKit
import Combine

/// Drives a single layout slot: its own Metal renderer + fisheye framing, sharing
/// the underlying `CameraSource` (connection/audio/stats) with any other panes of
/// the same camera. So one ceiling fisheye can power several panes, each aimed at
/// a different crib.
final class PaneViewModel: ObservableObject, Identifiable {
    /// The layout slot id (a camera may back several slots).
    let id: UUID

    let source: CameraSource
    /// Owned here so it survives SwiftUI view rebuilds; reads the shared sink.
    let renderer: DewarpRenderer

    @Published var orientation: ViewOrientation
    @Published var mode: FisheyeProjectionMode

    /// Persist the per-slot framing (slot id, view) after the user reaims.
    var onAimChanged: ((UUID, SlotView) -> Void)?

    private var cancellable: AnyCancellable?

    // Forwarded source state (so the view only needs to observe the pane).
    var camera: CameraSettings { source.camera }
    var connectionState: PaneConnectionState { source.connectionState }
    var stats: PaneStats { source.stats }
    var isMuted: Bool { source.isMuted }
    var cryActive: Bool { source.cryActive }
    var trouble: CameraSource.Trouble? { source.trouble }

    init(slotID: UUID, source: CameraSource, initialView: SlotView?) {
        self.id = slotID
        self.source = source
        self.renderer = DewarpRenderer(sink: source.sink)
        let cam = source.camera
        // Flat cameras open on the whole picture, so nothing at the edges is hidden.
        self.orientation = initialView?.orientation
            ?? (cam.isFisheye ? cam.dewarp.defaultOrientation : .wholePicture)
        self.mode = initialView?.mode ?? cam.dewarp.mode
        updateUniforms()
        // Re-publish source changes (connection/stats/mute/cry) as our own.
        cancellable = source.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    // MARK: Audio

    func toggleMute() { source.toggleMute() }

    // MARK: Gestures / framing

    /// `dx`/`dy` are drag deltas as fractions of the pane, `view` the pane's width / height.
    func applyDrag(dx: Float, dy: Float, view: Float) {
        if camera.isFisheye {
            let lens = camera.dewarp
            orientation = Framing.dragFisheye(orientation, dx: dx, dy: dy,
                                              outputFOV: lens.outputFOVDegrees * .pi / 180,
                                              lensFOV: lens.lensFOVDegrees * .pi / 180, view: view,
                                              invertX: lens.invertPan, invertY: lens.invertTilt)
        } else {
            orientation = Framing.dragFlat(orientation, dx: dx, dy: dy, tex: renderer.texAspect, view: view)
        }
        updateUniforms()
    }

    func applyZoom(_ scale: Float, at anchor: SIMD2<Float>, view: Float) {
        if camera.isFisheye {
            let lens = camera.dewarp
            orientation = Framing.zoomFisheye(orientation, by: scale,
                                              outputFOV: lens.outputFOVDegrees * .pi / 180,
                                              lensFOV: lens.lensFOVDegrees * .pi / 180, view: view)
        } else {
            orientation = Framing.zoomFlat(orientation, by: scale, at: anchor, tex: renderer.texAspect, view: view)
        }
        updateUniforms()
    }

    func apply(preset: ViewPreset) {
        mode = preset.mode
        orientation = preset.orientation
        updateUniforms()
        persistAim()
        Haptics.selection()
    }

    func resetView() {
        orientation = camera.isFisheye ? camera.dewarp.defaultOrientation : .wholePicture
        mode = camera.dewarp.mode
        updateUniforms()
        persistAim()
        Haptics.tap()
    }

    /// Called when a PTZ gesture ends, to save the new framing for this slot.
    func endInteraction() {
        persistAim()
    }

    func snapshot(size: CGSize) -> UIImage? {
        renderer.snapshot(size: size)
    }

    /// Re-push uniforms after the camera's settings changed (fisheye calibration,
    /// flips, FOV). Keeps the user's current aim; only the lens params refresh.
    func refreshCameraParams() {
        updateUniforms()
    }

    // MARK: Internal

    private func persistAim() {
        onAimChanged?(id, SlotView(mode: mode, orientation: orientation))
    }

    private func updateUniforms() {
        renderer.uniforms = DewarpUniformsData.make(isFisheye: camera.isFisheye,
                                                    params: camera.dewarp,
                                                    orientation: orientation,
                                                    mode: mode)
    }
}
