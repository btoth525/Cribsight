import Foundation

/// The household's own cameras, baked in at build time so the app needs no setup.
///
/// The values come from an xcconfig that lives outside this (public) repo and reach the app through
/// Info.plist. Without it every value is empty, `current` is nil and the app behaves like a normal
/// install: onboarding, pick your cameras.
struct HouseSetup {
    /// Bump to re-apply the preset (cameras + stacked view) to phones that already have it.
    static let version = 1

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
    #endif

    var hasLogin: Bool { !username.isEmpty && !password.isEmpty }

    /// The two cameras, baby on top.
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
        return [baby, kid]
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
        settings.hasCompletedOnboarding = true
        settings.hasSeenTour = true
        settings.houseVersion = Self.version
    }
}
