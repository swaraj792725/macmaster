import SwiftUI
import AppKit

/// Remote Screen page: view and optionally control this Mac from a browser on the same network.
struct RemoteScreenView: View {
    @Bindable private var settings = RemoteScreenSettings.shared
    private let mgr = RemoteScreenManager.shared
    @State private var selectedURL = 0
    @State private var portText = ""

    var body: some View {
        Page {
            PageHeader(title: "Remote Screen",
                       subtitle: "View and control this Mac from a browser on your network",
                       symbol: "display", colors: Theme.Palette.gray) {
                if mgr.isRunning {
                    Button("Stop") { mgr.stop() }.buttonStyle(.mmSecondary)
                } else {
                    Button("Start") { mgr.start() }.buttonStyle(.mmPrimary)
                }
            }

            if let n = mgr.notice, !mgr.isRunning || mgr.phase == .listening {
                Text(n).font(.callout).foregroundStyle(Theme.warn)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !mgr.isRunning {
                PermissionBanner(permission: .screenRecording,
                                 reason: "Remote Screen captures this Mac's display to send to the viewer.")
            }
            if settings.allowControl {
                PermissionBanner(permission: .accessibility,
                                 reason: "Controlling this Mac from the viewer needs Accessibility.")
            }

            if mgr.isRunning { runningCard }

            GroupedSection("Sharing", footer: "Nothing listens until you press Start. A new PIN is made every time. Connections are only accepted from devices on your local network, one viewer at a time. Traffic is not encrypted (plain HTTP): use it only on a network you trust.") {
                SettingsRow(title: "Allow control", subtitle: "Let the viewer move the mouse and type on this Mac",
                            symbol: "cursorarrow.click.2", colors: Theme.Palette.gray) {
                    Toggle("", isOn: $settings.allowControl).labelsHidden().toggleStyle(.switch)
                }
                SettingsRow(title: "Ask before each connection", subtitle: "Show an Allow / Deny alert after the PIN is entered",
                            symbol: "hand.raised.fill", colors: Theme.Palette.gray) {
                    Toggle("", isOn: $settings.askApproval).labelsHidden().toggleStyle(.switch)
                }
                SettingsRow(title: "Show border while sharing", subtitle: "A thin red frame around the shared display",
                            symbol: "rectangle.dashed", colors: Theme.Palette.gray) {
                    Toggle("", isOn: $settings.showBorder).labelsHidden().toggleStyle(.switch)
                }
                SettingsRow(title: "Stop when idle", subtitle: "No activity from the viewer for this long",
                            symbol: "timer", colors: Theme.Palette.gray) {
                    Picker("", selection: $settings.idleMinutes) {
                        ForEach(RemoteScreenSettings.idleOptions, id: \.self) { Text($0 == 0 ? "Never" : "\($0) min").tag($0) }
                    }.labelsHidden().frame(width: 100)
                }
            }

            GroupedSection("Picture", footer: "Frame rate, size and display apply the next time a viewer connects. Quality adapts to the connection.") {
                SettingsRow(title: "Display", symbol: "display", colors: Theme.Palette.gray) {
                    Picker("", selection: $settings.displayID) {
                        Text("Main display").tag(0)
                        ForEach(RemoteScreenSupport.displays()) { Text($0.name).tag($0.id) }
                    }.labelsHidden().frame(width: 180)
                }
                SettingsRow(title: "Frame rate", symbol: "speedometer", colors: Theme.Palette.gray) {
                    Picker("", selection: $settings.fps) {
                        ForEach(RemoteScreenSettings.fpsOptions, id: \.self) { Text("\($0) fps").tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 200)
                }
                SettingsRow(title: "Size", subtitle: "Percent of the display's size in points",
                            symbol: "arrow.up.left.and.arrow.down.right", colors: Theme.Palette.gray) {
                    Picker("", selection: $settings.scalePercent) {
                        ForEach(RemoteScreenSettings.scaleOptions, id: \.self) { Text("\($0)%").tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 180)
                }
                SettingsRow(title: "Port", subtitle: mgr.isRunning ? "Stop sharing to change it" : "1024 to 65535",
                            symbol: "network", colors: Theme.Palette.gray) {
                    TextField("7480", text: $portText)
                        .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 80)
                        .disabled(mgr.isRunning)
                        .onSubmit(commitPort)
                        .onChange(of: portText) { _, new in
                            if let p = Int(new), (1024...65535).contains(p) { settings.port = p }
                        }
                }
            }

            GroupedSection("Remote display", footer: "These use Apple's own tools. MacMaster does not change any system setting for you.") {
                SettingsRow(title: "Connect to another Mac", subtitle: "Opens Apple's Screen Sharing app",
                            symbol: "rectangle.on.rectangle", colors: Theme.Palette.gray) {
                    Button("Open Screen Sharing") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Library/CoreServices/Applications/Screen Sharing.app"))
                    }.buttonStyle(.mmSecondary)
                }
                SettingsRow(title: "Let others connect to this Mac",
                            subtitle: "macOS has built-in Screen Sharing and Remote Management, with full-quality encrypted sessions. Turn them on in General > Sharing.",
                            symbol: "person.2.wave.2.fill", colors: Theme.Palette.gray) {
                    Button("Open Sharing Settings") { open("x-apple.systempreferences:com.apple.Sharing-Settings.extension") }
                        .buttonStyle(.mmSecondary)
                }
                SettingsRow(title: "Use an iPad as a second display",
                            subtitle: "Sidecar is built into macOS. Choose the iPad under Displays.",
                            symbol: "ipad.landscape", colors: Theme.Palette.gray) {
                    Button("Open Displays Settings") { open("x-apple.systempreferences:com.apple.Displays-Settings.extension") }
                        .buttonStyle(.mmSecondary)
                }
            }
        }
        .onAppear { portText = String(settings.port) }
    }

    private func commitPort() {
        if let p = Int(portText), (1024...65535).contains(p) { settings.port = p } else { portText = String(settings.port) }
    }

    private func open(_ s: String) { if let u = URL(string: s) { NSWorkspace.shared.open(u) } }

    // MARK: Running

    private var phaseText: String {
        switch mgr.phase {
        case .viewing: "Sharing with \(mgr.viewerIP ?? "a viewer")"
        case .awaiting: "Waiting for your approval"
        default: "Waiting for a viewer"
        }
    }

    private var runningCard: some View {
        let urls = mgr.urls
        let url = urls.indices.contains(selectedURL) ? urls[selectedURL] : (urls.first ?? "")
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Circle().fill(mgr.phase == .viewing ? Color.red : Color.secondary).frame(width: 8, height: 8)
                Text(phaseText).font(.headline)
                Spacer()
                if let until = mgr.lockedUntil {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text("Locked out for \(max(0, Int(until.timeIntervalSinceNow.rounded(.up)))) s")
                            .font(.caption).foregroundStyle(Theme.warn)
                    }
                }
            }
            HStack(alignment: .top, spacing: 18) {
                if let qr = RemoteScreenSupport.qr(url) {
                    Image(nsImage: qr).interpolation(.none).resizable().frame(width: 132, height: 132)
                        .padding(6).background(Color.white, in: RoundedRectangle(cornerRadius: 6))
                }
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Open in a browser").font(.caption).foregroundStyle(.secondary)
                        ForEach(Array(urls.enumerated()), id: \.offset) { i, u in
                            HStack(spacing: 6) {
                                Text(u).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                                Button { selectedURL = i; copy(u) } label: { Image(systemName: "doc.on.doc") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Copy")
                                if urls.count > 1 && i == selectedURL { Text("QR").font(.caption2).foregroundStyle(.secondary) }
                            }
                            .contentShape(Rectangle()).onTapGesture { selectedURL = i }
                        }
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("PIN").font(.caption).foregroundStyle(.secondary)
                        Text(mgr.pin).font(.system(size: 26, weight: .semibold, design: .monospaced)).tracking(4).textSelection(.enabled)
                    }
                }
                Spacer(minLength: 0)
            }
            Divider().opacity(0.5)
            HStack(spacing: 24) {
                stat("Viewer", mgr.viewerIP ?? "none")
                stat("Frame rate", mgr.phase == .viewing ? "\(mgr.fps) fps" : "-")
                stat("Bandwidth", mgr.phase == .viewing ? "\(mgr.kbPerSec) KB/s" : "-")
                stat("Latency", mgr.latencyMs.map { "\($0) ms" } ?? "-")
                Spacer()
                Button("Stop sharing") { mgr.stop() }.buttonStyle(.mmSecondary)
            }
        }
        .card()
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.monospacedDigit())
        }
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string)
    }
}
