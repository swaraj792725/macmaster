import SwiftUI
import AppKit
import Observation

/// Thread-safe flags the server and input queues read without hopping to the main actor.
private final class RemoteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var _control = false
    private var _activity = Date()
    var control: Bool { get { lock.lock(); defer { lock.unlock() }; return _control } set { lock.lock(); _control = newValue; lock.unlock() } }
    var lastActivity: Date { get { lock.lock(); defer { lock.unlock() }; return _activity } set { lock.lock(); _activity = newValue; lock.unlock() } }
}

/// Owns the Remote Screen session: listener, capture, input, PIN, indicators and auto-stop. Never starts by itself.
@Observable
@MainActor
final class RemoteScreenManager {
    static let shared = RemoteScreenManager()

    enum Phase { case stopped, listening, awaiting, viewing }

    private(set) var phase: Phase = .stopped
    private(set) var pin = ""
    private(set) var viewerIP: String?
    private(set) var fps = 0
    private(set) var kbPerSec = 0
    private(set) var latencyMs: Int?
    private(set) var lockedUntil: Date?
    private(set) var port = 7480
    private(set) var addresses: [RemoteScreenSupport.LANAddress] = []
    var notice: String?

    var isRunning: Bool { phase != .stopped }
    var urls: [String] { addresses.map { "http://\($0.ip):\(port)" } }

    private let settings = RemoteScreenSettings.shared
    private let server = RemoteScreenServer()
    private let capture = RemoteScreenCapture()
    private let input = RemoteScreenInput()
    private let border = RemoteScreenBorder()
    private let gate = RemoteGate()
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var statusItem: NSStatusItem?
    @ObservationIgnored private var approvalOpen = false
    @ObservationIgnored private var captureChain: Task<Void, Never>?
    @ObservationIgnored private var wired = false

    private init() {}

    // MARK: Start / stop

