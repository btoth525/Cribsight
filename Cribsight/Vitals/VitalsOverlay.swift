import SwiftUI

/// Compact glass HUD of a sock's live vitals, shown under the camera label in
/// Baby Mode. Observes the vitals service directly so polling refreshes only this
/// pill — not the video panes. The user picks which metrics appear (and their
/// order) per camera; tapping opens the history sheet.
struct VitalsOverlay: View {
    @ObservedObject var service: VitalsService
    let camera: CameraSettings
    /// On a big pane the pulse and oxygen are sized to be read from across the room.
    var large = false
    /// Large only: how big, and how much to show.
    var scale: Double = 1
    var detail: Detail = .words
    /// Without the glass behind it.
    var bare = false
    var onTap: () -> Void

    enum Detail {
        /// Pulse and oxygen alone; with sleep, sock and room; and with the last half hour drawn too.
        case numbers, words, trends

        /// What suits a floating card of this size.
        static func fitting(scale: Double, screen: CGSize) -> Detail {
            if scale < 0.6 { return .numbers }
            return scale >= 1.25 && min(screen.width, screen.height) >= 600 ? .trends : .words
        }
    }

    /// Wrap onto a new row after this many metrics so the pill never runs off a tile.
    private let perRow = 3

    private var fields: [VitalsField] { camera.hudFields }

    private func rows(_ fields: [VitalsField]) -> [[VitalsField]] {
        stride(from: 0, to: fields.count, by: perRow).map {
            Array(fields[$0..<min($0 + perRow, fields.count)])
        }
    }

    var body: some View {
        if !fields.isEmpty {
            // A tap gesture, not a Button: a pinch that starts here must not open the history.
            Group {
                VStack(alignment: .leading, spacing: 6 * s) {
                    if let vitals = service.vitals(for: camera) {
                        ForEach(owletAlerts, id: \.self) { alertRow($0) }
                        if let note = sockNote { noteRow(note) }
                        // With the sock off, its readings are only dashes: show the room's instead.
                        let shown = sockNote == nil ? fields : fields.filter { $0.isRoom }
                        if large {
                            bigNumbers(shown, vitals)
                        } else {
                            ForEach(Array(rows(shown).enumerated()), id: \.offset) { _, row in
                                // The biggest size at which every number shows in full.
                                ViewThatFits(in: .horizontal) {
                                    statRow(row, vitals, main: 28).fixedSize()
                                    statRow(row, vitals, main: 21).fixedSize()
                                    statRow(row, vitals, main: 16).fixedSize()
                                    statRow(row, vitals, main: 16)
                                }
                            }
                        }
                    } else {
                        noteRow(service.reachable ? "Waiting for Owlet…" : "Owlet not connected")
                    }
                }
                .padding(.horizontal, large ? 18 * s : 12)
                .padding(.vertical, large ? 12 * s : 8)
                .modifier(CardGlass(on: !bare, corner: large ? 24 * s : 18))
            }
            .contentShape(Rectangle())
            .onTapGesture { onTap() }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
        }
    }

    /// Why there are no heart rate and oxygen numbers, in words (nil while they're coming in).
    private var sockNote: String? {
        guard camera.showsSock || camera.owletSockDSN != nil else { return nil }
        guard let sock = service.sock(for: camera)?.sensors else { return "No sock found" }
        if sock.sockActive { return nil }
        if sock.charging == true { return "Sock charging" + (sock.battery.map { " · \($0)%" } ?? "") }
        if service.readingsStopped { return "No new readings from Owlet" }
        if sock.baseStationOn == false { return "Owlet base is off" }
        return "Sock not reading"
    }

    /// What Owlet itself is warning about. Not on the charger, where "sock off" is no news.
    private var owletAlerts: [String] {
        guard let sock = service.sock(for: camera)?.sensors, sock.charging != true else { return [] }
        return sock.alerts.map { "Owlet: \($0)" } + (sock.alertsPaused ? ["Owlet alerts are paused"] : [])
    }

    private func alertRow(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font((large ? Font.system(size: 20 * s) : .callout).weight(.bold))
            .foregroundStyle(Theme.danger)
    }

