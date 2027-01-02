// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import SwiftUI

private let repoURL = URL(string: "https://github.com/henrik242/mtp-mount")!
private let helpURL = URL(string: "https://github.com/henrik242/mtp-mount#troubleshooting")!
private let connectHint = "Connect a device with a USB data cable and unlock it. "
    + "On a phone, choose “File transfer” in the USB notification."

/// Owns the controller and the launch lifecycle. The helper relaunches the app
/// with `--sync-domains` just to register a Finder location and quit; that must
/// show no UI at all (no menu bar icon, no Dock, no window), unless the user
/// has yet to enable the extension or there are files that were not sent, in
/// which case the app stays to tell them.
/// `--uninstall` (run by Homebrew) is headless too.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    let controller = DomainController()
    private let uploadPanel = UploadPanel()
    private let isUninstall = CommandLine.arguments.contains(MtpAgentConfig.uninstallArgument)
    @Published private(set) var headless = CommandLine.arguments.contains(MtpAgentConfig.syncDomainsArgument)
        || CommandLine.arguments.contains(MtpAgentConfig.uninstallArgument)

    func applicationWillFinishLaunching(_ notification: Notification) {
        // LSUIElement already makes this an accessory (menu-bar) app; for the
        // headless sync-launch go further so nothing is drawn at all.
        if headless { NSApp.setActivationPolicy(.prohibited) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            if isUninstall {
                await controller.removeEverythingButTheApp()
                exit(0)
            }
            await controller.register()
            if headless {
                let hasKeptUploads = !controller.keptUploads.isEmpty
                let needsFirstEnable = await controller.needsFirstEnable()
                if hasKeptUploads || needsFirstEnable {
                    NSApp.setActivationPolicy(.accessory)
                    headless = false
                    if hasKeptUploads { controller.requestWindow() }
                } else {
                    NSApp.terminate(nil)
                }
            } else if !controller.extensionEnabledOnce {
                controller.requestWindow()
            }
            await showUploads()
        }
    }

    /// Not part of `refresh()`: that waits for the helper, which is busy
    /// during an upload.
    private func showUploads() async {
        while !Task.isCancelled {
            uploadPanel.update(controller.rows.filter(\.connected).compactMap { row in
                controller.uploadStatus(row.key).map { .init(id: row.key, name: row.name, status: $0) }
            })
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Opening the app again while it runs shows its window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !headless { controller.requestWindow() }
        return false
    }

    /// A menu-bar app must outlive its windows (and its popover): closing the
    /// last one must not quit it, or it would vanish from the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct MtpMountApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // The menu bar item is the primary surface. Hidden for the headless
        // sync-launch (the helper relaunching us just to register a location),
        // which also runs at .prohibited so nothing else is drawn.
        MenuBarExtra(isInserted: .constant(!appDelegate.headless)) {
            MenuContent().environmentObject(appDelegate.controller)
        } label: {
            MenuBarLabel(controller: appDelegate.controller)
        }
        .menuBarExtraStyle(.window)

        Window("MtpMount", id: "status") {
            StatusWindow().environmentObject(appDelegate.controller)
                .frame(minWidth: 460, minHeight: 320)
                .onAppear(perform: showWindowChrome)
                .onDisappear(perform: hideWindowChromeWhenIdle)
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 480, height: 400)
        .keyboardShortcut("0", modifiers: .command)
        .commands { AppCommands() }

        Settings {
            SettingsView().environmentObject(appDelegate.controller)
                .onAppear(perform: showWindowChrome)
                .onDisappear(perform: hideWindowChromeWhenIdle)
        }

        Window("MtpMount Log", id: "log") {
            LogView()
                .frame(minWidth: 560, minHeight: 360)
                .onAppear(perform: showWindowChrome)
                .onDisappear(perform: hideWindowChromeWhenIdle)
        }
        .defaultSize(width: 760, height: 480)
    }
}

/// A menu-bar app has no menu bar of its own. So while one of our real windows
/// is open, become a regular app (menu bar + Dock icon appear); when the last
/// one closes, drop back to accessory (menu-bar-only, no Dock icon).
@MainActor private func showWindowChrome() {
    NSApp.setActivationPolicy(.regular)
    NSApp.activate()
}

/// Bring the status window forward. Activation is cooperative, so when the
/// request didn't come from a click macOS may decline it; then at least put
/// the window on top.
@MainActor private func bringStatusWindowForward() {
    showWindowChrome()
    DispatchQueue.main.async {
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("status") == true }?
            .orderFrontRegardless()
    }
}

