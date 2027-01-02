// SPDX-License-Identifier: GPL-2.0-or-later
import AppKit
import FileProvider
import os

private let log = Logger(subsystem: MtpAgentConfig.logSubsystem, category: "app")

/// A storage location as the window shows it.
struct DeviceRow: Identifiable, Equatable {
    enum State: Equatable {
        case connected
        case notConnected
        /// Open in the helper, not yet in Finder.
        case addingToFinder
        /// Open in the helper, but macOS refused to add it to Finder.
        case finderRefused
    }

    var id: String { key }
    let key: String
    let name: String
    let state: State
    /// The user hasn't enabled this location in System Settings yet.
    let needsEnabling: Bool

    var connected: Bool { state == .connected }
}

/// macOS refused to add a location to Finder.
struct FinderFailure: Equatable {
    let name: String
    /// `NSFileProviderError.providerNotFound`: macOS doesn't see the extension.
    let extensionMissing: Bool
}

/// Installs the helper agent, keeps one File Provider domain per storage area, and
/// tracks the state the window shows.
@MainActor
final class DomainController: ObservableObject {
    @Published private(set) var rows: [DeviceRow] = []
    @Published private(set) var problem: AgentProblem = .none
    /// Attached cameras MtpMount leaves to Image Capture / Photos.
    @Published private(set) var ignoredDevices: [String] = []
    @Published private(set) var checked = false
    @Published private(set) var agentLoaded = false

    /// Bumped to ask the menu bar label, which can open windows, to bring the
    /// status window forward.
    @Published private(set) var windowRequests = 0
    /// The user has enabled the extension at some point. Until then the app
    /// guides them: it opens its window on launch and stays running after a
    /// background launch.
    @Published private(set) var extensionEnabledOnce =
        UserDefaults.standard.bool(forKey: enabledOnceKey)
    private static let enabledOnceKey = "extensionEnabledOnce"

    /// Folders with files that were not on the device yet when their location
    /// was removed.
    @Published private(set) var keptUploads: [URL] = []
    /// The system's upload progress for each location asked about. It is only
    /// updated while its manager is alive.
    private var uploads: [String: (manager: NSFileProviderManager, progress: Progress, stall: UploadStall)] = [:]

    /// Last result of a troubleshooting action.
    @Published var message: String?
    /// The agent is stopping the camera service for a busy device.
    @Published private(set) var releasing = false
    /// Why the last Release Device failed, while the device is still held.
    @Published private(set) var releaseError: String?
    /// A location macOS refused to add to Finder, while it stays refused.
    @Published private(set) var finderFailure: FinderFailure?

    /// Why the menu bar icon shows a warning, for VoiceOver. Nil if all is
    /// well. Same order as the notices.
    var attention: String? {
        if !isInApplicationsFolder { return "move the app to Applications" }
        if rows.contains(where: \.needsEnabling) { return "allow it in Finder" }
        switch problem {
        case .none: break
        case .agentUnavailable: return "the helper isn't running"
        case .needsUnlock: return "unlock the device"
        case .busy: return "a device is in use"
        case .error: return "a device couldn't be opened"
        }
        if finderFailure != nil { return "a device couldn't be shown in Finder" }
        return keptUploads.isEmpty ? nil : "some files weren't copied to the device"
    }

    /// When adding each location last failed. Adds are retried after
    /// `addRetryInterval`, not on every refresh.
    private var addFailures: [String: Date] = [:]
    private static let addRetryInterval: TimeInterval = 30

    private let statusClient = AgentStatusClient()
    /// Session per device last time we looked, to signal domains on changes.
    private var lastSessions: [String: String] = [:]
    private var onboarding = EnableOnboarding()
    private var detachedLocations = DetachedLocations()

