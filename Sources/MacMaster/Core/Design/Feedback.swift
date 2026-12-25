import SwiftUI
import AppKit
import Observation

// MARK: - Loading

/// Spinner with a short line about what is being read.
struct LoadingState: View {
    let title: String
    var detail: String?
    /// One line, for use inside a card or row.
    var compact: Bool

    init(_ title: String, detail: String? = nil, compact: Bool = false) {
        self.title = title; self.detail = detail; self.compact = compact
    }

    var body: some View {
        Group {
            if compact {
                HStack(spacing: Theme.Space.s) {
                    ProgressView().controlSize(.small)
                    Text(title).font(.callout).foregroundStyle(.secondary)
                    if let detail { Text(detail).font(.caption).foregroundStyle(.tertiary) }
                }
            } else {
                VStack(spacing: Theme.Space.s) {
                    ProgressView().controlSize(.small)
                    Text(title).font(.headline)
                    if let detail {
                        Text(detail).font(.callout).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).frame(maxWidth: 380)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(28)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Toast

/// Short confirmation at the bottom of the page. Errors that must stay use `Banner` instead.
@Observable
@MainActor
final class ToastCenter {
    static let shared = ToastCenter()
    private(set) var message: String?
    private(set) var isError = false
    @ObservationIgnored private var task: Task<Void, Never>?
    private init() {}

    func show(_ text: String, error: Bool = false) {
        task?.cancel()
        let animation: Animation? = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .smooth
        withAnimation(animation) { message = text; isError = error }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
        task = Task {
            try? await Task.sleep(for: .seconds(error ? 5 : 3))
            if !Task.isCancelled { withAnimation(animation) { message = nil } }
        }
    }
}

/// Draws the toast. `Page` already has one; other window roots add `.overlay(ToastOverlay())`.
struct ToastOverlay: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let center = ToastCenter.shared

    var body: some View {
        VStack {
            Spacer()
            if let message = center.message {
                HStack(spacing: Theme.Space.s) {
                    Image(systemName: center.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(center.isError ? Theme.warn : Theme.good)
                        .accessibilityHidden(true)
                    Text(message).font(.callout).lineLimit(3)
                }
                .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.ml)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline))
                .shadow(color: .black.opacity(0.2), radius: 14, y: 6)
                .padding(.horizontal, Theme.Space.xl).padding(.bottom, 22)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
    }
}
