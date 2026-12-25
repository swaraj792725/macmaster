import SwiftUI
import ServiceManagement
import ApplicationServices

/// The app, or its command-line side when started as `mm` or as a stand-in for a tool (see OffloadCLI).
@main
enum Entry {
    static func main() {
        if OffloadCLI.handles(CommandLine.arguments) { OffloadCLI.main(CommandLine.arguments) }
        MacMasterApp.main()
    }
}

struct MacMasterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("MacMaster", id: "main") {
            ContentView()
                .frame(minWidth: 900, minHeight: 600)
        }
        .defaultSize(width: 1180, height: 780)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
            // ⌘Q only closes the app's windows: menu bar icons, hotkeys, mouse and tiling keep running.
            CommandGroup(replacing: .appTermination) {
                Button("Quit MacMaster") { MainWindow.sendToBackground() }
                    .keyboardShortcut("q", modifiers: .command)
                Button("Quit MacMaster Completely") { NSApp.terminate(nil) }
                    .keyboardShortcut("q", modifiers: [.command, .option])
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    Task { await UpdateChecker.shared.check(userInitiated: true) }
                    WhatsNewWindow.show()
                }
                Button("What's New in MacMaster") { WhatsNewWindow.show() }
            }
            CommandMenu("Go") {
                ForEach(Array(AppSection.allCases.enumerated()), id: \.element) { index, s in
                    let button = Button(s.title) { NotificationCenter.default.post(name: .openSection, object: s.rawValue) }
                    if index < 9 {
                        button.keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                    } else if index == 9 {
                        button.keyboardShortcut("0", modifiers: .command)
                    } else {
                        button
                    }
                }
            }
        }

        Settings {
            TabView {
                AppSettingsView()
                    .tabItem { Label("General", systemImage: "gearshape") }
                MenuBarSettingsView()
                    .frame(width: 500, height: 520)
                    .tabItem { Label("Menu Bar", systemImage: "menubar.rectangle") }
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if Services.stepAside() { return }
        ExceptionTripwire.install()
        // Default AX timeout for every element without its own (system default is 6s): a hung app must
        // not freeze whichever feature happens to ask it something.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)
        // Key codes for shortcut letters depend on the keyboard layout; read it once here, on the main thread.
        KeyLayout.warmUp()
        let hideDock = UserDefaults.standard.bool(forKey: "mm.app.hideDockIcon")
        NSApp.setActivationPolicy(hideDock ? .accessory : .regular)
        if !Onboarding.isNeeded { Notifier.requestAuthorization() }
        Services.startAll()
        if !Services.isSnapshotRun { MainStatusItem.shared.update() }
        DebugSnapshot.runIfRequested()
        if !Services.isSnapshotRun { Onboarding.showIfNeeded() }
        if !Services.isSnapshotRun && !Onboarding.isNeeded { Permissions.registerAccessibilityAfterUpdate() }
        NotificationCenter.default.addObserver(forName: Onboarding.preferencesChanged, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MainStatusItem.shared.update() }
        }
        MenuBarManagerDiagnostics.runIfRequested()
        if ProcessInfo.processInfo.environment["MM_CLOSE_WINDOW"] != nil { // dev: measure background idle
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { NSApp.windows.filter { $0.frame.width > 600 }.forEach { $0.close() } }
        }
    }

    /// Reopen the main window when the Dock icon is clicked with no windows open.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { MainWindow.show() } else { MainWindow.restoreDockPolicy() }
        return true
    }

    /// Undo temporary system state (hidden menu bar icons, key remaps, closed-lid awake).
    func applicationWillTerminate(_ notification: Notification) {
        MenuBarManager.shared.stop()
        KeyboardEngine.shared.stop()
        PowerScheduler.shared.stop()
        GuardEngine.shared.stop()
        AppUsageTracker.shared.stop()
        EnergyUsageTracker.shared.stop()
    }

    /// Keep running in the menu bar after the window closes.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

