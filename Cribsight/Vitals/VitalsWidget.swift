import SwiftUI
import UIKit

/// Where the vitals card is: on the baby's picture, or floating free at a place and size of its own.
struct VitalsWidget: Codable, Equatable {
    var floating = false
    /// Centre of the card, as fractions of the screen, so it survives turning the iPad.
    var x = 0.5
    var y = 0.5
    var scale = 1.0
}

/// Moves and sizes the floating card. Kept apart from the monitor's own state: following a finger
/// must not redraw the cameras.
final class VitalsWidgetModel: ObservableObject {
    @Published private(set) var widget: VitalsWidget
    /// The card is being pulled off the picture. The docked card stays, unseen, until the finger
    /// lifts, because it owns the gesture.
    @Published private(set) var lifting = false

    /// Set by the floating layer.
    var screen: CGSize = .zero
    private var card: (size: CGSize, scale: Double) = (.zero, 1)

    /// The stacked view and fullscreen each remember their own place: a card parked between the
    /// two pictures would sit right on the baby once hers fills the screen.
    var fullscreen = false {
        didSet {
            guard fullscreen != oldValue else { return }
            lifting = false
            (widget, other) = (other, widget)
        }
    }
    private var other: VitalsWidget

    private let store: (_ stacked: VitalsWidget, _ fullscreen: VitalsWidget) -> Void
    static let margin: CGFloat = 14
    static let scales = 0.4...2.8

    init(stacked: VitalsWidget, fullscreen: VitalsWidget,
         store: @escaping (_ stacked: VitalsWidget, _ fullscreen: VitalsWidget) -> Void) {
        widget = stacked
        other = fullscreen
        self.store = store
    }

    private func save() {
        fullscreen ? store(other, widget) : store(widget, other)
    }

    var floating: Bool { widget.floating }
    var scale: Double { widget.scale }

    func measured(_ size: CGSize) { card = (size, widget.scale) }

    /// The centre, kept so that the whole card is on screen.
    func center(size: CGSize? = nil) -> CGPoint {
        clamp(CGPoint(x: widget.x * screen.width, y: widget.y * screen.height), size ?? card.size)
    }

    // MARK: Off and back on

    /// Off the picture, starting exactly where the docked card is.
    func lift(from frame: CGRect, scale: Double, held: Bool) {
        lifting = held
        widget.scale = scale
        card = (frame.size, scale)
        widget.floating = true
        move(to: CGPoint(x: frame.midX, y: frame.midY))
        if !held { save() }
        Haptics.rigid()
    }

    func letGo(velocity: CGPoint) {
        guard lifting else { return }
        lifting = false
        settle(velocity: velocity)
    }

    func dock() {
        lifting = false
        widget.floating = false
        save()
        Haptics.rigid()
    }

    // MARK: Move and size

    func move(to point: CGPoint) {
        guard screen.width > 0, screen.height > 0 else { return }
        let c = clamp(point, card.size)
        widget.x = c.x / screen.width
        widget.y = c.y / screen.height
    }

    func resize(to scale: Double) {
        var limit = Self.scales.upperBound
        if card.size.width > 0, card.size.height > 0 {
            limit = min(limit,
                        card.scale * (screen.width - 2 * Self.margin) / card.size.width,
                        card.scale * (screen.height - 2 * Self.margin) / card.size.height)
        }
        widget.scale = max(Self.scales.lowerBound, min(scale, limit))
    }

    /// Glide on a little in the direction of the throw, then line up with an edge or the middle.
    func settle(velocity: CGPoint = .zero) {
        var c = center()
        c = clamp(CGPoint(x: c.x + velocity.x * 0.12, y: c.y + velocity.y * 0.12), card.size)
        let halfW = card.size.width / 2 + Self.margin, halfH = card.size.height / 2 + Self.margin
        func snap(_ value: CGFloat, _ stops: [CGFloat]) -> CGFloat {
            stops.first { abs($0 - value) < 18 } ?? value
        }
        let snapped = CGPoint(x: snap(c.x, [halfW, screen.width - halfW, screen.width / 2]),
                              y: snap(c.y, [halfH, screen.height - halfH, screen.height / 2]))
        if snapped != c { Haptics.soft() }
        withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) { move(to: snapped) }
        save()
    }

    private func clamp(_ p: CGPoint, _ size: CGSize) -> CGPoint {
        func fit(_ v: CGFloat, _ length: CGFloat, _ full: CGFloat) -> CGFloat {
            let half = length / 2 + Self.margin
            return half * 2 >= full ? full / 2 : min(max(v, half), full - half)
        }
        return CGPoint(x: fit(p.x, size.width, screen.width), y: fit(p.y, size.height, screen.height))
    }
}

