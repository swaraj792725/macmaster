import Foundation
import IOKit
import IOKit.hid

/// Tells when a mouse is connected, by cable, dongle or Bluetooth. Needs no permission: it only watches the device list.
final class MouseDevices {
    private var port: IONotificationPortRef?
    private var iterator: io_iterator_t = 0
    private let connected: ([String]) -> Void

    /// `connected` runs on the main queue with the names of the new mice. Mice already there at `start` are returned, not reported.
    init(connected: @escaping ([String]) -> Void) { self.connected = connected }

    @discardableResult
    func start() -> [String] {
        guard port == nil, let p = IONotificationPortCreate(kIOMainPortDefault) else { return [] }
        port = p
        IONotificationPortSetDispatchQueue(p, .main)
        let match = IOServiceMatching(kIOHIDDeviceKey) as NSMutableDictionary
        match[kIOHIDDeviceUsagePageKey] = kHIDPage_GenericDesktop
        match[kIOHIDDeviceUsageKey] = kHIDUsage_GD_Mouse
        let me = Unmanaged.passUnretained(self).toOpaque()
        IOServiceAddMatchingNotification(p, kIOFirstMatchNotification, match, { ref, it in
            guard let ref else { return }
            let d = Unmanaged<MouseDevices>.fromOpaque(ref).takeUnretainedValue()
            let names = MouseDevices.drain(it)
            if !names.isEmpty { d.connected(names) }
        }, me, &iterator)
        return Self.drain(iterator)     // also arms the notification
    }

    func stop() {
        if iterator != 0 { IOObjectRelease(iterator); iterator = 0 }
        if let p = port { IONotificationPortDestroy(p); port = nil }
    }

    deinit { stop() }

    private static func drain(_ it: io_iterator_t) -> [String] {
        var names: [String] = []
        while case let s = IOIteratorNext(it), s != 0 {
            names.append(IORegistryEntryCreateCFProperty(s, kIOHIDProductKey as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String ?? "Mouse")
            IOObjectRelease(s)
        }
        return names
    }
}
