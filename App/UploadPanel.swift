// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import SwiftUI

/// Decides which uploads the floating window shows: not short ones, and not
/// those the user hid.
struct UploadPanelRules {
    /// Short copies don't open the window, and short gaps don't close it.
    static let delay: TimeInterval = 2

    private var started: [String: Date] = [:]
    private var lastSeen: [String: Date] = [:]
    private var hidden: Set<String> = []

    /// `sending`: the locations with an upload now. Returns those to show.
    mutating func update(sending: Set<String>, now: Date) -> Set<String> {
        for key in sending {
            started[key] = started[key] ?? now
            lastSeen[key] = now
        }
        for (key, seen) in lastSeen where now.timeIntervalSince(seen) > Self.delay {
            started[key] = nil
            lastSeen[key] = nil
            hidden.remove(key)
        }
        return Set(started.filter { now.timeIntervalSince($0.value) >= Self.delay && !hidden.contains($0.key) }.keys)
    }

    /// Hide the uploads that run now, until they end.
    mutating func hide() { hidden.formUnion(started.keys) }
}

/// The floating window with the upload progress. It never takes the focus.
@MainActor
final class UploadPanel {
    static let enabledKey = "showUploadWindow"

    struct Item: Identifiable {
        let id: String
        let name: String
        let status: UploadStatus
    }

    private var rules = UploadPanelRules()
    private var items: [String: Item] = [:]
    private var panel: NSPanel?

    func update(_ sending: [Item]) {
        // Keep the last status of an upload during a short gap.
        for item in sending { items[item.id] = item }
        let show = rules.update(sending: Set(sending.map(\.id)), now: Date())
        let enabled = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
        let visible = enabled ? items.values.filter { show.contains($0.id) }.sorted { $0.name < $1.name } : []
        guard !visible.isEmpty else {
            panel?.orderOut(nil)
            return
        }
        let view = UploadPanelView(items: visible) { [weak self] in
            self?.rules.hide()
            self?.panel?.orderOut(nil)
        }
        if let host = panel?.contentViewController as? NSHostingController<UploadPanelView> {
            host.rootView = view
        } else {
            panel = Self.makePanel(view)
        }
        if panel?.isVisible == false { panel?.orderFrontRegardless() }
    }

    private static func makePanel(_ view: UploadPanelView) -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.title = "Copying to the Device"
        panel.contentViewController = NSHostingController(rootView: view)
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = .canJoinAllSpaces
        panel.layoutIfNeeded()
        if !panel.setFrameUsingName("upload"), let screen = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: screen.maxX - panel.frame.width - 20, y: screen.maxY - 20))
        }
        panel.setFrameAutosaveName("upload")
        return panel
    }
}

/// The bar and the count, the same everywhere.
struct UploadProgress: View {
    let status: UploadStatus

    var body: some View {
        ProgressView(value: status.fraction).accessibilityHidden(true)
        Text(status.text)
            .font(.callout).monospacedDigit()
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct UploadPanelView: View {
    let items: [UploadPanel.Item]
    let hide: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name).fontWeight(.medium)
                    UploadProgress(status: item.status)
                }
                .accessibilityElement(children: .combine)
            }
            HStack {
                Spacer()
                Button("Hide", action: hide)
                    .help("Hides this window until the next copy. The copy continues.")
            }
        }
        .padding(16)
        .frame(width: 360)
    }
}