/// The monitor's own coordinates, shared by the docked card and the floating one.
extension CoordinateSpaceProtocol where Self == NamedCoordinateSpace {
    static var monitor: NamedCoordinateSpace { .named("monitor") }
}

// MARK: - On the picture

/// The card on the baby's picture. Drag it to take it off.
struct DockedVitals: View {
    @ObservedObject var model: VitalsWidgetModel
    let service: VitalsService
    let camera: CameraSettings
    var large: Bool
    var controlsVisible: Bool
    var interactive: Bool
    var onTap: () -> Void

    @State private var frame: CGRect = .zero
    @State private var start: CGPoint?

    var body: some View {
        if !model.floating || model.lifting {
            VitalsOverlay(service: service, camera: camera, large: large, onTap: onTap)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .monitor) } action: { frame = $0 }
                .gesture(WidgetPan(fingers: 1) { pull($0) })     // two fingers still zoom the picture
                .overlay(alignment: .topTrailing) {
                    if controlsVisible && interactive && !model.lifting {
                        WidgetButton(icon: "pip.exit", label: "Float the vitals") {
                            withAnimation(.spring(response: 0.38, dampingFraction: 0.75)) {
                                model.lift(from: frame.offsetBy(dx: 18, dy: 18), scale: scale, held: false)
                            }
                        }
                        .offset(x: 22, y: -22)
                        .transition(.opacity)
                    }
                }
                .opacity(model.lifting ? 0 : 1)
                .accessibilityAction(named: "Float the vitals") { model.lift(from: frame, scale: scale, held: false) }
                .allowsHitTesting(interactive)
        }
    }

    /// The size that matches the docked card, so it doesn't jump when it comes off.
    private var scale: Double { large ? 1 : 0.68 }

    private func pull(_ r: UIPanGestureRecognizer) {
        switch r.state {
        case .began:
            start = CGPoint(x: frame.midX, y: frame.midY)
            model.lift(from: frame, scale: scale, held: true)
        case .changed:
            guard let start else { return }
            let t = r.translation(in: nil)
            model.move(to: CGPoint(x: start.x + t.x, y: start.y + t.y))
        default:        // also when iOS takes the touch away
            guard start != nil else { return }
            start = nil
            model.letGo(velocity: r.state == .ended ? r.velocity(in: nil) : .zero)
        }
    }
}

// MARK: - Floating

/// The layer over the cameras that holds the card once it's off the picture: one finger moves it,
/// two size it, and so does the corner grip.
struct FloatingVitals: View {
    @ObservedObject var model: VitalsWidgetModel
    let service: VitalsService
    let camera: CameraSettings
    var controlsVisible: Bool
    var interactive: Bool
    var onTap: () -> Void

    @State private var size: CGSize = .zero
    @State private var panStart: CGPoint?
    @State private var scaleStart: Double?
    @State private var gripStart: (scale: Double, reach: CGFloat)?

