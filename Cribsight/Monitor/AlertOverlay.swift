import SwiftUI

/// Transient glass toast shown at the top of the monitor (cry alerts, snapshot
/// results, lock hints).
struct ToastView: View {
    let message: String

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "bell.badge.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.accentWarm)
            Text(message)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.textPrimary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .glassCard(cornerRadius: 22)
        .shadow(color: .black.opacity(0.3), radius: 12, y: 6)
    }
}

/// Stays until the camera is back. The button quiets the alarm, not the message.
struct LostBanner: View {
    let lost: [MonitorViewModel.LostCamera]
    let silenced: Bool
    var onSilence: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill").font(.title2)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(lost) { camera in
                    Text("\(camera.name): \(camera.problem)").font(.headline)
                    Text("Since \(camera.since.formatted(date: .omitted, time: .shortened)). Still trying.").font(.subheadline)
                }
            }
            if !silenced {
                Button(action: onSilence) {
                    Text("Silence").font(.headline)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .background(Color.black.opacity(0.35), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .foregroundStyle(.white)
        .padding(14)
        .background(Color(red: 0.72, green: 0.12, blue: 0.12), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}