@MainActor private func hideWindowChromeWhenIdle() {
    Task { @MainActor in
        // Let the closing window leave `windows` first.
        try? await Task.sleep(for: .milliseconds(150))
        let hasTitledWindow = NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) && !($0 is NSPanel) }
        if !hasTitledWindow { NSApp.setActivationPolicy(.accessory) }
    }
}

// MARK: - Menu bar

/// The menu bar icon: a template SF Symbol that flips to a warning variant when
/// something needs attention. Also the one place the status is polled for the
/// app's lifetime, so the icon stays current while everything is closed.
private struct MenuBarLabel: View {
    @ObservedObject var controller: DomainController
    @Environment(\.openWindow) private var openWindow

    /// Dimmed, not crossed out: a slash makes the narrow plug unreadable on a
    /// display that isn't Retina. SwiftUI's `opacity` has no effect in the
    /// menu bar, so the image itself is dimmed.
    private static func icon(_ symbol: String, dimmed: Bool) -> NSImage {
        guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) else { return NSImage() }
        let icon = NSImage(size: base.size, flipped: false) { rect in
            base.draw(in: rect, from: .zero, operation: .sourceOver, fraction: dimmed ? 0.4 : 1)
            return true
        }
        icon.isTemplate = true
        return icon
    }

    var body: some View {
        let connected = controller.rows.filter(\.connected).count
        let attention = controller.attention
        let noDevice = controller.checked && connected == 0
        Image(nsImage: Self.icon(attention != nil ? "exclamationmark.triangle" : "cable.connector",
                                 dimmed: attention == nil && noDevice))
            .accessibilityLabel("MtpMount: " + (attention
                ?? (noDevice ? "no device connected"
                    : "\(connected) Finder location\(connected == 1 ? "" : "s") connected")))
            .task {
                while !Task.isCancelled {
                    await controller.refresh()
                    try? await Task.sleep(for: .seconds(5))
                }
            }
            // Window requests: first launch, reopening the app, and the first
            // device that needs the extension enabled. `initial` catches a
            // request made before the label existed (after a background launch).
            .onChange(of: controller.windowRequests, initial: true) { _, requests in
                guard requests > 0 else { return }
                openWindow(id: "status")
                bringStatusWindowForward()
            }
    }
}

/// The popover shown from the menu bar: warnings, the device list, and a footer.
private struct MenuContent: View {
    @EnvironmentObject var controller: DomainController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("MtpMount").font(.headline)

            WarningsView(compact: true)

            if controller.rows.isEmpty {
                if !controller.checked {
                    Label("Checking for devices…", systemImage: "ellipsis.circle").foregroundStyle(.secondary)
                } else if controller.problem == .none {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("No device connected", systemImage: "cable.connector")
                        Text(connectHint).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(controller.rows) { DeviceRowView(row: $0, compact: true) }
                }
            }

            Divider()

            // Rows reach closer to the edge than the content, as in a menu.
            VStack(alignment: .leading, spacing: 0) {
                Button("Open MtpMount") { openWindow(id: "status"); activate() }
                Button("Settings…") { openSettings(); activate() }
                Divider().padding(.vertical, 5).padding(.horizontal, 8)
                Button("About MtpMount") { showAboutPanel() }
                Button("Quit MtpMount") { NSApp.terminate(nil) }
            }
            .buttonStyle(MenuRowStyle())
            .padding(.horizontal, -8)
        }
        .padding(14)
        .frame(width: 320)
        .task { await controller.refresh() }
    }

    private func activate() { NSApp.activate() }
}

/// A full-width row that highlights under the pointer, like a native menu item.
private struct MenuRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration)
    }

    private struct Row: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            let highlighted = hovering && isEnabled
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .foregroundStyle(highlighted ? Color.white : isEnabled ? Color.primary : Color.secondary)
                .background(RoundedRectangle(cornerRadius: 5)
                    .fill(highlighted ? Color.accentColor : Color.clear))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

// MARK: - Status window

private struct StatusWindow: View {
    @EnvironmentObject var controller: DomainController

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WarningsView()

