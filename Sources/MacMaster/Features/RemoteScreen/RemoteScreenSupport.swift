import SwiftUI
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Darwin

/// LAN addresses, QR codes and the on-screen border for Remote Screen.
enum RemoteScreenSupport {
    struct LANAddress: Identifiable { let name: String; let ip: String; var id: String { name + ip } }

    /// This Mac's private IPv4 addresses (Wi-Fi, Ethernet, ...). Public addresses are never listed.
    static func lanAddresses() -> [LANAddress] {
        var out: [LANAddress] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            let fl = Int32(cur.pointee.ifa_flags)
            guard let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  fl & IFF_UP != 0, fl & IFF_LOOPBACK == 0 else { continue }
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: buf)
            let parts = ip.split(separator: ".").compactMap { UInt8($0) }
            if Net.isPrivateV4(parts) { out.append(LANAddress(name: String(cString: cur.pointee.ifa_name), ip: ip)) }
        }
        return out
    }

    static func qr(_ text: String, size: CGFloat = 132) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        guard let img = f.outputImage else { return nil }
        let k = max(1, (size / img.extent.width).rounded(.down))
        let scaled = img.transformed(by: CGAffineTransform(scaleX: k, y: k))
        guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    struct DisplayInfo: Identifiable { let id: Int; let name: String }

    static func displays() -> [DisplayInfo] {
        NSScreen.screens.compactMap { s in
            guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return DisplayInfo(id: n.intValue, name: s.localizedName)
        }
    }

    static func resolvedDisplayID(_ pref: Int) -> CGDirectDisplayID {
        let ids = displays().map(\.id)
        if pref != 0, ids.contains(pref) { return CGDirectDisplayID(pref) }
        return CGMainDisplayID()
    }
}

/// Thin red frame around the shared display. Click-through; excluded from the capture.
@MainActor
final class RemoteScreenBorder {
    private var window: NSWindow?

    var windowNumbers: [CGWindowID] { window.map { [CGWindowID($0.windowNumber)] } ?? [] }

    func show(displayID: CGDirectDisplayID) {
        hide()
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }) else { return }
        let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false; w.backgroundColor = .clear; w.hasShadow = false
        w.ignoresMouseEvents = true
        w.level = .statusBar
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        w.isReleasedWhenClosed = false
        let v = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        v.wantsLayer = true
        v.layer?.borderWidth = 3
        v.layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.9).cgColor
        w.contentView = v
        w.orderFrontRegardless()
        window = w
    }

    func hide() {
        window?.orderOut(nil)
        window = nil
    }
}