    /// Where the app runs from. Outside /Applications (e.g. straight from the
    /// DMG, or translocated by Gatekeeper) the helper path would go stale.
    var isInApplicationsFolder: Bool {
        let path = Bundle.main.bundlePath
        return (path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory() + "/Applications/"))
            && !path.contains("/AppTranslocation/")
    }

    // MARK: - Helper agent (launchd)

    /// Path to the embedded helper executable.
    private var helperURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/\(MtpAgentConfig.agentExecutable)")
    }

    /// The per-user LaunchAgent plist we install for the helper.
    private var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(MtpAgentConfig.agentLabel).plist")
    }

    private var launchdTarget: String { "gui/\(getuid())/\(MtpAgentConfig.agentLabel)" }

    /// The LaunchAgent plist for the helper at its current location.
    private func launchAgentPlist() throws -> Data {
        let plist: [String: Any] = [
            "Label": MtpAgentConfig.agentLabel,
            "ProgramArguments": [helperURL.path],
            "MachServices": [MtpAgentConfig.machServiceName: true],
            "RunAtLoad": false,
            "ProcessType": "Adaptive",
            // Link the helper to the app so System Settings' "Allow in the
            // Background" lists it under the app's name and icon, not a bare
            // developer entry.
            "AssociatedBundleIdentifiers": [Bundle.main.bundleIdentifier ?? "no.synth.mtpmount"],
        ]
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    /// Install the helper as a launchd agent the classic way: write a per-user
    /// LaunchAgent plist and bootstrap it. launchd starts it on demand via its
    /// mach service. (SMAppService's BTM path refuses a non-sandboxed helper
    /// here, so we drive launchd directly: the app is non-sandboxed.)
    ///
    /// Idempotent: if the installed plist already points at this app's helper
    /// and the job is loaded, nothing happens, so a running agent (and any
    /// transfer in flight) is left alone. `force` reinstalls unconditionally.
    func registerAgent(force: Bool = false) async {
        let data: Data
        do {
            data = try launchAgentPlist()
        } catch {
            log.error("encoding LaunchAgent plist failed: \(error.logDescription, privacy: .public)")
            return
        }
        let upToDate = (try? Data(contentsOf: launchAgentURL)) == data
        let loaded = await Self.launchctl(["print", launchdTarget]).0 == 0
        if upToDate && loaded && !force {
            agentLoaded = true
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: launchAgentURL.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try data.write(to: launchAgentURL)
        } catch {
            log.error("writing LaunchAgent plist failed: \(error.logDescription, privacy: .public)")
            message = "Couldn't install the helper: \(error.localizedDescription)"
            await refreshAgentStatus()
            return
        }
        // Only now (plist changed, e.g. the app moved, or forced) restart the job.
        if loaded {
            _ = await Self.launchctl(["bootout", launchdTarget])
            await waitUntilUnloaded()
        }
        var (code, out) = await bootstrapAgent()
        if code == Self.bootstrapIOError {
            // launchd was still removing the old job.
            try? await Task.sleep(for: .seconds(1))
            (code, out) = await bootstrapAgent()
        }
        log.notice("agent bootstrap exit=\(code) \(out, privacy: .public)")
        await refreshAgentStatus()
    }

    /// launchctl's exit code when the job is still there: "Bootstrap failed:
    /// 5: Input/output error".
    private static let bootstrapIOError: Int32 = 5

    private func bootstrapAgent() async -> (Int32, String) {
        await Self.launchctl(["bootstrap", "gui/\(getuid())", launchAgentURL.path])
    }

    /// `bootout` returns before launchd has removed the job, and bootstrapping
    /// it again until then fails. Wait up to 5 s for it to go.
    private func waitUntilUnloaded() async {
        for _ in 0..<50 {
            if await Self.launchctl(["print", launchdTarget]).0 != 0 { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        log.notice("the old helper job is still loaded after 5 s; bootstrapping anyway")
    }

    func reinstallHelper() async {
        message = nil
        await registerAgent(force: true)
        await refresh()
        if message == nil {
            message = agentLoaded ? "The helper is reinstalled." : "Couldn't start the helper. The log can tell why."
        }
    }

    func unregisterAgent() async {
        _ = await Self.launchctl(["bootout", launchdTarget])
        try? FileManager.default.removeItem(at: launchAgentURL)
        await refreshAgentStatus()
    }

    func refreshAgentStatus() async {
        agentLoaded = await Self.launchctl(["print", launchdTarget]).0 == 0
    }

    /// Run /bin/launchctl off the main actor and return (exitCode, combinedOutput).
    private nonisolated static func launchctl(_ args: [String]) async -> (Int32, String) {
        await run("/bin/launchctl", args)
    }

    /// Run a tool off the main actor and return (exitCode, combinedOutput).
    private nonisolated static func run(_ tool: String, _ args: [String]) async -> (Int32, String) {
        await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: tool)
            p.arguments = args
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            do {
                try p.run()
                // Drain before waiting: a full pipe would block launchctl forever.
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
            } catch {
                return (-1, "\(tool) failed: \(error.localizedDescription)")
            }
        }.value
    }

    // MARK: - Domains

    /// Install the helper and reconcile the storage locations. Keep downloaded
    /// files and pending uploads for storage areas that are still present.
    func register() async {
        await registerAgent()
        await refresh()
    }

    /// Ask the agent which devices are attached, add a domain for each new
    /// one, remove domains of older versions, and update the window's rows.
    /// Guards against overlapping refreshes: several surfaces (menu bar label,
    /// popover, window) drive this on their own schedules.
    private var refreshing = false
    /// Set once we've reinstalled a stale helper, so we don't loop if the
    /// on-disk helper somehow stays out of date.
    private var staleHelperHandled = false
    /// Refreshes in a row that couldn't reach a loaded helper.
    private var unreachableCount = 0
    /// The problem last logged, to log changes only.
    private var loggedProblem: AgentProblem = .none
    /// The last status request got no answer in time.
    private var helperSlow = false

    /// The system keeps the metadata of items it has seen and doesn't ask
    /// for it again. When the extension starts to report it differently,
    /// have the system fetch every item again, once.
    private func reimportIfItemFormatChanged(_ domains: [NSFileProviderDomain]) async {
        let key = "itemMetadataFormat"
        guard UserDefaults.standard.integer(forKey: key) < FP.itemMetadataFormat else { return }
        for domain in domains {
            do {
                try await NSFileProviderManager(for: domain)?.reimportItems(below: .rootContainer)
                log.notice("fetching the items of \(domain.identifier.rawValue, privacy: .public) again")
            } catch {
                log.error("reimporting \(domain.identifier.rawValue, privacy: .public) failed: \(error.logDescription, privacy: .public)")
            }
        }
        UserDefaults.standard.set(FP.itemMetadataFormat, forKey: key)
    }

    func refresh() async {
        if refreshing { return }
        refreshing = true
        let firstTime = !checked
        defer {
            refreshing = false
            let kept = KeptUploads.shared.folders
            // Tell at once about new ones, whoever kept them.
            if !firstTime, !Set(kept).isSubset(of: keptUploads) { requestWindow() }
            if kept != keptUploads { keptUploads = kept }
        }
        let overview = await statusClient.overview()
        if case .failure(let error) = overview, error is AgentStatusClient.NoAnswer {
            // Busy, not gone: keep what we have, and try again next time.
            if !helperSlow {
                helperSlow = true
                log.notice("the helper didn't answer in \(Int(AgentStatusClient.overviewTimeout)) s; keeping the last status")
            }
            return
        }
        if helperSlow {
            helperSlow = false
            log.notice("the helper answers again")
        }
        var domains: [NSFileProviderDomain]
        do {
            domains = try await NSFileProviderManager.domains()
        } catch {
            // Without the list, adding would duplicate and removing would guess.
            log.error("listing Finder locations failed: \(error.logDescription, privacy: .public)")
            return
        }

        for stale in domains where FP.legacyDomainIdentifiers.contains(stale.identifier.rawValue) {
            log.info("removing old domain \(stale.identifier.rawValue, privacy: .public)")
            do {
                try await NSFileProviderManager.remove(stale)
            } catch {
                log.error("removing old domain failed: \(error.logDescription, privacy: .public)")
            }
        }
        domains.removeAll { FP.legacyDomainIdentifiers.contains($0.identifier.rawValue) }
        await reimportIfItemFormatChanged(domains)

        let attached: [DeviceStatus]
        let agentResponsive: Bool
        var runningAgentVersion = ""
        switch overview {
        case .failure(let error):
            attached = []
            agentResponsive = false
            ignoredDevices = []
            problem = .agentUnavailable
            // A helper that runs but can't be reached: for example, its files
            // were replaced while it ran (an update), so its signature no
            // longer checks out. Only a fresh process fixes that.
            await refreshAgentStatus()
            unreachableCount = agentLoaded ? unreachableCount + 1 : 0
            if unreachableCount >= 2, !staleHelperHandled {
                staleHelperHandled = true
                unreachableCount = 0
                log.notice("the helper is loaded but can't be reached (\(error.logDescription, privacy: .public)); reinstalling it")
                await registerAgent(force: true)
                Task { try? await Task.sleep(for: .seconds(1)); await refresh() }
                return
            }
        case .success(let o):
            unreachableCount = 0
            attached = o.devices
            agentResponsive = true
            runningAgentVersion = o.agentVersion
            ignoredDevices = o.ignoredDevices
            problem = AgentProblem(o)
            if o.owner?.isCameraService != true { releaseError = nil }
        }

        if problem != loggedProblem {
            loggedProblem = problem
            log.notice("status: \(self.problem.logDescription, privacy: .public)")
        }

        // A stale helper (an old binary still bootstrapped after an app update)
        // reports a different version than the app. Reinstall it once to load
        // the new binary; the next refresh then sees a matching version.
        if agentResponsive, !staleHelperHandled,
           !runningAgentVersion.isEmpty, runningAgentVersion != MtpAgentConfig.bundleVersion {
            staleHelperHandled = true
            log.notice("helper is version \(runningAgentVersion, privacy: .public) but app is \(MtpAgentConfig.bundleVersion, privacy: .public); reinstalling the helper")
            await registerAgent(force: true)
            // Ask the new helper soon; the old one's answer is stale.
            Task { try? await Task.sleep(for: .seconds(1)); await refresh() }
            return
        }

        var failure: FinderFailure?
        for device in attached where !domains.contains(where: { $0.identifier.rawValue == device.key }) {
            if let failed = addFailures[device.key], Date().timeIntervalSince(failed) < Self.addRetryInterval {
                failure = failure ?? finderFailure
                continue
            }
            do {
                log.notice("adding domain \(device.key, privacy: .public) for \(device.name, privacy: .public)")
                let domain = FP.domain(forDevice: device.key, name: device.name)
                try await NSFileProviderManager.add(domain)
                domains.append(domain)
                addFailures[device.key] = nil
            } catch {
                log.error("adding domain \(device.key, privacy: .public) failed: \(error.logDescription, privacy: .public)")
                addFailures[device.key] = Date()
                let ns = error as NSError
                failure = FinderFailure(name: device.name,
                                        extensionMissing: ns.domain == NSFileProviderErrorDomain
                                            && ns.code == NSFileProviderError.providerNotFound.rawValue)
            }
        }
        let attachedKeys = Set(attached.map(\.key))
        addFailures = addFailures.filter { attachedKeys.contains($0.key) }
        finderFailure = failure

        // A disconnected device's location is removed (the agent does this in
        // real time; this reconciles the case where it was unplugged while the
        // app was closed, or the helper's own removal was refused). Only when
        // the helper answered -- an unavailable helper doesn't mean every
        // device is gone -- and no device is busy: a busy device is still
        // plugged in, but the helper can't name it until it opens it.
        if agentResponsive && !problem.keepsLocations {
            let detached = Set(domains.filter { FP.locationKey(of: $0) != nil }.map(\.identifier.rawValue))
                .subtracting(attachedKeys)
            let overdue = detachedLocations.update(detached, now: Date())
            // The helper starts the app this way when it can't do it itself.
            let asked = CommandLine.arguments.contains(MtpAgentConfig.syncDomainsArgument)
            for domain in domains where (asked ? detached : overdue).contains(domain.identifier.rawValue) {
                log.notice("removing location for detached device \(domain.identifier.rawValue, privacy: .public)")
                do {
                    try await FP.removeKeepingUploads(domain)
                } catch {
                    log.error("removing \(domain.identifier.rawValue, privacy: .public) failed: \(error.logDescription, privacy: .public)")
                }
            }
            domains.removeAll { detached.contains($0.identifier.rawValue) }
        } else {
            _ = detachedLocations.update([], now: Date())
        }

        // Signal domains whose device session changed (attached, replugged,
        // lost) so Finder catches up, as a backup to the agent's own signal.
        let sessions = Dictionary(attached.map { ($0.key, $0.sessionID) }, uniquingKeysWith: { a, _ in a })
        if checked {
            for key in Set(sessions.keys).union(lastSessions.keys) where sessions[key] != lastSessions[key] {
                uploads[key] = nil   // the location may be a new one
                try? await FP.manager(forDevice: key)?.signalEnumerator(for: .workingSet)
            }
        }
        lastSessions = sessions

        let locations = domains.compactMap { domain in
            FP.locationKey(of: domain).map {
                EnableOnboarding.Location(key: $0, connected: sessions[$0] != nil,
                                          userEnabled: domain.userEnabled)
            }
        }
        let onboard = onboarding.update(locations, now: Date())
        let inFinder = domains.compactMap { domain -> DeviceRow? in
            guard let key = FP.locationKey(of: domain) else { return nil }
            return DeviceRow(key: key,
                             name: attached.first { $0.key == key }?.name ?? domain.displayName,
                             state: sessions[key] != nil ? .connected : .notConnected,
                             needsEnabling: onboard.needsEnabling.contains(key))
        }
        let keys = Set(inFinder.map(\.key))
        let notInFinder = attached.filter { !keys.contains($0.key) }.map {
            DeviceRow(key: $0.key, name: $0.name,
                      state: addFailures[$0.key] != nil ? .finderRefused : .addingToFinder, needsEnabling: false)
        }
        rows = (inFinder + notInFinder).sorted { ($0.connected ? 0 : 1, $0.name) < ($1.connected ? 0 : 1, $1.name) }
        uploads = uploads.filter { keys.contains($0.key) }
        checked = true

        if !extensionEnabledOnce, locations.contains(where: \.userEnabled) {
            extensionEnabledOnce = true
            UserDefaults.standard.set(true, forKey: Self.enabledOnceKey)
        }
        if onboard.prompt { requestWindow() }
        // Not awaited: fileproviderd may take a while, and refreshes must go on.
        for key in onboard.reveal {
            log.info("\(key, privacy: .public) enabled; opening it in Finder")
            Task { await revealWhenReady(key) }
        }
    }

    func requestWindow() { windowRequests += 1 }

    /// What is still to be sent to a location, or nil.
    func uploadStatus(_ key: String) -> UploadStatus? {
        if uploads[key] == nil, let manager = FP.manager(forDevice: key) {
            uploads[key] = (manager, manager.globalProgress(for: .uploading), UploadStall())
        }
        guard let progress = uploads[key]?.progress else { return nil }
        return uploads[key]?.stall.check(UploadStatus(progress), now: Date())
    }

    func dismissKeptUploads(_ folder: URL) {
        KeptUploads.shared.forget(folder)
        keptUploads = KeptUploads.shared.folders
    }

    /// After a background launch: true if the user still has to enable the
    /// extension for an attached device, so the app should stay and guide them.
    /// Waits out the grace period, as a just-added location reports itself
    /// not-enabled for a moment.
    func needsFirstEnable() async -> Bool {
        if extensionEnabledOnce || rows.isEmpty { return false }
        try? await Task.sleep(for: .seconds(onboarding.grace + 1))
        await refresh()
        return rows.contains(where: \.needsEnabling)
    }

    /// Remove every location, but keep the files that aren't on a device yet.
    /// Returns the names of those macOS refused to remove that way.
    private func removeLocations() async -> [String] {
        var failed: [String] = []
        do {
            for domain in try await NSFileProviderManager.domains() {
                do {
                    try await FP.removeKeepingUploads(domain)
                } catch {
                    log.error("removing \(domain.identifier.rawValue, privacy: .public) failed: \(error.logDescription, privacy: .public)")
                    failed.append(domain.displayName)
                }
            }
        } catch {
            log.error("listing Finder locations failed: \(error.logDescription, privacy: .public)")
            failed.append("the Finder locations")
        }
        return failed
    }

    /// Settings: purge every domain of this provider, reinstall the
    /// helper and re-add domains for the attached devices.
    func reset() async {
        let failed = await removeLocations()
        lastSessions = [:]
        addFailures = [:]
        uploads = [:]
        await registerAgent(force: true)
        await refresh()
        message = failed.isEmpty ? "The locations are reset."
            : "Couldn't reset \(failed.joined(separator: ", ")) without losing files that aren't on the device yet."
    }

    /// Stop the macOS camera service that holds a device, so the agent can
    /// open it.
    func releaseFromCameraService() async {
        guard !releasing else { return }
        releasing = true
        defer { releasing = false }
        let error = await statusClient.releaseFromCameraService()
        if let error {
            log.error("releasing the device failed: \(error.logDescription, privacy: .public)")
        }
        releaseError = error?.localizedDescription
        await refresh()
    }

    /// Ask the system to re-enumerate every device so changes show up.
    func signalAll() async {
        for row in rows {
            try? await FP.manager(forDevice: row.key)?.signalEnumerator(for: .workingSet)
        }
        message = "Finder is refreshing."
    }

    /// Uninstall: remove everything outside the bundle, move the app to the
    /// Trash and quit.
    func uninstall() async {
        let app = Bundle.main.bundleURL
        await removeEverythingButTheApp()
        do {
            let trashed = try await NSWorkspace.shared.recycle([app])[app] ?? app
            // Moving keeps the registration, now pointing into the Trash.
            await Self.unregisterFromSystem(trashed)
        } catch {
            log.error("moving the app to the Trash failed: \(error.logDescription, privacy: .public)")
            // All windows are closed, and the helper is gone.
            let alert = NSAlert()
            alert.messageText = "Move MtpMount to the Trash to finish"
            alert.informativeText = "Everything else is removed. macOS didn't let MtpMount move itself."
            alert.addButton(withTitle: "Show in Finder")
            NSApp.activate()
            alert.runModal()
            NSWorkspace.shared.activateFileViewerSelecting([app])
        }
        exit(0)
    }

    /// Remove everything MtpMount put outside its bundle: Finder locations, the
    /// helper, the extension's data, preferences, and the registration that
    /// keeps it listed under Login Items & Extensions. The caller must quit
    /// right after, or the app writes its preferences back.
    func removeEverythingButTheApp() async {
        // Without the app nothing can send the files, so a location that
        // can't be removed with its files kept goes anyway.
        if await !removeLocations().isEmpty {
            do {
                try await NSFileProviderManager.removeAllDomains()
            } catch {
                log.error("removeAllDomains failed: \(error.logDescription, privacy: .public)")
            }
        }
        // The list goes with the preferences, so show the folders now.
        let kept = KeptUploads.shared.folders
        if !kept.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(kept) }
        await unregisterAgent()
        rows = []

        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        let app = Bundle.main.bundleIdentifier ?? "no.synth.mtpmount"
        let fileProvider = "no.synth.mtpmount.fileprovider"
        let group = "\(MtpAgentConfig.teamID).no.synth.mtpmount"
        for path in ["Containers/\(fileProvider)", "Application Scripts/\(fileProvider)",
                     "Application Support/FileProvider/\(fileProvider)",
                     "Group Containers/\(group)", "Application Scripts/\(group)",
                     "Caches/\(app)", "HTTPStorages/\(app)", "Saved Application State/\(app).savedState"] {
            let url = library.appendingPathComponent(path)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                log.error("removing \(path, privacy: .public) failed: \(error.logDescription, privacy: .public)")
            }
        }
        NSApp.windows.forEach { $0.close() }
        // cfprefsd empties the file but leaves it behind.
        for domain in [app, MtpAgentConfig.agentLabel] {
            _ = await Self.run("/usr/bin/defaults", ["delete", domain])
            try? FileManager.default.removeItem(at: library.appendingPathComponent("Preferences/\(domain).plist"))
        }
        await Self.unregisterFromSystem(Bundle.main.bundleURL)
    }

    /// Drop the app and its extension from LaunchServices and PlugInKit.
    /// Without this, System Settings keeps listing the extension after the
    /// app is gone.
    private nonisolated static func unregisterFromSystem(_ app: URL) async {
        let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        let plugIns = app.appendingPathComponent("Contents/PlugIns")
        let appexes = (try? FileManager.default.contentsOfDirectory(at: plugIns, includingPropertiesForKeys: nil)) ?? []
        for appex in appexes where appex.pathExtension == "appex" {
            _ = await run("/usr/bin/pluginkit", ["-r", appex.path])
            _ = await run(lsregister, ["-u", appex.path])
        }
        _ = await run(lsregister, ["-u", app.path])
    }

    // MARK: - Shortcuts

    /// Open a device's folder in Finder.
    func showInFinder(_ row: DeviceRow) async {
        guard let manager = FP.manager(forDevice: row.key),
              let url = try? await manager.getUserVisibleURL(for: .rootContainer) else {
            NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/CloudStorage"))
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// Open a just-enabled device in Finder. Its location may take a moment to
    /// resolve; unlike Show in Finder, never fall back to the CloudStorage folder.
    private func revealWhenReady(_ key: String) async {
        for attempt in 1...3 {
            if let url = try? await FP.manager(forDevice: key)?.getUserVisibleURL(for: .rootContainer) {
                NSWorkspace.shared.open(url)
                return
            }
            if attempt < 3 { try? await Task.sleep(for: .seconds(1)) }
        }
        log.notice("\(key, privacy: .public) enabled but its location didn't resolve; not opening Finder")
    }

    /// The onboarding button. Before 15 there is no settings switch: Finder
    /// shows an Enable bar on the disabled location itself.
    func startEnabling() async {
        if #available(macOS 15, *) {
            openExtensionSettings()
        } else if let row = rows.first(where: \.needsEnabling) {
            await showInFinder(row)
        }
    }

    func openExtensionSettings() {
        // Before 15, extensions are under Privacy & Security, not Login Items.
        let pane = if #available(macOS 15, *) { "com.apple.LoginItems-Settings.extension" }
                   else { "com.apple.ExtensionsPreferences" }
        if let url = URL(string: "x-apple.systempreferences:\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}
