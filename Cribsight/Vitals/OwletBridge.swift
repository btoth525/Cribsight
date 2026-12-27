import Foundation
import Combine

/// Connection to the Owlet → RTSP bridge's sensor API (separate from Frigate).
/// The bridge serves live sock + room vitals at `GET http://host:port/api/vitals`.
struct OwletBridgeSettings: Codable, Equatable {
    // Pre-set for this nursery's bridge so it works out of the box; all editable
    // in Settings → Owlet bridge.
    var enabled: Bool = true
    var host: String = "192.168.1.204"
    /// REST API port (/api/vitals, /api/talk, /api/sounds…). Direct, not remapped.
    var vitalsPort: Int = 8088
    /// go2rtc control/WHEP port for direct video. The bridge's Docker maps host
    /// 1985 → container 1984, so the reachable port is 1985.
    var controlPort: Int = 1985

    var hostTrimmed: String { host.trimmingCharacters(in: .whitespaces) }
    var isComplete: Bool { enabled && !hostTrimmed.isEmpty }
    var vitalsURL: String { "http://\(hostTrimmed):\(vitalsPort)/api/vitals" }
}

/// Sensor values for one device (sock or cam). Every field is optional — the sock
/// reports null while charging / off-foot. Parsed with lenient coercion.
struct Vitals: Equatable {
    // Sock
    var heartRate: Int?        // bpm
    var oxygen: Int?           // SpO2 %
    var oxygenAvg: Int?        // SpO2 % (10-min avg)
    var skinTemp: Double?      // °F (bridge default)
    var sleepCode: Int?        // 1=awake, 8=light, 15=deep, 0=unknown
    var movement: Int?
    var battery: Int?          // %
    var batteryMinutes: Int?
    var signalStrength: Int?   // Owlet's own scale, higher is better
    var baseStationOn: Bool?
    var charging: Bool?
    // Room / camera
    var roomTemp: Double?       // °F
    var humidity: Double?       // % RH
    var noise: Double?          // dB
    var brightness: Double?     // lux
    var motion: Bool?
    var sound: Bool?
    var wifiRSSI: Int?          // dBm

    /// Alerts Owlet itself is raising right now, in words. Nothing here is judged by this app.
    var alerts: [String] = []
    var alertsPaused = false

    var sockActive: Bool { heartRate != nil || oxygen != nil }

    /// Everything read from the baby, removed: for a sock on its charger or one that went quiet.
    func withoutReadings() -> Vitals {
        var v = self
        v.heartRate = nil; v.oxygen = nil; v.oxygenAvg = nil
        v.skinTemp = nil; v.sleepCode = nil; v.movement = nil
        return v
    }

    private static let alertNames: [(key: String, text: String)] = [
        ("LOW_OX_ALRT", "Low oxygen"), ("LOW_HR_ALRT", "Low heart rate"), ("HIGH_HR_ALRT", "High heart rate"),
        ("HIGH_OX_ALRT", "High oxygen"), ("SOCK_DISCON_ALRT", "Sock disconnected"), ("SOCK_OFF", "Sock off"),
        ("LOST_POWER_ALRT", "Base lost power"), ("LOW_BATT_ALRT", "Sock battery low")
    ]

    mutating func readAlerts(raw: [String: Any], sensors: [String: Any]) {
        alerts = Self.alertNames.filter { Coerce.bool(raw[$0.key]) == true }.map { $0.text }
        alertsPaused = Coerce.bool(sensors["alerts_paused"]) == true
    }

    var sleepLabel: String? {
        switch sleepCode {
        case 1: return "Awake"
        case 8: return "Light sleep"
        case 15: return "Deep sleep"
        default: return nil
        }
    }

    /// Short form for the compact HUD ("Awake" / "Light" / "Deep").
    var sleepShort: String? {
        switch sleepCode {
        case 1: return "Awake"
        case 8: return "Light"
        case 15: return "Deep"
        default: return nil
        }
    }

    /// Overlay room/camera sensors (temp, humidity, noise, brightness…) from the
    /// bridge cam device onto these sock vitals, so one HUD can show both the baby's
    /// vitals and the nursery's environment.
    func merging(room: Vitals?) -> Vitals {
        guard let room else { return self }
        var v = self
        v.roomTemp   = room.roomTemp ?? v.roomTemp
        v.humidity   = room.humidity ?? v.humidity
        v.noise      = room.noise ?? v.noise
        v.brightness = room.brightness ?? v.brightness
        v.motion     = room.motion ?? v.motion
        v.sound      = room.sound ?? v.sound
        v.wifiRSSI   = room.wifiRSSI ?? v.wifiRSSI
        return v
    }

    init() {}

