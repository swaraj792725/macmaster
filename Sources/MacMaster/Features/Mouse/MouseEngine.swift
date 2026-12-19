import AppKit
import CoreGraphics
import os

private let mouseLog = Logger(subsystem: "com.macmaster.app", category: "mouse")

// MARK: - Engine (main actor facade)

@MainActor
final class MouseEngine: ObservableObject {
    static let shared = MouseEngine()

    enum Status: Equatable {
        case off, running, needsAccessibility, failed
        var text: String {
            switch self {
            case .off: return "Off"
            case .running: return "Running"
            case .needsAccessibility: return "Needs Accessibility"
            case .failed: return "Couldn’t start"
            }
        }
    }

    @Published private(set) var status: Status = .off
    @Published private(set) var pointerStatus: String = "System default"

    private var core: MouseTapCore?
    private var pollTask: Task<Void, Never>?
    private var lastDeafRebuild = Date.distantPast
    private var started = false
    private var devices: MouseDevices?
    private var refreshTask: Task<Void, Never>?

    private var terminateObserver: NSObjectProtocol?
    /// Keeps App Nap from slowing the scroll and gesture timers while MacMaster has no window open.
    private var activity: NSObjectProtocol?

    private init() {}

    /// Idempotent. Honors the master toggle; keeps polling until Accessibility is granted.
    func start() {
        started = true
        if terminateObserver == nil {
            terminateObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    MousePointerControl.reset()
                    MouseEngine.shared.stop()
                }
            }
        }
        guard MouseSettings.shared.enabled else {
            tearDownCore()
            status = .off
            return
        }
        attemptStart()
        beginPolling()
        watchDevices()
    }

    /// A mouse that connects again starts clean: nothing it held before counts, and its pointer settings are set again.
    private func watchDevices() {
        guard devices == nil else { return }
        let d = MouseDevices { names in
            MainActor.assumeIsolated {
                mouseLog.notice("mouse connected: \(names.joined(separator: ", "), privacy: .public)")
                MouseEngine.shared.refresh()
            }
        }
        d.start()
        devices = d
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MouseEngine.shared.refresh() }
        }
    }

    private func refresh() {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            // A mouse shows up as several devices, and its events start a moment later.
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled, self.started, MouseSettings.shared.enabled else { return }
            self.tearDownCore()
            self.attemptStart()
        }
    }

    func stop() {
        started = false
        pollTask?.cancel()
        pollTask = nil
        tearDownCore()
        MousePointerControl.reset()
        pointerStatus = "System default"
        status = .off
    }

    /// Called by `MouseSettings` whenever anything changes.
    func settingsChanged() {
        guard started else { return }
        if MouseSettings.shared.enabled {
            if core == nil { attemptStart() } else { applyPointer() }
            beginPolling()
        } else {
            tearDownCore()
            MousePointerControl.reset()
            pointerStatus = "System default"
            status = .off
        }
    }

    func resetPointer() {
        var c = MouseSettings.shared.config
        c.disableAcceleration = false
        c.customPointerSpeed = false
        MouseSettings.shared.config = c
        pointerStatus = MousePointerControl.reset()
    }

    // MARK: Internals

    private func attemptStart() {
        guard MouseSettings.shared.enabled else { return }
        guard Permissions.isGranted(.accessibility) else {
            tearDownCore()
            if status != .needsAccessibility { mouseLog.error("mouse handling waits for Accessibility permission") }
            status = .needsAccessibility
            return
        }
        if core != nil { return }
        let c = MouseTapCore(config: MouseSettings.shared.snapshot)
        if c.start() {
            core = c
            status = .running
            mouseLog.notice("mouse handling started")
            if activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                 reason: "Smooth scrolling and mouse gestures")
            }
            MouseStatsStore.shared.startFlushing()
            applyPointer()
        } else {
            status = .failed
            mouseLog.error("mouse handling could not start; trying again")
        }
    }

    private func applyPointer() {
        pointerStatus = MousePointerControl.apply(MouseSettings.shared.config)
    }

    private func tearDownCore() {
        guard let c = core else { return }
        c.stop()
        core = nil
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        MouseStatsStore.shared.stopFlushing()
    }

    private func beginPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard MouseSettings.shared.enabled else { continue }
                if self.core == nil {
                    self.attemptStart()
                } else if !Permissions.isGranted(.accessibility) {
                    // Permission revoked while running.
                    self.tearDownCore()
                    self.status = .needsAccessibility
                } else if let c = self.core, !c.isHealthy {
                    // Tap died or stayed disabled (e.g. after Accessibility was toggled): rebuild it.
                    mouseLog.error("mouse tap unhealthy; restarting")
                    self.tearDownCore()
                    self.attemptStart()
                } else if let c = self.core, c.isDeaf, Date().timeIntervalSince(self.lastDeafRebuild) > 6 {
                    // Enabled but getting nothing while the mouse is in use (common right after login): rebuild.
                    mouseLog.error("mouse tap was not receiving events; restarting")
                    self.lastDeafRebuild = Date()
                    self.tearDownCore()
                    self.attemptStart()
                }
            }
        }
    }
}