/// Starts every background service. Each service checks its own enable flag.
@MainActor
enum Services {
    /// Snapshot runs are a second copy of the app: skip anything that grabs global input or the menu bar.
    /// Two copies would both handle the mouse, the menu bar and the performance guard. A copy outside Applications
    /// (a disk image, a build folder, one macOS reopened after a restart) leaves the work to the installed one.
    static func stepAside() -> Bool {
        guard !isSnapshotRun, let id = Bundle.main.bundleIdentifier else { return false }
        func installed(_ u: URL?) -> Bool { u?.path.contains("/Applications/") ?? false }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { $0 != .current }
        guard !installed(Bundle.main.bundleURL) else {
            // The installed copy wins: a copy started from somewhere else (an old build) is asked to quit, and the
            // open-at-login entry is moved here so the next login starts this copy.
            for o in others where !installed(o.bundleURL) { o.terminate() }
            fixLoginItem()
            return false
        }
        if let other = others.first(where: { installed($0.bundleURL) }) {
            other.activate()
            exit(0)
        }
        // Started from a build folder (often by an old open-at-login entry) while the app is installed: run that.
        let app = URL(fileURLWithPath: "/Applications/MacMaster.app")
        guard Bundle(url: app)?.bundleIdentifier == id else { return false }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        NSWorkspace.shared.openApplication(at: app, configuration: cfg) { _, _ in exit(0) }
        return true
    }

    /// Open-at-login remembers the copy that turned it on. Point it at this one, once per place and version.
    private static func fixLoginItem() {
        guard SMAppService.mainApp.status == .enabled else { return }
        let here = Bundle.main.bundlePath + " " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
        guard UserDefaults.standard.string(forKey: "loginItemPath") != here else { return }
        try? SMAppService.mainApp.unregister()
        if (try? SMAppService.mainApp.register()) != nil { UserDefaults.standard.set(here, forKey: "loginItemPath") }
    }

    static var isSnapshotRun: Bool { ProcessInfo.processInfo.environment["MM_SNAPSHOT_DIR"] != nil }

    static func startAll() {
        SystemMonitor.shared.start()
        BatteryMonitor.shared.start()
        BluetoothBatteryMonitor.shared.start()
        HealthMonitor.shared.start()
        MenuBarHooks.quickOptimize = { await OptimizerEngine.shared.quickOptimize() }
        MenuBarHooks.freeMemory = { await OptimizerEngine.shared.freeMemory() }
        if isSnapshotRun { return }
        FrontAppTracker.start()
        GuardEngine.shared.start()
        OffloadManager.shared.start()
        AppUsageTracker.shared.start()
        EnergyUsageTracker.shared.start()
        CleanerScheduler.shared.start()
        StatsMenuBarController.shared.start()
        AppIconCatalog.startAll()
        MouseEngine.shared.start()
        WindowPreviewController.shared.start()
        ToolsClipboard.shared.start()
        ToolsClipboardMenuBar.shared.update()
        UninstallerDeletionWatcher.shared.start()
        DropShelf.shared.start()
        WiFiMenuBar.shared.update()
        AppleMenuExtras.startWatching { WiFiMenuBar.shared.update() }
        AppleItemRedirect.shared.update()
        ClockMenuBar.shared.update()
        DropShelfMenuBar.shared.update()
        ToolsKeepAwake.shared.start()
        OptimizerEngine.shared.start()
        MenuBarManager.shared.start()
        TilingEngine.shared.start()
        PowerScheduler.shared.start()
        KeyboardEngine.shared.start()
        UpdateChecker.shared.start()
        PermissionWatcher.shared.start()
        AppUpdatesEngine.shared.start()
        SoundEngine.shared.start()
        CaptureEngine.shared.start()
        CommandBarEngine.shared.start()
        TimerEngine.shared.start()
        NotesEngine.shared.start()
        TeleprompterEngine.shared.start()
        PrivacyGuardEngine.shared.start()
        DictationEngine.shared.start()
        WindowExtrasEngine.shared.start()
        WhatsNewWindow.showIfUpdated()
    }
}

