import Foundation

/// CPU-side mirror of the `DewarpUniforms` struct in `Shaders.metal`.
/// Field order and sizes MUST match the Metal struct exactly (all 4-byte
/// scalars, no SIMD packing surprises).
struct DewarpUniformsData {
    var mode: Int32 = 0          // 0 = passthrough, 1 = panorama, 2 = perspective
    var rotation: Int32 = 0      // 0,1,2,3 → 0/90/180/270°
    var flip: Int32 = 0          // 0/1 horizontal flip
    var pad0: Int32 = 0

    var centerX: Float = 0.5
    var centerY: Float = 0.5
    var radius: Float = 0.5
    var lensFOV: Float = 3.4907       // 200° in radians

    var outputFOV: Float = 1.6581     // 95° in radians
    var pan: Float = 0
    var tilt: Float = 0
    var zoom: Float = 1

    var panoUp: Float = 0.2094        // 12°
    var panoDown: Float = 1.5708      // 90°
    var roll: Float = 0
    var texAspect: Float = 1.7778

    var viewAspect: Float = 1.7778
    var pad1: Float = 0               // fisheye: half the view's angle, radians
    var pad2: Float = 0               // fisheye: 0 = straight lines, 1 = lens-like
    var pad3: Float = 0

    static func make(isFisheye: Bool,
                     params: DewarpParams,
                     orientation: ViewOrientation,
                     mode: FisheyeProjectionMode) -> DewarpUniformsData {
        var u = DewarpUniformsData()
        u.mode = isFisheye ? 2 : 0
        u.flip = params.flipHorizontal ? 1 : 0
        u.centerX = params.centerX
        u.centerY = params.centerY
        u.radius = params.radius
        u.lensFOV = params.lensFOVDegrees * .pi / 180
        u.outputFOV = params.outputFOVDegrees * .pi / 180
        u.pan = orientation.pan
        u.tilt = orientation.tilt
        u.zoom = orientation.zoom
        u.roll = params.roll
        return u
    }

    /// The uniforms to draw with, once the picture's and the pane's shapes are known: zoom and
    /// offsets are held to what exists, so no saved framing can show an empty pane.
    func resolved(texAspect tex: Float, viewAspect view: Float) -> DewarpUniformsData {
        var u = self
        u.texAspect = tex
        u.viewAspect = view
        if mode == 0 {
            let o = Framing.clampFlat(ViewOrientation(pan: pan, tilt: tilt, zoom: zoom), tex: tex, view: view)
            u.pan = o.pan; u.tilt = o.tilt; u.zoom = o.zoom
        } else {
            let lowest = Framing.fisheyeMinZoom(outputFOV: outputFOV, lensFOV: lensFOV, view: view)
            u.zoom = min(max(zoom, lowest), Framing.maxZoom)
            u.pad1 = outputFOV / 2 / u.zoom                              // half-angle, top to centre
            u.pad2 = 1 - Framing.smoothstep(0.6, 1, u.zoom)             // 0 = straight lines, 1 = lens
            // Zooming all the way out brings the lens circle to the middle.
            u.tilt = tilt * Framing.smoothstep(lowest, max(lowest * 1.6, 0.6), u.zoom)
        }
        return u
    }
}

/// The math behind drag and pinch, free of UI so it can be tested on its own.
enum Framing {
    static let maxZoom: Float = 6

    static func smoothstep(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(max((x - a) / max(b - a, 1e-4), 0), 1)
        return t * t * (3 - 2 * t)
    }

    // Flat cameras. Zoom 1 fills the pane; below 1 shows more, down to the whole picture.

    static func flatMinZoom(tex: Float, view: Float) -> Float { min(tex / view, view / tex) }

    /// Keep the window on the picture. Sides cropped by "fill" can be dragged into view.
    static func clampFlat(_ o: ViewOrientation, tex: Float, view: Float) -> ViewOrientation {
        var o = o
        o.zoom = min(max(o.zoom, flatMinZoom(tex: tex, view: view)), maxZoom)
        let (w, h) = pictureSize(tex: tex, view: view)
        let limitX = max(0, (w - 1 / o.zoom) / 2), limitY = max(0, (h - 1 / o.zoom) / 2)
        o.pan = min(max(o.pan, -limitX), limitX)
        o.tilt = min(max(o.tilt, -limitY), limitY)
        return o
    }

    /// The whole picture's size in panes at zoom 1 (one side is 1, the cropped side is more).
    static func pictureSize(tex: Float, view: Float) -> (w: Float, h: Float) {
        view > tex ? (1, view / tex) : (tex / view, 1)
    }