    init(sensors d: [String: Any]) {
        // 0 and 255 are Owlet's "nothing", not readings.
        heartRate      = Coerce.int(d["heart_rate"]).flatMap { $0 > 0 && $0 < 255 ? $0 : nil }
        oxygen         = Coerce.int(d["oxygen"]).flatMap { (1...100).contains($0) ? $0 : nil }
        oxygenAvg      = Coerce.int(d["oxygen_avg"]).flatMap { (1...100).contains($0) ? $0 : nil }
        skinTemp       = Coerce.double(d["skin_temperature"])
        sleepCode      = Coerce.int(d["sleep_state"])
        movement       = Coerce.int(d["movement"])
        battery        = Coerce.int(d["battery"])
        batteryMinutes = Coerce.int(d["battery_minutes"])
        signalStrength = Coerce.int(d["signal_strength"])
        baseStationOn  = Coerce.bool(d["base_station_on"])
        charging       = Coerce.bool(d["charging"])
        roomTemp       = Coerce.double(d["temperature"])
        humidity       = Coerce.double(d["humidity"])
        noise          = Coerce.double(d["noise"])
        brightness     = Coerce.double(d["brightness"])
        motion         = Coerce.bool(d["motion"])
        sound          = Coerce.bool(d["sound"])
        wifiRSSI       = Coerce.int(d["wifi_rssi"])
        if charging == true { self = withoutReadings() }
    }
}

/// One device from `/api/vitals` (`kind` is "sock", "cam", or "device").
struct VitalsDevice: Equatable, Identifiable {
    var id: String { dsn }
    let dsn: String
    let name: String
    let kind: String
    let model: String?
    let sensors: Vitals

    var isSock: Bool { kind == "sock" }
    var isCamera: Bool { kind == "cam" }
}

/// A full `/api/vitals` response: all paired devices at one moment.
struct VitalsSnapshot: Equatable {
    let devices: [VitalsDevice]

    var socks: [VitalsDevice] { devices.filter { $0.isSock } }
    var cameras: [VitalsDevice] { devices.filter { $0.isCamera } }

    func device(dsn: String?) -> VitalsDevice? {
        guard let dsn else { return nil }
        return devices.first { $0.dsn == dsn }
    }

    init(devices: [VitalsDevice]) { self.devices = devices }

    func withoutReadings() -> VitalsSnapshot {
        VitalsSnapshot(devices: devices.map {
            VitalsDevice(dsn: $0.dsn, name: $0.name, kind: $0.kind, model: $0.model, sensors: $0.sensors.withoutReadings())
        })
    }

    init(json: [String: Any]) {
        let raw = (json["devices"] as? [[String: Any]]) ?? []
        devices = raw.map { d in
            let sensorDict = (d["sensors"] as? [String: Any]) ?? [:]
            var sensors = Vitals(sensors: sensorDict)
            sensors.readAlerts(raw: (d["raw_props"] as? [String: Any]) ?? [:], sensors: sensorDict)
            return VitalsDevice(
                dsn: (d["dsn"] as? String) ?? (d["name"] as? String) ?? UUID().uuidString,
                name: (d["name"] as? String) ?? "device",
                kind: VitalsSnapshot.normalizedKind(d["kind"] as? String,
                                                    model: d["model"] as? String,
                                                    sensors: sensorDict),
                model: d["model"] as? String,
                sensors: sensors
            )
        }
    }

    /// The bridge labels the sock `kind:"device"` (model e.g. "SS3-Sleep"), so
    /// normalize to "sock"/"cam"/"device" using the reported kind, model, and which
    /// sensors are present.
    static func normalizedKind(_ kind: String?, model: String?, sensors: [String: Any]) -> String {
        if kind == "cam" { return "cam" }
        if kind == "sock" { return "sock" }
        if sensors.keys.contains("heart_rate")
            || sensors.keys.contains("oxygen")
            || sensors.keys.contains("sleep_state") { return "sock" }
        let m = (model ?? "").lowercased()
        if m.contains("sleep") || m.contains("sock") { return "sock" }
        return kind ?? "device"
    }
}

/// Lenient value coercion (the bridge may send Int / Double / String / 0-1).
enum Coerce {
    static func int(_ v: Any?) -> Int? {
        switch v {
        case let n as Int: return n
        case let d as Double: return d.isFinite ? Int(d.rounded()) : nil
        case let n as NSNumber: return n.intValue
        case let s as String:
            if let i = Int(s) { return i }
            if let d = Double(s), d.isFinite { return Int(d.rounded()) }
            return nil
        default: return nil
        }
    }
    static func double(_ v: Any?) -> Double? {
        switch v {
        case let d as Double: return d.isFinite ? d : nil
        case let n as Int: return Double(n)
        case let n as NSNumber: return n.doubleValue.isFinite ? n.doubleValue : nil
        case let s as String: return Double(s).flatMap { $0.isFinite ? $0 : nil }
        default: return nil
        }
    }
    static func bool(_ v: Any?) -> Bool? {
        switch v {
        case let b as Bool: return b
        case let n as NSNumber: return n.boolValue
        case let n as Int: return n != 0
        case let s as String: return ["true", "1", "on", "yes"].contains(s.lowercased())
        default: return nil
        }
    }
}

/// Notices when the bridge keeps answering with the same old data. It asks Owlet about every 15 s and
/// stamps its answers, and a working sock's raw reading (pulse, movement, signal) never sits still.
struct ReadingFreshness {
    var stampLimit: TimeInterval = 75
    var readingLimit: TimeInterval = 240
    private var stamp: Double?
    private var stampSince = Date()
    private var reading: String?
    private var readingSince = Date()

