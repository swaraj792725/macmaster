import SwiftUI
import Observation

/// Persisted Remote Screen preferences (`mm.remote.*`). Nothing here ever starts the server.
@Observable
@MainActor
final class RemoteScreenSettings {
    static let shared = RemoteScreenSettings()

    var port: Int { didSet { UserDefaults.standard.set(port, forKey: "mm.remote.port") } }
    var fps: Int { didSet { UserDefaults.standard.set(fps, forKey: "mm.remote.fps") } }
    /// Percent of the display's size in points.
    var scalePercent: Int { didSet { UserDefaults.standard.set(scalePercent, forKey: "mm.remote.scale") } }
    /// 0 = main display.
    var displayID: Int { didSet { UserDefaults.standard.set(displayID, forKey: "mm.remote.display") } }
    var allowControl: Bool {
        didSet { UserDefaults.standard.set(allowControl, forKey: "mm.remote.control"); RemoteScreenManager.shared.controlSettingChanged() }
    }
    var askApproval: Bool { didSet { UserDefaults.standard.set(askApproval, forKey: "mm.remote.ask") } }
    /// Minutes without viewer activity before sharing stops. 0 = never.
    var idleMinutes: Int { didSet { UserDefaults.standard.set(idleMinutes, forKey: "mm.remote.idle") } }
    var showBorder: Bool { didSet { UserDefaults.standard.set(showBorder, forKey: "mm.remote.border") } }

    static let fpsOptions = [5, 10, 20, 30]
    static let scaleOptions = [50, 75, 100]
    static let idleOptions = [5, 15, 30, 60, 0]

    private init() {
        let d = UserDefaults.standard
        func int(_ k: String, _ def: Int) -> Int { d.object(forKey: k) == nil ? def : d.integer(forKey: k) }
        func bool(_ k: String, _ def: Bool) -> Bool { d.object(forKey: k) == nil ? def : d.bool(forKey: k) }
        let p = int("mm.remote.port", 7480)
        port = (1024...65535).contains(p) ? p : 7480
        fps = Self.fpsOptions.contains(int("mm.remote.fps", 10)) ? int("mm.remote.fps", 10) : 10
        scalePercent = Self.scaleOptions.contains(int("mm.remote.scale", 75)) ? int("mm.remote.scale", 75) : 75
        displayID = int("mm.remote.display", 0)
        allowControl = bool("mm.remote.control", false)
        askApproval = bool("mm.remote.ask", true)
        idleMinutes = Self.idleOptions.contains(int("mm.remote.idle", 15)) ? int("mm.remote.idle", 15) : 15
        showBorder = bool("mm.remote.border", true)
    }
}