    private var active: Bool { panStart != nil || scaleStart != nil || gripStart != nil || model.lifting }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if model.floating {
                    card(in: geo.size)
                        .position(model.center(size: size))
                }
            }
            .onChange(of: geo.size, initial: true) { _, new in model.screen = new }
        }
    }

    private func card(in screen: CGSize) -> some View {
        VitalsOverlay(service: service, camera: camera, large: true, scale: model.scale,
                      detail: .fitting(scale: model.scale, screen: screen), onTap: onTap)
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0; model.measured($0) }
            .shadow(color: .black.opacity(active ? 0.55 : 0.3), radius: active ? 26 : 12, y: active ? 14 : 5)
            .scaleEffect(active ? 1.03 : 1)
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: active)
            .overlay(alignment: .topTrailing) {
                if controlsVisible && interactive && !active {
                    WidgetButton(icon: "pin.fill", label: "Put the vitals back on the picture") {
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.8)) { model.dock() }
                    }
                    .offset(x: 22, y: -22)
                    .transition(.opacity)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if interactive && (controlsVisible || gripStart != nil) {
                    grip.offset(x: 22, y: 22).transition(.opacity)
                }
            }
            .contentShape(Rectangle().inset(by: -16))       // easier to get two fingers on a small one
            .gesture(WidgetPan { pan($0) })
            .gesture(WidgetPinch { pinch($0) })
            .allowsHitTesting(interactive)
            .accessibilityAdjustableAction { direction in
                model.resize(to: model.scale * (direction == .increment ? 1.2 : 1 / 1.2))
                model.settle()
            }
            .accessibilityAction(named: "Put back on the picture") { model.dock() }
    }

    private func pan(_ r: UIPanGestureRecognizer) {
        switch r.state {
        case .began:
            panStart = model.center(size: size)
        case .changed:
            guard let panStart else { return }
            let t = r.translation(in: nil)
            model.move(to: CGPoint(x: panStart.x + t.x, y: panStart.y + t.y))
        default:
            guard panStart != nil else { return }
            panStart = nil
            model.settle(velocity: r.state == .ended ? r.velocity(in: nil) : .zero)
        }
    }

    private func pinch(_ r: UIPinchGestureRecognizer) {
        switch r.state {
        case .began:
            scaleStart = model.scale
        case .changed:
            if let scaleStart { model.resize(to: scaleStart * r.scale) }
        default:
            guard scaleStart != nil else { return }
            scaleStart = nil
            if panStart == nil { model.settle() }
        }
    }

    /// Pulling the corner sizes the card around its middle.
    private var grip: some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(Theme.textPrimary)
            .frame(width: 32, height: 32)
            .glassPill()
            .frame(width: 48, height: 48)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .monitor)
                    .onChanged { value in
                        let c = model.center(size: size)
                        func reach(_ p: CGPoint) -> CGFloat { max(20, hypot(p.x - c.x, p.y - c.y)) }
                        if gripStart == nil { gripStart = (model.scale, reach(value.startLocation)) }
                        if let gripStart { model.resize(to: gripStart.scale * reach(value.location) / gripStart.reach) }
                    }
                    .onEnded { _ in gripStart = nil; model.settle() }
            )
            .accessibilityHidden(true)      // sizing is an adjustable action on the card
    }
}

private struct WidgetButton: View {
    let icon: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Theme.textPrimary)
                .frame(width: 32, height: 32)
                .glassPill()
                .frame(width: 48, height: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - Recognizers

/// UIKit's own pan: unlike SwiftUI's drag, it carries on smoothly as a second finger lands or lifts.
private struct WidgetPan: UIGestureRecognizerRepresentable {
    var fingers = 2
    let onChange: (UIPanGestureRecognizer) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> TogetherDelegate { TogetherDelegate() }
    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let r = UIPanGestureRecognizer()
        r.maximumNumberOfTouches = fingers
        r.delegate = context.coordinator
        return r
    }
    func handleUIGestureRecognizerAction(_ r: UIPanGestureRecognizer, context: Context) { onChange(r) }
}

private struct WidgetPinch: UIGestureRecognizerRepresentable {
    let onChange: (UIPinchGestureRecognizer) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> TogetherDelegate { TogetherDelegate() }
    func makeUIGestureRecognizer(context: Context) -> UIPinchGestureRecognizer {
        let r = UIPinchGestureRecognizer()
        r.delegate = context.coordinator
        return r
    }
    func handleUIGestureRecognizerAction(_ r: UIPinchGestureRecognizer, context: Context) { onChange(r) }
}

/// Lets the card's own pan and pinch run at once.
private final class TogetherDelegate: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(_ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer) -> Bool {
        (a is UIPanGestureRecognizer && b is UIPinchGestureRecognizer)
            || (a is UIPinchGestureRecognizer && b is UIPanGestureRecognizer)
    }
}
