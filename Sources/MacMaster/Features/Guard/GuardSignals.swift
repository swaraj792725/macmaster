import Foundation
import CoreAudio
import CoreGraphics
import IOKit.pwr_mgt

/// "Is this app busy with something the user is watching or listening to?" Blocking; call off the main thread.
enum GuardSignals {
    struct Snapshot: Sendable {
        /// Processes playing or recording audio (music, calls, dictation).
        var audio: Set<pid_t> = []
        /// Processes holding a prevent-display-sleep assertion (video, presentations, calls).
        var keepsDisplayOn: Set<pid_t> = []
        /// Processes owning a window that fills a whole display (full-screen video or game, maybe on another screen).
        var fullScreen: Set<pid_t> = []

        var all: Set<pid_t> { audio.union(keepsDisplayOn).union(fullScreen) }
    }

    static func read() -> Snapshot {
        Snapshot(audio: audioPIDs(), keepsDisplayOn: displayAssertionPIDs(), fullScreen: fullScreenPIDs())
    }

    /// CoreAudio process objects (macOS 14+): one per process that has touched audio, with running flags.
    static func audioPIDs() -> Set<pid_t> {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }

        func value(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
            var a = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                               mElement: kAudioObjectPropertyElementMain)
            var v: UInt32 = 0
            var s = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(object, &a, 0, nil, &s, &v) == noErr ? v : nil
        }
        var out: Set<pid_t> = []
        for object in ids {
            guard let pid = value(object, kAudioProcessPropertyPID) else { continue }
            if (value(object, kAudioProcessPropertyIsRunningOutput) ?? 0) != 0
                || (value(object, kAudioProcessPropertyIsRunningInput) ?? 0) != 0 { out.insert(pid_t(pid)) }
        }
        return out
    }

    /// Power assertions that keep the display awake. System-sleep assertions are too common (every Electron
    /// app, every download) to say anything about what the user is doing.
    static func displayAssertionPIDs() -> Set<pid_t> {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
              let byPID = raw?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [] }
        let types: Set<String> = ["PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion", "PreventDisplaySleep"]
        var out: Set<pid_t> = []
        for (pid, list) in byPID where list.contains(where: { types.contains($0["AssertType"] as? String ?? "") }) {
            out.insert(pid.int32Value)
        }
        return out
    }

    /// Windows on screen whose frame is exactly a display's frame (native full screen; menu bar and Dock hidden).
    static func fullScreenPIDs() -> Set<pid_t> {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &displays, &count)
        let frames = displays.prefix(Int(count)).map { CGDisplayBounds($0) }
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        var out: Set<pid_t> = []
        for w in windows {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.5,
                  let pid = w[kCGWindowOwnerPID as String] as? Int32,
                  let dict = w[kCGWindowBounds as String] as? NSDictionary,
                  let b = CGRect(dictionaryRepresentation: dict as CFDictionary) else { continue }
            if frames.contains(where: { abs($0.width - b.width) < 1.5 && abs($0.height - b.height) < 1.5
                                        && abs($0.minX - b.minX) < 1.5 && abs($0.minY - b.minY) < 1.5 }) { out.insert(pid) }
        }
        return out
    }
}
