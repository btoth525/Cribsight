import SwiftUI

/// A dark bedside screen: the time and the baby's numbers, with both rooms still being listened to.
/// The pictures come back by themselves when a room gets loud (`MonitorViewModel.watchNightstand`).
struct NightstandView: View {
    let service: VitalsService
    let camera: CameraSettings?
    /// One pane per camera being listened to.
    let rooms: [PaneViewModel]
    var wakesOnSound: Bool
    var onTap: () -> Void

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width > geo.size.height
            let clock = min(geo.size.width * (wide ? 0.2 : 0.3), geo.size.height * 0.3)
            TimelineView(.everyMinute) { context in
                VStack(spacing: geo.size.height * 0.035) {
                    Text(context.date, format: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute())
                        .font(.system(size: clock, weight: .thin, design: .rounded).monospacedDigit())
                        .foregroundStyle(Theme.textPrimary.opacity(0.85))
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                    if let camera {
                        VitalsOverlay(service: service, camera: camera, large: true,
                                      scale: min(geo.size.width / 470, geo.size.height / 520, 1.7),
                                      bare: true, onTap: onTap)
                    }
                    HStack(spacing: 22) { ForEach(rooms) { RoomChip(pane: $0) } }
                    Text(wakesOnSound ? "Wakes when it hears a loud sound. Tap for the cameras."
                                      : "Sound alerts are off, so it won't wake by itself. Tap for the cameras.")
                        .font(.footnote)
                        .foregroundStyle(wakesOnSound ? Theme.textTertiary : Theme.warn)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .offset(drift(context.date, reach: min(14, geo.size.width / 60)))        // spares the screen from one still picture all night
                .animation(.easeInOut(duration: 4), value: context.date)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .accessibilityAction(named: "Show the cameras", onTap)
    }

    private func drift(_ date: Date, reach: CGFloat) -> CGSize {
        let minute = Double(Int(date.timeIntervalSince1970 / 60) % 60)
        return CGSize(width: reach * sin(minute * 0.7), height: reach * cos(minute * 0.45))
    }
}

private struct RoomChip: View {
    @ObservedObject var pane: PaneViewModel

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(pane.trouble == nil && pane.connectionState.isLive ? Theme.live : Theme.warn)
                .frame(width: 8, height: 8)
            Text(pane.camera.displayName).foregroundStyle(Theme.textPrimary)
            if let trouble = pane.trouble {
                Text(trouble.text).foregroundStyle(Theme.warn)
            } else if pane.isMuted {
                Text("Muted").foregroundStyle(Theme.warn)
            } else {
                VUMeter(level: min(1, pane.stats.audioLevel * 6))
            }
        }
        .font(.title3.weight(.semibold))
        .lineLimit(1)
        .fixedSize()
    }
}