struct AppSettingsView: View {
    @AppStorage("mm.app.hideDockIcon") private var hideDockIcon = false
    @AppStorage("mm.app.showMenuBarIcon") private var showMenuBarIcon = true
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var monitor = SystemMonitor.shared
    @State private var loginError: String?
    @State private var updates = UpdateChecker.shared

    var body: some View {
        Form {
            Section {
                settingRow("Launch at login", "power", Theme.Palette.green) {
                    Toggle("", isOn: $launchAtLogin).labelsHidden().toggleStyle(.switch)
                }
                .onChange(of: launchAtLogin) { _, on in
                    do {
                        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                        loginError = nil
                    } catch {
                        loginError = error.localizedDescription
                        launchAtLogin = SMAppService.mainApp.status == .enabled
                    }
                }
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }
                settingRow("Hide Dock icon", "dock.rectangle", Theme.Palette.gray) {
                    Toggle("", isOn: $hideDockIcon).labelsHidden().toggleStyle(.switch)
                }
                .onChange(of: hideDockIcon) { _, hide in NSApp.setActivationPolicy(hide ? .accessory : .regular) }
                settingRow("Show menu bar icon", "menubar.rectangle", Theme.Palette.blue) {
                    Toggle("", isOn: $showMenuBarIcon).labelsHidden().toggleStyle(.switch)
                }
                .onChange(of: showMenuBarIcon) { _, _ in MainStatusItem.shared.update() }
            } header: { Text("General") } footer: {
                Text(AppleItemRedirect.shared.replacesControlCenterIcon
                     ? "Hide the Dock icon to run MacMaster from the menu bar only. Apple's Control Center opens MacMaster's dropdown, so MacMaster's own menu bar icon stays hidden while that's on."
                     : "Hide the Dock icon to run MacMaster from the menu bar only.")
            }
            Section {
                settingRow("Check for updates automatically", "arrow.triangle.2.circlepath", Theme.Palette.green) {
                    Toggle("", isOn: Binding(get: { updates.autoCheck }, set: { updates.autoCheck = $0 }))
                        .labelsHidden().toggleStyle(.switch)
                }
                HStack(spacing: 10) {
                    IconTile(symbol: "shippingbox", colors: Theme.Palette.blue, size: 24)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Version \(UpdateChecker.currentVersion) (\(UpdateChecker.currentBuild))")
                        if let d = updates.lastCheck {
                            Text("Last checked \(d.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    UpdateStatusControl(compact: true)
                }
                Button("What's New…") { WhatsNewWindow.show() }
            } header: { Text("Updates") } footer: {
                Text("Looks for new releases on GitHub once a day. Nothing is installed without you.")
            }
            Section("Monitoring") {
                settingRow("Sample interval", "timer", Theme.Palette.indigo) {
                    Picker("", selection: Binding(get: { monitor.interval }, set: { monitor.interval = $0 })) {
                        Text("1 second").tag(1.0)
                        Text("2 seconds").tag(2.0)
                        Text("5 seconds").tag(5.0)
                    }
                    .labelsHidden().frame(width: 120)
                }
            }
            Section("Permissions") {
                ForEach(Permission.core) { p in
                    PermissionRow(permission: p)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 520)
    }

    private func settingRow<T: View>(_ title: String, _ symbol: String, _ colors: [Color],
                                     @ViewBuilder trailing: () -> T) -> some View {
        HStack(spacing: 10) {
            IconTile(symbol: symbol, colors: colors, size: 24)
            Text(title)
            Spacer()
            trailing()
        }
    }
}

private struct PermissionRow: View {
    let permission: Permission
    @State private var granted = false
    var body: some View {
        HStack(spacing: 10) {
            IconTile(symbol: granted ? "checkmark.shield.fill" : "lock.shield.fill",
                     colors: granted ? Theme.Palette.green : Theme.Palette.orange, size: 24)
            Text(permission.title)
            Spacer()
            if granted {
                StatusPill(text: "Granted", color: .green)
            } else {
                Button("Grant") { Permissions.request(permission) }.buttonStyle(.mmSecondary)
            }
        }
        .onAppear { granted = Permissions.isGranted(permission) }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
            granted = Permissions.isGranted(permission)
        }
    }
}
