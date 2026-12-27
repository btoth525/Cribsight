import SwiftUI

/// In fullscreen, a camera that isn't on screen: its name, the baby's numbers if it has them, and
/// anything wrong. Tapping it goes back to both cameras.
struct OtherCameraPill: View {
    @ObservedObject var pane: PaneViewModel
    var service: VitalsService?
    var widget: VitalsWidgetModel?
    var onTap: () -> Void

    private var problem: String? {
        if pane.cryActive { return "Sound detected" }
        return pane.trouble?.text
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                Image(systemName: problem == nil ? "video.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(problem == nil ? Theme.live : Theme.warn)
                Text(pane.camera.displayName).foregroundStyle(Theme.textPrimary)
                if let problem { Text(problem).foregroundStyle(Theme.warn) }
                if pane.camera.showsSock, let service, let widget {
                    OtherVitals(service: service, widget: widget, camera: pane.camera)
                }
            }
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassPill()
        .overlay { if problem != nil { Capsule().strokeBorder(Theme.warn, lineWidth: 2) } }
        .accessibilityHint("Shows both cameras")
    }
}

private struct OtherVitals: View {
    @ObservedObject var service: VitalsService
    @ObservedObject var widget: VitalsWidgetModel
    let camera: CameraSettings

    var body: some View {
        // The floating card already shows them.
        if !widget.floating, let v = service.vitals(for: camera), v.sockActive {
            if let hr = v.heartRate {
                Label("\(hr)", systemImage: "heart.fill").foregroundStyle(VitalsField.heartRate.color(from: v))
            }
            if let o2 = v.oxygen {
                Label("\(o2)%", systemImage: "lungs.fill").foregroundStyle(VitalsField.oxygen.color(from: v))
            }
        }
    }
}