    /// Drag: the picture follows the finger. `dx`/`dy` are fractions of the pane.
    static func dragFlat(_ o: ViewOrientation, dx: Float, dy: Float, tex: Float, view: Float) -> ViewOrientation {
        var o = clampFlat(o, tex: tex, view: view)
        o.pan -= dx / o.zoom
        o.tilt -= dy / o.zoom
        return wholeIfWhole(clampFlat(o, tex: tex, view: view), lowest: flatMinZoom(tex: tex, view: view))
    }

    /// All the way out is stored as "the whole picture", not as this pane's number for it, which
    /// would crop the picture after a rotation or a trip to fullscreen.
    static func wholeIfWhole(_ o: ViewOrientation, lowest: Float) -> ViewOrientation {
        o.zoom <= lowest * 1.005 ? .wholePicture : o
    }

    /// Pinch: what's under the fingers (`at`, 0…1 of the pane) stays there.
    static func zoomFlat(_ o: ViewOrientation, by scale: Float, at: SIMD2<Float>, tex: Float, view: Float) -> ViewOrientation {
        var o = clampFlat(o, tex: tex, view: view)
        let before = o.zoom
        o.zoom = min(max(before * scale, flatMinZoom(tex: tex, view: view)), maxZoom)
        o.pan += (at.x - 0.5) * (1 / before - 1 / o.zoom)
        o.tilt += (at.y - 0.5) * (1 / before - 1 / o.zoom)
        o = clampFlat(o, tex: tex, view: view)
        return scale < 1 ? wholeIfWhole(o, lowest: flatMinZoom(tex: tex, view: view)) : o
    }

    // Ceiling fisheye. `tilt` is how far from straight down, `pan` the compass direction.

    /// Low enough that the whole lens circle fits the pane's shorter side.
    static func fisheyeMinZoom(outputFOV: Float, lensFOV: Float, view: Float) -> Float {
        (outputFOV / 2) / (lensFOV / 2 * 1.03 / min(view, 1))
    }

    /// How far from straight down the aim can go before the pane is mostly outside the lens.
    static func fisheyeMaxTilt(zoom: Float, outputFOV: Float, lensFOV: Float) -> Float {
        min(max(lensFOV / 2 - outputFOV / 2 / zoom * 0.85, 0.3), 1.4)
    }

    /// Drag moves the aim across the floor like a map, so it never spins when looking straight down.
    static func dragFisheye(_ o: ViewOrientation, dx: Float, dy: Float, outputFOV: Float, lensFOV: Float,
                            view: Float, invertX: Bool, invertY: Bool) -> ViewOrientation {
        var o = o
        o.zoom = min(max(o.zoom, fisheyeMinZoom(outputFOV: outputFOV, lensFOV: lensFOV, view: view)), maxZoom)
        let span = min(outputFOV / o.zoom, 2.4)
        var x = o.tilt * cos(o.pan), y = o.tilt * sin(o.pan)
        x -= (invertX ? -1 : 1) * dx * span * view
        y -= (invertY ? -1 : 1) * dy * span
        // Stop at the lens's edge. A saved view already past it can only be dragged back in.
        let limit = max(fisheyeMaxTilt(zoom: o.zoom, outputFOV: outputFOV, lensFOV: lensFOV), min(o.tilt, 1.4))
        o.tilt = min((x * x + y * y).squareRoot(), limit)
        if o.tilt > 1e-4 { o.pan = atan2(y, x) }
        return wholeIfWhole(o, lowest: fisheyeMinZoom(outputFOV: outputFOV, lensFOV: lensFOV, view: view))
    }

    static func zoomFisheye(_ o: ViewOrientation, by scale: Float, outputFOV: Float, lensFOV: Float, view: Float) -> ViewOrientation {
        var o = o
        let lowest = fisheyeMinZoom(outputFOV: outputFOV, lensFOV: lensFOV, view: view)
        o.zoom = min(max(max(o.zoom, lowest) * scale, lowest), maxZoom)
        if scale < 1 {     // a wider view near the edge eases back towards the middle
            let limit = fisheyeMaxTilt(zoom: o.zoom, outputFOV: outputFOV, lensFOV: lensFOV)
            if o.tilt > limit { o.tilt = max(limit, o.tilt * scale) }
        }
        return scale < 1 ? wholeIfWhole(o, lowest: lowest) : o
    }
}
