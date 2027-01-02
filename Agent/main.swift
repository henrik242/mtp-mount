// SPDX-License-Identifier: GPL-2.0-or-later
import FileProvider
import Foundation
import os

private let log = Logger(subsystem: MtpAgentConfig.logSubsystem, category: "agent")

final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    let service: AgentService

    init(service: AgentService) {
        self.service = service
    }

    func listener(_ listener: NSXPCListener,
                  shouldAcceptNewConnection conn: NSXPCConnection) -> Bool {
        conn.exportedInterface = NSXPCInterface(with: MtpAgentXPC.self)
        conn.exportedObject = service
        conn.resume()
        log.debug("accepted XPC connection from pid \(conn.processIdentifier)")
        return true
    }
}

// MARK: - File Provider domains

/// Keeps each storage area's File Provider domain in step with the agent. Creates
/// the domain of a newly seen area and signals it when its contents may
/// have changed. Creating a domain from this helper may be refused by the
/// system; then the app is launched in the background to do it.
enum Domains {
    private static var appLaunchPending = false

    static func handle(_ change: AgentService.DeviceChange) {
        switch change {
        case .opened(let status):
            log.notice("opened \(status.name, privacy: .public) as \(status.key, privacy: .public)")
            enqueue { await ensureDomain(status) }
        case .changed(let status):
            signal(status.key)
        case .lost(let key, let error):
            log.notice("lost \(key, privacy: .public) (\(error.rawValue)); removing its Finder location")
            enqueue { await removeDomain(key) }
        }
    }

    /// The last queued change. Only touched on the agent's device queue.
    private static var last: Task<Void, Never>?

    /// Add and remove domains one at a time: a device that is plugged in
    /// again must not find its old domain while that is being removed.
    private static func enqueue(_ change: @escaping () async -> Void) {
        last = Task { [last] in
            await last?.value
            await change()
        }
    }

    /// Remove a disconnected device's Finder location. The identifier is all
    /// that matters for removal, so the domain can be rebuilt from the key.
    private static func removeDomain(_ key: String) async {
        do {
            let kept = try await FP.removeKeepingUploads(FP.domain(forDevice: key, name: key))
            log.notice("removed domain \(key, privacy: .public)\(kept == nil ? "" : "; kept files that were not on the device yet", privacy: .public)")
            // The app tells the user where they are.
            if kept != nil { launchAppToSyncDomains() }
        } catch {
            log.notice("removing domain \(key, privacy: .public) from the helper failed (\(error.logDescription, privacy: .public)); asking the app")
            launchAppToSyncDomains()
        }
    }

    private static func ensureDomain(_ status: DeviceStatus) async {
        let domains = (try? await NSFileProviderManager.domains()) ?? []
        if domains.contains(where: { $0.identifier.rawValue == status.key }) {
            signal(status.key)
            resumeUploads(status.key)
            return
        }
        do {
            try await NSFileProviderManager.add(FP.domain(forDevice: status.key, name: status.name))
            log.notice("added domain \(status.key, privacy: .public)")
        } catch {
            log.notice("adding domain \(status.key, privacy: .public) from the helper failed (\(error.logDescription, privacy: .public)); asking the app")
            launchAppToSyncDomains()
        }
    }

    /// The system waits longer and longer after `.serverUnreachable`. Tell it
    /// that the device is back, once the failed request has been answered.
    private static func resumeUploads(_ key: String) {
        Task {
            try? await Task.sleep(for: .seconds(2))
            do {
                try await FP.manager(forDevice: key)?.signalErrorResolved(NSFileProviderError(.serverUnreachable))
            } catch {
                log.debug("signalErrorResolved(\(key, privacy: .public)) failed: \(error.logDescription, privacy: .public)")
            }
        }
    }

    private static func signal(_ key: String) {
        FP.manager(forDevice: key)?.signalEnumerator(for: .workingSet) { error in
            if let error {
                log.debug("signalEnumerator(\(key, privacy: .public)) failed: \(error.logDescription, privacy: .public)")
            }
        }
    }

    /// Open the containing app hidden and in the background; it adds domains
    /// for all attached devices and quits.
    private static func launchAppToSyncDomains() {
        DispatchQueue.main.async {
            guard !appLaunchPending, let app = containingApp() else { return }
            appLaunchPending = true
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = ["-g", "-j", "-a", app.path, "--args", MtpAgentConfig.syncDomainsArgument]
            do { try open.run() } catch {
                log.error("launching the app failed: \(error.logDescription, privacy: .public)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { appLaunchPending = false }
        }
    }

    /// The .app bundle this helper lives in (…/MtpMount.app/Contents/MacOS/agent).
    private static func containingApp() -> URL? {
        guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let app = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return app.pathExtension == "app" ? app : nil
    }
}

// MARK: - Entry point

// Our own PTP/MTP implementation over IOUSBHost.
log.notice("mtpmount-agent \(MtpAgentConfig.bundleVersion, privacy: .public) starting; vending \(MtpAgentConfig.machServiceName, privacy: .public)")

let bus: MtpBus = NativeMtpBus()
let service = AgentService(bus: bus)
service.knownDevices = KnownDevices(defaults: .standard)   // the helper's domain is its bundle id

// Device opened / changed on the device / lost: keep its domain and Finder in step.
service.onChange = { Domains.handle($0) }

// A device handle that couldn't be released safely is abandoned; only a fresh
// process can open the device again. launchd restarts us on the next request.
service.onUnsafeClose = {
    log.error("exiting so launchd can restart the agent with a clean USB state")
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(0) }
}

// Pick up changes devices report while connected (e.g. a new photo).
service.startEventPolling()

// Notice plug/unplug as it happens instead of on the next failing request.
let usbMonitor = UsbMonitor { service.usbDevicesChanged() }
usbMonitor.start()
service.usbDevicesChanged()   // open devices that are already attached

let delegate = ListenerDelegate(service: service)
let listener = NSXPCListener(machServiceName: MtpAgentConfig.machServiceName)
// Reject any peer that isn't our team-signed extension or app before the
// delegate ever sees it.
listener.setConnectionCodeSigningRequirement(MtpAgentConfig.clientRequirement)
listener.delegate = delegate
listener.resume()

dispatchMain()
