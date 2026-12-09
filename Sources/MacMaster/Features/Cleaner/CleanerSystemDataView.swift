import SwiftUI
import AppKit

/// Cleaner › System Data: what the "System Data" bucket in macOS Storage is made of, and the parts that can be cleaned.
struct CleanerSystemDataView: View {
    @State private var model = SystemDataModel.shared
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PermissionBanner(permission: .fullDiskAccess,
                             reason: "Device backups, Mail and Messages are protected. Without access their sizes are hidden.")
            summary
            if model.phase == .scanning && model.entries.isEmpty {
                HStack { Spacer(); ProgressView(model.status); Spacer() }
                    .padding(40).card()
            } else {
                list
            }
        }
        .searchAnchor("cleaner.systemdata")
        .onAppear { model.appear() }
        .confirmationDialog("Clean \(model.selectedEntries.count) selected \(model.selectedEntries.count == 1 ? "item" : "items")?",
                            isPresented: $confirming, titleVisibility: .visible) {
            Button("Clean \(Fmt.bytes(model.selectedBytes))", role: .destructive) { model.clean() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmText)
        }
    }

    private var confirmText: String {
        var parts: [String] = []
        if model.selectionIsPermanent { parts.append("Caches, temp files and the Trash are deleted for good.") }
        parts.append("Backups, archives and downloads go to the Trash.")
        if model.selectionNeedsAdmin { parts.append("macOS will ask for your password once.") }
        return parts.joined(separator: " ")
    }

    // MARK: Summary

    private var summary: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                IconTile(symbol: "internaldrive", colors: Theme.Palette.cleaner, size: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text("What System Data is made of").font(.headline)
                    Text("macOS files everything that is not an app, document, photo or mail under System Data. These are the biggest pieces on this Mac. Only items marked Safe are selected for you.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                if model.phase == .scanning { ProgressView().controlSize(.small) }
            }
            HStack(spacing: 8) {
                StatusPill(text: "Safe \(Fmt.bytes(model.safeBytes))", color: .green)
                StatusPill(text: "Review \(Fmt.bytes(model.reviewBytes))", color: .orange)
                StatusPill(text: "Info only \(Fmt.bytes(model.infoBytes))", color: .secondary)
                Spacer()
                Button("Rescan") { model.scan() }
                    .buttonStyle(.mmSecondary(tint: Theme.Palette.cleaner.last ?? .teal))
                    .disabled(model.phase != .idle)
                Button("Select safe") { model.selectSafe() }
                    .buttonStyle(.mmSecondary(tint: Theme.Palette.cleaner.last ?? .teal))
                    .disabled(model.phase != .idle)
                Button {
                    confirming = true
                } label: {
                    if model.phase == .cleaning { ProgressView().controlSize(.small) }
                    else { Text(model.selected.isEmpty ? "Clean" : "Clean \(Fmt.bytes(model.selectedBytes))") }
                }
                .buttonStyle(.mmPrimary(tint: Theme.Palette.cleaner.last ?? .teal))
                .disabled(model.phase != .idle || model.selectedEntries.isEmpty)
            }
            if model.phase == .cleaning {
                Text(model.status).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            } else if let m = model.resultMessage {
                Label(m, systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green)
            }
            if !model.failures.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.failures) { f in
                        Text("\(f.name): \(f.reason)").font(.caption).foregroundStyle(.orange)
                    }
                }
            }
        }
        .card()
    }

    // MARK: List

    private var list: some View {
        GroupedSection("Largest first", symbol: "list.number",
                       footer: "Safe items are caches and temp files that apps rebuild. Review items need your judgment, and nothing is removed until you confirm. Info only items are managed by macOS or your apps. They are shown so they are not a mystery. Photos, Mail, Messages, keychains, virtual machines and anything under /System are never touched.") {
            if model.entries.isEmpty {
                EmptyStateView(symbol: "internaldrive", title: "Nothing found")
            } else {
                ForEach(model.entries) { row($0) }
            }
        }
    }

    private func row(_ e: SystemDataEntry) -> some View {
        let selected = Binding(
            get: { model.selected.contains(e.id) },
            set: { on in if on { model.selected.insert(e.id) } else { model.selected.remove(e.id) } })
        return HStack(spacing: 10) {
            if e.kind == .info {
                Color.clear.frame(width: 16, height: 16)
            } else {
                Toggle("", isOn: selected).toggleStyle(.checkbox).labelsHidden().disabled(!e.isSelectable || model.phase != .idle)
            }
            Image(systemName: SymbolKit.resolve(e.symbol)).foregroundStyle(.secondary).frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(e.title).lineLimit(1)
                    pill(e.kind)
                }
                Text(e.blockedReason ?? e.detail)
                    .font(.caption).foregroundStyle(e.blockedReason == nil ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Text(e.size.map { Fmt.bytes($0) } ?? "Unknown").font(.body.monospacedDigit().weight(.medium))
                .foregroundStyle(e.size == nil ? .secondary : .primary)
            if let id = e.openAppID {
                Button("Open app") { openApp(id) }.buttonStyle(.borderless)
            }
            if let url = e.reveal {
                Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([url]) }.buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder
    private func pill(_ kind: SystemDataEntry.Kind) -> some View {
        switch kind {
        case .safe: StatusPill(text: "Safe", color: .green)
        case .review: StatusPill(text: "Review", color: .orange)
        case .info: StatusPill(text: "Info only", color: .secondary)
        }
    }

    private func openApp(_ bundleID: String) {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}