    private func noteRow(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "heart.slash").font((large ? Font.system(size: 20 * s) : .caption).weight(.semibold)).foregroundStyle(Theme.warn)
            Text(text).font((large ? Font.system(size: 22 * s) : .callout).weight(.semibold)).foregroundStyle(Theme.textPrimary)
        }
    }

    private var s: CGFloat { large ? scale : 1 }

    // MARK: Big pane

    /// Pulse and oxygen to read from across the room, each with its name, then the rest in words.
    @ViewBuilder
    private func bigNumbers(_ shown: [VitalsField], _ vitals: Vitals) -> some View {
        let main = shown.filter { $0 == .heartRate || $0 == .oxygen }
        let rest = shown.filter { !main.contains($0) }
        if !main.isEmpty {
            HStack(alignment: .top, spacing: 28 * s) {
                ForEach(main) { field in
                    VStack(alignment: .leading, spacing: 4 * s) {
                        bigStat(field, vitals)
                        if detail == .trends { trend(field) }
                    }
                }
            }
        }
        // With no pulse or oxygen to show, the room's readings are all there is.
        if detail != .numbers || main.isEmpty { wordedGrid(rest, vitals) }
    }

    private func wordedGrid(_ rest: [VitalsField], _ vitals: Vitals) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 20 * s, verticalSpacing: 6 * s) {
            ForEach(Array(stride(from: 0, to: rest.count, by: 2)), id: \.self) { i in
                GridRow {
                    worded(rest[i], vitals)
                    if i + 1 < rest.count { worded(rest[i + 1], vitals) }
                }
            }
        }
    }

    /// The last half hour of readings, with the lowest and highest in words.
    private func trend(_ field: VitalsField) -> some View {
        let dsn = service.sock(for: camera)?.dsn
        let points: [Sparkline.Point] = service.history.map { sample in
            let v = sample.snapshot.device(dsn: dsn)?.sensors
            return .init(date: sample.date, value: (field == .heartRate ? v?.heartRate : v?.oxygen).map(Double.init))
        }
        let values = points.compactMap(\.value)
        let minutes = Int((points.last?.date.timeIntervalSince(points.first?.date ?? Date()) ?? 0) / 60)
        return VStack(alignment: .leading, spacing: 3 * s) {
            Sparkline(points: points, color: field == .heartRate ? Theme.accentWarm : Theme.accent)
                .frame(width: 150 * s, height: 40 * s)
            if let lo = values.min(), let hi = values.max() {
                Text((lo == hi ? "\(Int(lo))" : "\(Int(lo)) to \(Int(hi))") + (minutes < 1 ? " so far" : " in \(minutes) min"))
                    .font(.system(size: 12 * s).monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private func bigStat(_ field: VitalsField, _ vitals: Vitals) -> some View {
        let color = field.color(from: vitals)
        let odd = color == Theme.warn || color == Theme.danger
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7 * s) {
                if field == .heartRate && !odd {
                    BeatingHeart(bpm: vitals.heartRate, color: color).frame(width: 20 * s, height: 20 * s)
                } else {
                    Image(systemName: odd ? "exclamationmark.triangle.fill" : field.icon)
                }
                Text(field.label)
            }
            .font(.system(size: 17 * s, weight: .semibold))
            .foregroundStyle(color)
            HStack(alignment: .firstTextBaseline, spacing: 4 * s) {
                Text(field.value(from: vitals) ?? "—")
                    .font(.system(size: 68 * s, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(odd ? color : Theme.textPrimary)
                Text(field.unit).font(.system(size: 20 * s, weight: .semibold)).foregroundStyle(Theme.textSecondary)
            }
        }
        .lineLimit(1)
        .fixedSize()
    }

    private func worded(_ field: VitalsField, _ vitals: Vitals) -> some View {
        let value = field.value(from: vitals)
        let text: String = switch field {
        case .sleep: vitals.sleepLabel ?? "Sleep —"
        case .battery: "Sock " + (value.map { $0 + "%" } ?? "—")
        case .roomTemp: "Room " + (value.map { $0 + "°" } ?? "—")
        default: field.label + " " + (value.map { $0 + field.unit } ?? "—")
        }
        return Label {
            Text(text).foregroundStyle(Theme.textPrimary)
        } icon: {
            Image(systemName: icon(field, vitals)).foregroundStyle(field.color(from: vitals))
        }
        .font(.system(size: 20 * s, weight: .semibold).monospacedDigit())
        .lineLimit(1)
        .fixedSize()
    }

    // MARK: Small pane

    private func statRow(_ row: [VitalsField], _ vitals: Vitals, main: CGFloat) -> some View {
        HStack(spacing: 10) {
            ForEach(row) { stat($0, vitals, main: main) }
        }
    }

    private func stat(_ field: VitalsField, _ vitals: Vitals, main: CGFloat) -> some View {
        let big = field == .heartRate || field == .oxygen
        let color = field.color(from: vitals)
        // Out of the usual range, the number itself changes colour, with a sign beside it.
        let odd = color == Theme.warn || color == Theme.danger
        return HStack(spacing: big ? 5 : 4) {
            Image(systemName: odd && field != .battery ? "exclamationmark.triangle.fill" : icon(field, vitals))
                .font((big ? Font.callout : .caption).weight(.semibold))
                .foregroundStyle(color)
            Text(field.value(from: vitals) ?? "—")
                .font((big ? Font.system(size: main, design: .rounded) : .callout).weight(big ? .bold : .semibold).monospacedDigit())
                .foregroundStyle(odd ? color : Theme.textPrimary)
            if !field.unit.isEmpty {
                Text(field.unit).font(.caption2).foregroundStyle(Theme.textTertiary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }

    private func icon(_ field: VitalsField, _ vitals: Vitals) -> String {
        guard field == .battery, let b = vitals.battery else { return field.icon }
        if vitals.charging == true { return "battery.100.bolt" }
        switch b {
        case 0..<13: return "battery.0"
        case 13..<38: return "battery.25"
        case 38..<63: return "battery.50"
        case 63..<88: return "battery.75"
        default: return "battery.100"
        }
    }
}

private struct CardGlass: ViewModifier {
    let on: Bool
    let corner: CGFloat

    func body(content: Content) -> some View {
        if on { content.glassCard(cornerRadius: corner) } else { content }
    }
}

extension VitalsField {
    /// Read by the camera, not the sock.
    var isRoom: Bool { [.roomTemp, .humidity, .noise].contains(self) }

    /// Display-only color cue (NOT a medical alert — the Owlet app/base do the real
    /// alerting). Green = nominal, amber = watch, red = out of the typical range.
    func color(from v: Vitals) -> Color {
        switch self {
        case .heartRate:
            guard let hr = v.heartRate else { return Theme.textTertiary }
            switch hr {
            case 80...180: return Theme.live
            case 60..<80, 181...210: return Theme.warn
            default: return Theme.danger
            }
        case .oxygen, .oxygenAvg:
            guard let o2 = (self == .oxygen ? v.oxygen : v.oxygenAvg) else { return Theme.textTertiary }
            switch o2 {
            case 95...100: return Theme.live
            case 90..<95: return Theme.warn
            default: return Theme.danger
            }
        case .battery:
            guard let b = v.battery else { return Theme.textTertiary }
            return b <= 15 ? Theme.danger : (b <= 30 ? Theme.warn : Theme.textSecondary)
        case .sleep:
            return v.sleepShort == nil ? Theme.textTertiary : Theme.accent
        default:
            return value(from: v) == nil ? Theme.textTertiary : Theme.textSecondary
        }
    }
}

/// A scrollable detail + history sheet for one sock: current values and simple
/// HR / SpO₂ sparklines over the rolling sample window.
struct VitalsHistoryView: View {
    @ObservedObject var service: VitalsService
    let dsn: String
    let title: String
    @Environment(\.dismiss) private var dismiss

    private var device: VitalsDevice? { service.device(dsn: dsn) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    if let v = device?.sensors {
                        if !v.sockActive {
                            Text("No reading right now.").font(.headline).foregroundStyle(Theme.warn)
                        }
                        currentGrid(v)
                    } else {
                        Text("Sock isn't reporting right now (it may be charging or off-foot).")
                            .font(.subheadline).foregroundStyle(Theme.textSecondary)
                            .multilineTextAlignment(.center).padding(.top, 30)
                    }
                    chartCard("Heart rate", unit: "bpm", color: Theme.accentWarm) { $0.heartRate.map(Double.init) }
                    chartCard("Oxygen", unit: "%", color: Theme.accent) { $0.oxygen.map(Double.init) }
                }
                .padding(20)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.canvas.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
    }

    private func currentGrid(_ v: Vitals) -> some View {
        let cols = [GridItem(.flexible()), GridItem(.flexible())]
        return LazyVGrid(columns: cols, spacing: 12) {
            metric("Heart rate", v.heartRate.map { "\($0) bpm" }, "heart.fill")
            metric("Oxygen", v.oxygen.map { "\($0)%" }, "lungs.fill")
            metric("Sleep", v.sleepLabel, "moon.zzz.fill")
            metric("Skin temp", v.skinTemp.map { String(format: "%.0f°F", $0) }, "thermometer.medium")
            metric("Battery", v.battery.map { "\($0)%" }, "battery.100")
            metric("Signal", v.signalStrength.map { "\($0)" }, "antenna.radiowaves.left.and.right")
        }
    }

    private func metric(_ title: String, _ value: String?, _ icon: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(Theme.accent).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption).foregroundStyle(Theme.textTertiary)
                Text(value ?? "—").font(.headline).foregroundStyle(Theme.textPrimary)
            }
            Spacer()
        }
        .padding(12)
        .glassCard(cornerRadius: 16)
    }

    private func chartCard(_ title: String, unit: String, color: Color,
                           _ pick: @escaping (Vitals) -> Double?) -> some View {
        let points: [Sparkline.Point] = service.history.map { sample in
            .init(date: sample.date, value: sample.snapshot.device(dsn: dsn).flatMap { pick($0.sensors) })
        }
        let now = device.flatMap { pick($0.sensors) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.headline).foregroundStyle(Theme.textPrimary)
                Spacer()
                // Only what's being read now; the last known number would look current.
                Text(now.map { "\(Int($0)) \(unit)" } ?? "—").font(.subheadline.monospacedDigit())
                    .foregroundStyle(color)
            }
            Sparkline(points: points, color: color)
                .frame(height: 64)
            Text("Since \((points.first?.date ?? Date()).formatted(date: .omitted, time: .shortened)). Gaps are times without a reading.")
                .font(.caption).foregroundStyle(Theme.textTertiary)
        }
        .padding(14)
        .glassCard()
    }
}

/// Minimal line chart over time (no external dependency). The line breaks where nothing was read.
struct Sparkline: View {
    struct Point {
        let date: Date
        let value: Double?
    }

    let points: [Point]
    let color: Color
    /// Two readings further apart than this aren't joined.
    private let gap: TimeInterval = 20

    var body: some View {
        GeometryReader { geo in
            let values = points.compactMap(\.value)
            if values.count < 2 {
                Text("Collecting…")
                    .font(.caption).foregroundStyle(Theme.textTertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let least = values.min() ?? 0
                let most = values.max() ?? 1
                let span = max(most - least, 4)
                let lo = least - (span - (most - least)) / 2       // a steady reading runs through the middle
                let start = points.first?.date ?? Date()
                let length = max((points.last?.date ?? start).timeIntervalSince(start), 1)
                Path { p in
                    var last: Date?
                    for point in points {
                        guard let v = point.value else { last = nil; continue }
                        let at = CGPoint(x: geo.size.width * point.date.timeIntervalSince(start) / length,
                                         y: geo.size.height * (1 - (v - lo) / span))
                        if let last, point.date.timeIntervalSince(last) < gap { p.addLine(to: at) } else { p.move(to: at) }
                        last = point.date
                    }
                }
                .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
        }
    }
}
