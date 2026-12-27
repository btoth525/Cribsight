import Foundation

/// The household's own cameras, baked in at build time so the app needs no setup.
///
/// The values come from an xcconfig that lives outside this (public) repo and reach the app through
/// Info.plist. Without it every value is empty, `current` is nil and the app behaves like a normal
/// install: onboarding, pick your cameras.
struct HouseSetup {
    /// 1 = cameras + stacked view. 2 = night schedule back on. 3 = baby on the bottom
    /// (see `AppConfig.applyHouseSetup`).
    static let version = 3

    let host: String
    /// Optional: with both set even a brand-new device opens straight to the cameras.
    let username: String
    let password: String
    let babyStream: String
    let babyName: String
    /// The baby camera's name on the Owlet bridge (room sensors, sound machine).
    let babyBridge: String
    let kidStream: String
    let kidName: String

    static let current: HouseSetup? = {
        func value(_ key: String) -> String {
            ((Bundle.main.object(forInfoDictionaryKey: key) as? String) ?? "")
                .trimmingCharacters(in: .whitespaces)
        }
        var host = value("CribHost"), username = value("CribUser"), password = value("CribPass")
        #if DEBUG
        // Aim a test run at a stand-in server.
        if let test = testHost { host = test; username = "test"; password = "test" }
        #endif
        let setup = HouseSetup(host: host, username: username, password: password,
                               babyStream: value("CribBabyStream"), babyName: value("CribBabyName"),
                               babyBridge: value("CribBabyBridge"),
                               kidStream: value("CribKidStream"), kidName: value("CribKidName"))
        return setup.host.isEmpty || setup.babyStream.isEmpty || setup.kidStream.isEmpty ? nil : setup
    }()

    #if DEBUG
    static let testHost = UserDefaults.standard.string(forKey: "cribTestHost")   // -cribTestHost <host>
    /// -cribTestDrop <seconds>: the baby's picture "freezes" that long after connecting.
    static let testDrop: TimeInterval? = {
        let value = UserDefaults.standard.double(forKey: "cribTestDrop")
        return value > 0 ? value : nil
    }()
    /// -cribTestLoud <seconds>: the baby's room is "loud" for 5 s, that long after the app opens.
    static let testLoud: TimeInterval? = {
        let value = UserDefaults.standard.double(forKey: "cribTestLoud")
        return value > 0 ? value : nil
    }()
    #endif

    var hasLogin: Bool { !username.isEmpty && !password.isEmpty }

    /// The two cameras, top to bottom: the baby is on the bottom.
    func cameras() -> [CameraSettings] {
        var baby = CameraSettings.blank()
        baby.displayName = babyName
        baby.streamName = babyStream
        baby.bridgeCamera = babyBridge.isEmpty ? nil : babyBridge
        baby.showsSock = true
        baby.hudFields = [.heartRate, .oxygen, .sleep, .battery, .roomTemp, .humidity]

        var kid = CameraSettings.blank()
        kid.displayName = kidName
        kid.streamName = kidStream
        kid.isFisheye = true
        // Measured on a real frame of this ceiling camera (same numbers as ApexSight).
        kid.dewarp.centerX = 0.4965
        kid.dewarp.centerY = 0.5095
        kid.dewarp.radius = 0.4675
        kid.dewarp.lensFOVDegrees = 190
        kid.dewarp.defaultOrientation = ViewPreset.house[0].orientation
        kid.presets = ViewPreset.house
        return [kid, baby]
    }

    /// A view that still has the baby stacked above the other camera is turned over. How each
    /// camera is aimed, and any other arrangement, is left alone.
    func putBabyOnBottom(in settings: inout AppSettings) {
        guard let baby = settings.cameras.first(where: { $0.streamName == babyStream })?.id,
              let kid = settings.cameras.first(where: { $0.streamName == kidStream })?.id else { return }
        for i in settings.layouts.indices {
            let slots = settings.layouts[i].slots
            guard slots.count == 2, slots[0].cameraID == baby, slots[1].cameraID == kid,
                  slots[0].y + slots[0].height <= slots[1].y + 0.02 else { continue }
            var top = slots[1], bottom = slots[0]
            top.y = 0
            bottom.y = 1 - bottom.height
            settings.layouts[i].slots = [top, bottom]
        }
        if let b = settings.cameras.firstIndex(where: { $0.id == baby }),
           let k = settings.cameras.firstIndex(where: { $0.id == kid }), b < k {
            settings.cameras.swapAt(b, k)
        }
    }

    /// Put the preset into `settings`. Everything unrelated (night mode, alerts…) is kept.
    func apply(to settings: inout AppSettings) {
        settings.connection.mode = .frigate
        settings.connection.host = host
        settings.connection.useTLS = false
        settings.connection.frigatePort = 8971
        if hasLogin { settings.connection.username = username }
        settings.owlet = OwletBridgeSettings()
        settings.owlet.host = host
        settings.cameras = cameras()
        let layout = PaneLayout.rows(cameraIDs: settings.cameras.map { $0.id })
        settings.layouts = [layout]
        settings.activeLayoutID = layout.id
        settings.nightMode.trigger = .scheduled
        settings.hasCompletedOnboarding = true
        settings.hasSeenTour = true
        settings.houseVersion = Self.version
    }
}