    func start() {
        guard phase == .stopped else { return }
        notice = nil
        guard Permissions.isGranted(.screenRecording) else {
            Permissions.request(.screenRecording)
            notice = "Screen Recording is needed to share this screen. Allow MacMaster in System Settings, then press Start again."
            return
        }
        addresses = RemoteScreenSupport.lanAddresses()
        guard !addresses.isEmpty else {
            notice = "No local network address found. Connect to Wi-Fi or Ethernet first."
            return
        }
        wire()
        port = settings.port
        pin = String(format: "%06d", Int.random(in: 0..<1_000_000))
        viewerIP = nil; fps = 0; kbPerSec = 0; latencyMs = nil; lockedUntil = nil
        gate.lastActivity = Date()
        refreshGate()
        input.setDisplay(RemoteScreenSupport.resolvedDisplayID(settings.displayID))
        var cfg = RemoteScreenServer.Config()
        cfg.port = UInt16(settings.port); cfg.pin = pin; cfg.askApproval = settings.askApproval
        let gate = self.gate
        cfg.allowControl = { gate.control }
        server.start(cfg)
        phase = .listening
        installStatusItem()
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func stop(reason: String? = nil) {
        guard phase != .stopped else { return }
        if let reason { notice = reason }
        ticker?.invalidate(); ticker = nil
        cancelApprovalAlert()
        if phase == .viewing { server.kickViewer(reason: reason ?? "Sharing stopped.") }
        server.stop()
        input.releaseAll()
        border.hide()
        stopCapture()
        removeStatusItem()
        phase = .stopped; viewerIP = nil; fps = 0; kbPerSec = 0; latencyMs = nil; lockedUntil = nil
        pin = ""
    }

    /// Called when the Allow control switch changes, including mid-session.
    func controlSettingChanged() {
        refreshGate()
        if phase == .viewing { server.announceControl(gate.control) }
    }

    private func refreshGate() {
        gate.control = settings.allowControl && Permissions.isGranted(.accessibility)
    }

    // MARK: Wiring

    private func wire() {
        guard !wired else { return }
        wired = true
        let gate = self.gate, input = self.input, capture = self.capture
        server.onListenerState = { [weak self] ready, err in
            guard !ready else { return }
            Task { @MainActor in self?.stop(reason: err ?? "The listener stopped.") }
        }
        server.onViewer = { [weak self] ip, active in
            Task { @MainActor in self?.viewerChanged(ip: ip, active: active) }
        }
        server.onActive = { [weak self] on in
            Task { @MainActor in self?.activeChanged(on) }
        }
        server.onRequestApproval = { [weak self] ip, reply in
            Task { @MainActor in self?.askApproval(ip: ip, reply: reply) }
        }
        server.onCancelApproval = { [weak self] in
            Task { @MainActor in self?.cancelApprovalAlert() }
        }
        server.onInput = { m in if gate.control { input.handle(m) } }
        server.onActivity = { gate.lastActivity = Date() }
        server.onLatency = { [weak self] ms in Task { @MainActor in self?.latencyMs = Int(ms.rounded()) } }
        server.onLockout = { [weak self] until in Task { @MainActor in self?.lockedUntil = until } }
        server.onFrameSent = { secs, bytes in capture.noteSend(seconds: secs, bytes: bytes) }
        capture.canSend = { [weak server] in server?.canSendFrame() ?? false }
        capture.onFrame = { [weak server] d in server?.sendFrame(d) }
        capture.onStopped = { [weak self] err in
            Task { @MainActor in
                guard let self, self.phase == .viewing else { return }
                self.notice = "Screen capture stopped" + (err.map { ": \($0)" } ?? ".")
                self.server.kickViewer(reason: "Screen capture stopped.")
            }
        }
    }

    private func viewerChanged(ip: String?, active: Bool) {
        guard phase != .stopped else { return }
        viewerIP = ip
        phase = ip == nil ? .listening : (active ? .viewing : .awaiting)
        if active {
            gate.lastActivity = Date()
            if settings.showBorder { border.show(displayID: RemoteScreenSupport.resolvedDisplayID(settings.displayID)) }
        } else {
            border.hide()
        }
        updateStatusItem()
    }

    private func activeChanged(_ on: Bool) {
        if on {
            refreshGate()
            startCapture()
        } else {
            input.releaseAll()
            stopCapture()
            fps = 0; kbPerSec = 0; latencyMs = nil
        }
    }

    private func startCapture() {
        let id = RemoteScreenSupport.resolvedDisplayID(settings.displayID)
        input.setDisplay(id)
        let fps = settings.fps, scale = Double(settings.scalePercent) / 100
        let excluded = border.windowNumbers
        let prev = captureChain
        captureChain = Task { [capture, weak self] in
            await prev?.value
            do { try await capture.start(displayID: id, fps: fps, scale: scale, excludeWindowNumbers: excluded) }
            catch {
                await MainActor.run {
                    self?.notice = "Could not capture the screen: \(error.localizedDescription)"
                    self?.server.kickViewer(reason: "Could not capture the screen.")
                }
            }
        }
    }

    private func stopCapture() {
        let prev = captureChain
        captureChain = Task { [capture] in
            await prev?.value
            await capture.stop()
        }
    }

    // MARK: Per-second work

    private func tick() {
        guard phase != .stopped else { return }
        let c = server.takeCounters()
        fps = c.frames; kbPerSec = c.bytes / 1024
        refreshGate()
        if let u = lockedUntil, u <= Date() { lockedUntil = nil }
        let mins = settings.idleMinutes
        if mins > 0, Date().timeIntervalSince(gate.lastActivity) > Double(mins) * 60 {
            stop(reason: "Stopped after \(mins) minutes without activity.")
        }
    }

    // MARK: Approval

    private func askApproval(ip: String, reply: @escaping @Sendable (Bool) -> Void) {
        guard phase != .stopped, !approvalOpen else { reply(false); return }
        approvalOpen = true
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Allow \(ip) to view this screen?"
        alert.informativeText = settings.allowControl
            ? "This device entered the correct PIN. It will also be able to control your Mac with its mouse and keyboard."
            : "This device entered the correct PIN. It will only be able to watch."
        alert.addButton(withTitle: "Deny")
        alert.addButton(withTitle: "Allow")
        alert.buttons[0].keyEquivalent = "\u{1b}"
        // Auto-deny if nobody answers, so a stray connection cannot hold the single viewer slot.
        let timeout = Timer.scheduledTimer(withTimeInterval: 45, repeats: false) { _ in
            if NSApp.modalWindow != nil { NSApp.abortModal() }
        }
        let resp = alert.runModal()
        timeout.invalidate()
        approvalOpen = false
        reply(resp == .alertSecondButtonReturn)
    }

    private func cancelApprovalAlert() {
        if approvalOpen, NSApp.modalWindow != nil { NSApp.abortModal() }
    }

    // MARK: Status item

    private func installStatusItem() {
        guard statusItem == nil else { return }
        let it = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        it.autosaveName = "MacMaster.remotescreen"
        it.button?.setAccessibilityLabel("MacMaster Remote Screen")
        statusItem = it
        updateStatusItem()
    }

    private func removeStatusItem() {
        if let it = statusItem { NSStatusBar.system.removeStatusItem(it) }
        statusItem = nil
    }

    private func updateStatusItem() {
        guard let it = statusItem else { return }
        let (dot, text): (NSColor, String) = switch phase {
        case .viewing: (.systemRed, "Sharing")
        case .awaiting: (.systemOrange, "Approve?")
        default: (.secondaryLabelColor, "Remote")
        }
        let s = NSMutableAttributedString(string: "\u{25CF} ", attributes: [.foregroundColor: dot, .font: NSFont.systemFont(ofSize: 11)])
        s.append(NSAttributedString(string: text, attributes: [.font: NSFont.menuBarFont(ofSize: 0)]))
        it.button?.attributedTitle = s

        let menu = NSMenu()
        let head = NSMenuItem(title: phase == .viewing ? "Sharing this screen with \(viewerIP ?? "a viewer")" : "Remote Screen is on, no viewer", action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        menu.addItem(.separator())
        let stopItem = NSMenuItem(title: "Stop Sharing", action: #selector(StatusTarget.stop), keyEquivalent: "")
        stopItem.target = StatusTarget.shared
        menu.addItem(stopItem)
        let open = NSMenuItem(title: "Open Remote Screen", action: #selector(StatusTarget.open), keyEquivalent: "")
        open.target = StatusTarget.shared
        menu.addItem(open)
        it.menu = menu
    }

    @MainActor final class StatusTarget: NSObject {
        static let shared = StatusTarget()
        @objc func stop() { RemoteScreenManager.shared.stop(reason: "Stopped from the menu bar.") }
        @objc func open() { MainWindow.show(section: .remote) }
    }
}