    mutating func isStopped(json: [String: Any], now: Date) -> Bool {
        let stamp = Coerce.double(json["ts"])
        if stamp != self.stamp { self.stamp = stamp; stampSince = now }
        let reading = ((json["devices"] as? [[String: Any]]) ?? [])
            .compactMap { ($0["raw_props"] as? [String: Any])?["REAL_TIME_VITALS"] as? String }.joined()
        if reading != self.reading { self.reading = reading; readingSince = now }
        return (stamp != nil && now.timeIntervalSince(stampSince) > stampLimit)
            || (!reading.isEmpty && now.timeIntervalSince(readingSince) > readingLimit)
    }
}

/// Polls the Owlet bridge's `/api/vitals` and publishes the latest snapshot plus a
/// short rolling history for the in-app charts. Shared by the monitor; starts and
/// stops with the app lifecycle.
final class VitalsService: ObservableObject {
    @Published private(set) var snapshot: VitalsSnapshot?
    @Published private(set) var reachable = false
    @Published private(set) var history: [Sample] = []
    /// The bridge answers, but its sock data stopped changing: the readings are taken off the screen.
    @Published private(set) var readingsStopped = false

    struct Sample: Equatable {
        let date: Date
        let snapshot: VitalsSnapshot
    }

    private var settings = OwletBridgeSettings()
    private var timer: Timer?
    /// Readings older than this are taken off the screen: an old heart rate must never look live.
    private let staleAfter: TimeInterval = 20
    private var lastGood = Date.distantPast
    private let historyWindow: TimeInterval = 30 * 60
    private var freshness = ReadingFreshness()
    /// Bumped by `stop`, so an answer from before it is ignored.
    private var run = 0
    private var asking = false
    private var askedAt = Date.distantPast

    deinit {
        // Settings uses a throwaway instance as a connection probe; without this
        // its polling timer would outlive it in the main run loop forever.
        timer?.invalidate()
    }

    /// Discovered sock devices (for the per-camera pairing picker in Settings).
    var socks: [VitalsDevice] { snapshot?.socks ?? [] }

    func device(dsn: String?) -> VitalsDevice? { snapshot?.device(dsn: dsn) }

    /// The sock shown on a camera: the one picked in Settings, or the only one in the house.
    func sock(for camera: CameraSettings) -> VitalsDevice? {
        if let dsn = camera.owletSockDSN { return device(dsn: dsn) }
        return camera.showsSock && socks.count == 1 ? socks.first : nil
    }

    /// Merged vitals to display on a camera: the paired sock's HR/O2/sleep merged
    /// with the matching bridge cam's room sensors (temp/humidity/noise). Nil when
    /// there's neither a paired sock nor a matching bridge camera.
    func vitals(for camera: CameraSettings) -> Vitals? {
        let sock = sock(for: camera)?.sensors
        let room = snapshot?.cameras.first { $0.name == camera.bridgeName }?.sensors
        guard sock != nil || room != nil else { return nil }
        return (sock ?? Vitals()).merging(room: room)
    }

    /// Apply current bridge settings and start/stop polling to match.
    func update(settings: OwletBridgeSettings) {
        self.settings = settings
        if settings.isComplete { start() } else { stop(clear: true) }
    }

    func start(interval: TimeInterval = 1) {
        guard settings.isComplete else { return }
        timer?.invalidate()
        dropIfOld()
        poll()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.dropIfOld()
            self?.poll()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop(clear: Bool = false) {
        timer?.invalidate()
        timer = nil
        run += 1
        asking = false
        freshness = ReadingFreshness()
        if clear {
            snapshot = nil
            reachable = false
            history = []
        }
    }

    /// An old heart rate must never look live, whatever the network is doing.
    private func dropIfOld() {
        guard Date().timeIntervalSince(lastGood) > staleAfter else { return }
        if snapshot != nil { snapshot = nil }
    }

    private func poll() {
        let run = self.run
        guard !asking || Date().timeIntervalSince(askedAt) > 7 else { return }   // one question at a time
        guard let url = URL(string: settings.vitalsURL) else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        asking = true
        askedAt = Date()
        URLSession.shared.dataTask(with: req) { [weak self] data, response, _ in
            guard let self = self else { return }
            let ok = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
            let dict = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                guard run == self.run else { return }
                self.asking = false
                let reachable = ok && dict != nil
                if reachable != self.reachable { self.reachable = reachable }
                guard ok, let dict else { self.dropIfOld(); return }
                let now = Date()
                self.lastGood = now
                var snap = VitalsSnapshot(json: dict)
                let stopped = self.freshness.isStopped(json: dict, now: now)
                if stopped != self.readingsStopped { self.readingsStopped = stopped }
                if stopped { snap = snap.withoutReadings() }
                self.snapshot = snap
                guard now.timeIntervalSince(self.history.last?.date ?? .distantPast) >= 3 else { return }
                self.history.append(Sample(date: now, snapshot: snap))
                self.history.removeAll { now.timeIntervalSince($0.date) > self.historyWindow }
            }
        }.resume()
    }
}