            if controller.rows.isEmpty {
                if !controller.checked {
                    ContentUnavailableView { Label("Checking for devices…", systemImage: "ellipsis.circle") }
                } else if controller.problem == .none {
                    ContentUnavailableView {
                        Label("No Device Connected", systemImage: "cable.connector.slash")
                    } description: {
                        Text(connectHint
                             + (controller.extensionEnabledOnce ? "" : "\n\nMtpMount will then ask you to allow it in Finder, once."))
                    }
                }
            } else {
                List(controller.rows) { row in
                    DeviceRowView(row: row, compact: false)
                        .listRowSeparator(.visible)
                }
                .listStyle(.inset)
            }

            Spacer(minLength: 0)
        }
        .padding(20)
        .task {
            while !Task.isCancelled {
                await controller.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

// MARK: - Shared pieces

/// The actionable warnings, shared by the popover and the window.
private struct WarningsView: View {
    @EnvironmentObject var controller: DomainController
    var compact: Bool = false

    private var enableSteps: (button: String, steps: String) {
        if #available(macOS 15, *) {
            ("Open System Settings", """
             1. Click Open System Settings.
             2. Under Extensions, click ⓘ next to MtpMount. If it's not there, look under File Providers.
             3. Turn on File Provider.
             """)
        } else {
            ("Open in Finder", """
             1. Click Open in Finder.
             2. Click Enable at the top of the Finder window.
             """)
        }
    }

    var body: some View {
        if !controller.isInApplicationsFolder {
            Notice(symbol: "exclamationmark.triangle.fill", tint: .orange,
                   title: "Move MtpMount to Applications",
                   detail: "MtpMount must run from the Applications folder. Quit it, drag it to Applications, and open it from there.")
        }
        if controller.rows.contains(where: \.needsEnabling) {
            Notice(symbol: "puzzlepiece.extension.fill", tint: .orange,
                   title: "Allow MtpMount in Finder",
                   detail: compact
                       ? "macOS asks once before an app can add a location to Finder."
                       : """
                         macOS asks once before an app can add a location to Finder, as with Dropbox or Google Drive.
                         \(enableSteps.steps)
                         Your device then opens in Finder.
                         """) {
                Button(enableSteps.button) { Task { await controller.startEnabling() } }
                    .buttonStyle(.borderedProminent)
            }
        }
        ProblemNotice(compact: compact)
        FinderFailureNotice(compact: compact)
        ForEach(controller.keptUploads, id: \.self) { folder in
            Notice(symbol: "tray.full.fill", tint: .orange, title: "Some files weren't copied to the device",
                   detail: compact
                       ? "They are in a folder on your Mac."
                       : "The device was disconnected, or its location was reset, before they were sent. They are in “\(folder.lastPathComponent)” on your Mac, maybe with files that were sent.") {
                HStack {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                    Button("Dismiss") { controller.dismissKeptUploads(folder) }
                }
            }
        }
        if !controller.ignoredDevices.isEmpty {
            if compact {
                Label("Left to Image Capture: " + controller.ignoredDevices.joined(separator: ", "),
                      systemImage: "camera")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Notice(symbol: "camera", tint: .secondary,
                       title: "Left to Image Capture: " + controller.ignoredDevices.joined(separator: ", "),
                       detail: "Cameras are for Photos and Image Capture, so MtpMount doesn't open them.")
            }
        }
    }
}

private struct ProblemNotice: View {
    @EnvironmentObject var controller: DomainController
    let compact: Bool

    var body: some View {
        switch controller.problem {
        case .none:
            EmptyView()
        case .needsUnlock:
            Notice(symbol: "lock.fill", tint: .orange, title: "Unlock the device",
                   detail: "On a phone, also choose “File transfer” in the USB notification.")
        case .busy(_, let owner) where owner?.isCameraService == true:
            // Not the agent's message: that one is written for Finder.
            Notice(symbol: "hand.raised.fill", tint: .orange, title: "The macOS camera service is using a device",
                   detail: compact
                       ? "macOS took the device before MtpMount could."
                       : "The macOS camera service (\(UsbOwner.cameraService)) took the device before MtpMount "
                         + "could. Release it to connect. This stops imports in Photos and Image Capture. "
                         + "macOS starts the service again by itself.") {
                Button(controller.releasing ? "Releasing…" : "Release Device") {
                    Task { await controller.releaseFromCameraService() }
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.releasing)
                if let releaseError = controller.releaseError {
                    Text(releaseError).font(.callout).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        case .busy(let message, _):
            Notice(symbol: "hand.raised.fill", tint: .orange, title: "A device is in use by another app",
                   detail: message.isEmpty
                       ? "Quit Image Capture, Android File Transfer, OpenMTP or the device maker's sync app, then reconnect the device."
                       : message)
        case .agentUnavailable:
            Notice(symbol: "exclamationmark.octagon.fill", tint: .red, title: "The MtpMount helper isn't running",
                   detail: "MtpMount needs it to talk to devices.") {
                Button("Reinstall Helper") { Task { await controller.reinstallHelper() } }
                    .buttonStyle(.borderedProminent)
                if let message = controller.message {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        case .error(let message):
            Notice(symbol: "exclamationmark.triangle.fill", tint: .red, title: "Couldn't open a device", detail: message)
        }
    }
}

/// macOS refused to add an open device to Finder.
private struct FinderFailureNotice: View {
    @EnvironmentObject var controller: DomainController
    @Environment(\.openSettings) private var openSettings
    let compact: Bool

    var body: some View {
        if let failure = controller.finderFailure {
            let fix = failure.extensionMissing
                ? "Make sure MtpMount is in Applications and allowed in System Settings > General > "
                  + "Login Items & Extensions."
                : "Open Settings (⌘,) and click Reset Locations. If that doesn't help, click Reinstall Helper."
            Notice(symbol: "exclamationmark.triangle.fill", tint: .red,
                   title: "Couldn't show “\(failure.name)” in Finder",
                   detail: compact ? "macOS refused to add it to Finder."
                                   : "MtpMount opened the device, but macOS refused to add it to Finder. " + fix) {
                if failure.extensionMissing {
                    Button("Open System Settings") { controller.openExtensionSettings() }
                } else {
                    Button("Settings…") { openSettings(); NSApp.activate() }
                }
            }
        }
    }
}

/// One storage area, with its own Show in Finder action.
private struct DeviceRowView: View {
    @EnvironmentObject var controller: DomainController
    let row: DeviceRow
    var compact: Bool = false
    @State private var upload: UploadStatus?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: row.connected ? "externaldrive.fill" : "externaldrive")
                .foregroundStyle(row.connected ? Color.accentColor : Color.secondary)
                .font(compact ? .body : .title3)
                .accessibilityHidden(true)
            // Read as one element; the button stays separate.
            VStack(alignment: .leading, spacing: 1) {
                Text(row.name).fontWeight(.medium)
                    .fixedSize(horizontal: false, vertical: true)
                if let upload, row.connected {
                    UploadProgress(status: upload)
                } else if !compact || row.state == .finderRefused {
                    Text(status)
                        .font(.callout)
                        .foregroundStyle(row.state == .finderRefused ? Color.red : Color.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer()
            Button("Show in Finder") { Task { await controller.showInFinder(row) } }
                .controlSize(compact ? .small : .regular)
                .disabled(!row.connected)
                .accessibilityLabel("Show \(row.name) in Finder")
        }
        // Not part of refresh(): that waits for the helper, which is busy
        // during an upload.
        .task(id: row) {
            while !Task.isCancelled {
                upload = row.connected ? controller.uploadStatus(row.key) : nil
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var status: String {
        switch row.state {
        case .connected: "Connected"
        case .notConnected: "Not connected"
        case .addingToFinder: "Adding to Finder…"
        case .finderRefused: "Couldn't add to Finder"
        }
    }
}

// MARK: - Settings

private struct SettingsView: View {
    @EnvironmentObject var controller: DomainController
    @Environment(\.openWindow) private var openWindow
    @AppStorage(UploadPanel.enabledKey) private var showUploadWindow = true
    @State private var confirmReset = false
    @State private var confirmUninstall = false
    @State private var working = false

    var body: some View {
        Form {
            Section {
                Toggle("Show a window while files are copied to a device", isOn: $showUploadWindow)
            }
            Section("Troubleshooting") {
                action("Finder shows old contents", "Refresh Finder") { await controller.signalAll() }
                LabeledContent("MtpMount isn't allowed in Finder") {
                    Button("Open System Settings") { controller.openExtensionSettings() }
                }
                LabeledContent {
                    Button("Reset Locations…") { confirmReset = true }
                } label: {
                    Text("A device doesn't show in Finder")
                    Text("Removes its location and adds it again.")
                }
                action(controller.agentLoaded ? "The helper is installed" : "The helper isn't installed",
                       "Reinstall Helper") { await controller.reinstallHelper() }
                LabeledContent("Something else is wrong") {
                    Button("Show Log") { openWindow(id: "log") }
                }
                if working {
                    ProgressView().controlSize(.small)
                } else if let message = controller.message {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                }
            }
            Section {
                LabeledContent {
                    Button("Uninstall…", role: .destructive) { confirmUninstall = true }
                } label: {
                    Text("Remove MtpMount")
                    Text("Removes the helper, the Finder locations and all settings.")
                }
            }
        }
        .formStyle(.grouped)
        .disabled(working)
        .frame(width: 480)
        .confirmationDialog("Reset the Finder locations?", isPresented: $confirmReset) {
            Button("Reset Locations", role: .destructive) { run { await controller.reset() } }
        } message: {
            Text("Downloaded copies are discarded. Files that aren't on the device yet are kept in a folder on your Mac.")
        }
        .confirmationDialog("Uninstall MtpMount?", isPresented: $confirmUninstall) {
            Button("Uninstall", role: .destructive) { run { await controller.uninstall() } }
        } message: {
            Text("This removes its helper, Finder locations and settings, and moves the app to the Trash. Files that aren't on the device yet are kept if macOS allows it, and shown in Finder.")
        }
    }

    private func action(_ label: String, _ button: String, _ work: @escaping () async -> Void) -> some View {
        LabeledContent(label) { Button(button) { run(work) } }
    }

    private func run(_ work: @escaping () async -> Void) {
        working = true
        Task {
            await work()
            working = false
        }
    }
}

// MARK: - Log

/// Recent log lines of the app, the helper and the Finder extension, read with
/// `log show`. Values the code doesn't mark public are shown as <private>.
private struct LogView: View {
    @State private var text = ""
    @State private var loading = false
    @State private var minutes = 60

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Show", selection: $minutes) {
                    Text("Last 15 minutes").tag(15)
                    Text("Last hour").tag(60)
                    Text("Last day").tag(24 * 60)
                }
                .fixedSize()
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button("Refresh") { Task { await load() } }
                    .disabled(loading)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .disabled(text.isEmpty)
            }
            .padding(10)
            Divider()
            ScrollViewReader { proxy in
                ScrollView([.vertical, .horizontal]) {
                    Text(text.isEmpty && !loading ? "Nothing logged in this period." : text)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(10)
                    Color.clear.frame(height: 1).id("end")
                }
                .onChange(of: text) { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
        .task(id: minutes) { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        text = await AppLog.recent(minutes: minutes)
    }
}

// MARK: - Menus

/// The windows are in the Window menu by themselves.
private struct AppCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About MtpMount") { showAboutPanel() }
        }
        CommandGroup(replacing: .newItem) { }   // no documents: drop New/Open
        CommandGroup(replacing: .help) {
            Link("MtpMount Help", destination: helpURL)
            Link("MtpMount on GitHub", destination: repoURL)
        }
    }
}

private func showAboutPanel() {
    let credits = NSMutableAttributedString(
        string: "Mounts MTP-over-USB devices as Finder locations.\n",
        attributes: [.font: NSFont.systemFont(ofSize: 11),
                     .foregroundColor: NSColor.secondaryLabelColor])
    credits.append(NSAttributedString(
        string: repoURL.absoluteString,
        attributes: [.font: NSFont.systemFont(ofSize: 11),
                     .link: repoURL,
                     .foregroundColor: NSColor.linkColor]))
    NSApp.orderFrontStandardAboutPanel(options: [
        .applicationName: "MtpMount",
        .applicationVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
        .version: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "",
        .credits: credits,
    ])
    NSApp.activate()
}

// MARK: - Notice

/// A status line: icon, title and an optional explanation/next step, read by
/// VoiceOver as one element.
private struct Notice<Actions: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String?
    @ViewBuilder var actions: () -> Actions

    init(symbol: String, tint: Color, title: String, detail: String?,
         @ViewBuilder actions: @escaping () -> Actions) {
        self.symbol = symbol
        self.tint = tint
        self.title = title
        self.detail = detail
        self.actions = actions
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .font(.title3)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                // Read as one element; the buttons stay separate, so
                // VoiceOver can reach them.
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).bold()
                    if let detail {
                        Text(detail).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
                actions()
            }
        }
    }
}

private extension Notice where Actions == EmptyView {
    init(symbol: String, tint: Color, title: String, detail: String?) {
        self.init(symbol: symbol, tint: tint, title: title, detail: detail) { EmptyView() }
    }
}
