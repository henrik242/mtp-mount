// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import os

private let log = Logger(subsystem: MtpAgentConfig.logSubsystem, category: "agent")

/// Owns every attached MTP device and vends them over XPC.
///
/// All device work runs on one serial queue: the USB transport is not
/// thread-safe, and device events for all devices are delivered while
/// pumping it. Devices are opened when they're attached (USB
/// hotplug) or when a request finds them; a device's session is dropped only
/// when its transport fails, so unplug/replug recovers without restarting the
/// agent while ordinary refusals (name collision, unsupported operation, …)
/// keep the session.
final class AgentService: NSObject, MtpAgentXPC {
    /// How long a failed scan for devices is reused before probing USB again,
    /// so a burst of Finder requests for a detached device doesn't hammer USB.
    static let rescanInterval: TimeInterval = 2
    static let journalLimit = 5_000
    /// The camera service takes the interface while the helper restarts (an
    /// update, Reset). Devices it holds this soon after start were most likely
    /// ours a moment ago, so they are released without a click. So are devices
    /// the helper opened before (`knownDevices`). Once per attachment.
    static let autoReleaseWindow: TimeInterval = 30

    private let queue: DispatchQueue
    private let bus: MtpBus
    private let now: () -> Date
    /// Names an attached device that's a PTP still-image camera (no MTP
    /// interface) from its USB descriptors, or nil. Injectable for tests.
    private let ptpCameraName: (_ vendor: UInt16, _ product: UInt16) -> String?
    /// Distinguishes this agent process, so session ids never repeat across restarts.
    private let instance = UUID().uuidString.prefix(8)
    private let started: Date
    /// USB locations released without a click since the device was attached.
    private var autoReleased: Set<UInt64> = []
    private var epoch = 0
    private var lastScan: Date?
    /// What the last scan found attached.
    private var lastAttached: [RawDeviceInfo] = []
    /// Why the last scan couldn't list devices, if it couldn't.
    private var scanProblem: MtpError?
    /// Why the last scan couldn't open each attached device, by USB location.
    private var openFailures: [UInt64: MtpError] = [:]
    /// The failures logged for each USB location since it last opened. A held
    /// device fails on every scan, sometimes for two reasons in turn; each
    /// reason is logged once.
    private var loggedFailures: [UInt64: Set<String>] = [:]
    /// The problem to report: a scan failure, else a device the camera
    /// service holds (so the app offers to release it), else any busy device,
    /// else any other.
    private var problem: MtpError? {
        if let scanProblem { return scanProblem }
        let all = openFailures.sorted { $0.key < $1.key }.map(\.value)
        return all.first { $0.owner?.isCameraService == true }
            ?? all.first { $0.kind == .deviceBusy }
            ?? all.first
    }
    /// Attached cameras (not file devices), by location, with their names.
    /// They aren't opened again until they're detached.
    private var ignored: [UInt64: String] = [:]
    /// Which `ignored` entries are there because the device's USB descriptors
    /// say "PTP camera" (vs. a DCF-only storage found by opening it). These are
    /// re-checked each scan, so a phone leaving PTP mode is noticed without a
    /// replug; DCF cameras stay put until detached (opening them is expensive).
    private var ptpCameras: Set<UInt64> = []
    private var devices: [String: OpenDevice] = [:]
    private var locations: [String: Location] = [:]
    private var interrupted: [String: Interrupted] = [:]
    private var eventTimer: DispatchSourceTimer?

    /// Called on the device queue for each affected File Provider domain.
    var onChange: ((DeviceChange) -> Void)?
    /// Called when a device couldn't be released safely; the process should
    /// exit so launchd can start a fresh agent that can open it again.
    var onUnsafeClose: (() -> Void)?
    /// Stops the macOS camera service holding a device; true if it was signalled.
    var stopCameraService: (UsbOwner) -> Bool = { CameraService.stop($0) }
    /// Devices the helper has opened. The camera service is stopped for them
    /// on each attach. In memory unless the caller gives it storage.
    var knownDevices = KnownDevices(defaults: nil)
    /// How many times to try to open a device the camera service let go of.
    var releaseAttempts = 8
    /// The wait between those tries.
    var releaseRetryDelay: TimeInterval = 0.25
    /// A phone that the camera service let go of often asks the user to allow
    /// access first, and reports no storage until then. How many more tries
    /// it gets, and the wait between them.
    var permissionAttempts = 15
    var permissionRetryDelay: TimeInterval = 1

    enum DeviceChange: Equatable {
        case opened(DeviceStatus)
        case changed(DeviceStatus)
        case lost(key: String, error: MtpFailure)
    }

    init(bus: MtpBus,
         queue: DispatchQueue = DispatchQueue(label: "no.synth.mtpmount.agent.mtp"),
         now: @escaping () -> Date = Date.init,
         ptpCameraName: @escaping (UInt16, UInt16) -> String? = UsbClass.ptpCameraName) {
        self.bus = bus
        self.queue = queue
        self.now = now
        self.ptpCameraName = ptpCameraName
        started = now()
    }

    // MARK: - Devices

    struct KnownFolder: Equatable {
        let storageID: UInt32
        let parent: UInt32
        let name: String

        init(storageID: UInt32, parent: UInt32, name: String) {
            self.storageID = storageID
            self.parent = parent == PTP.all ? MtpAgentConfig.rootParent : parent
            self.name = name
        }

        init(_ entry: MtpEntry) {
            self.init(storageID: entry.storageID, parent: entry.parentID, name: entry.name)
        }
    }

    /// A location whose session failed. It stays in Finder while its device
    /// is plugged in.
    private struct Interrupted {
        let usbLocation: UInt64
        let error: MtpFailure
        let folders: [UInt32: KnownFolder]
    }

    /// One open device and its change journal.
    private final class OpenDevice {
        enum Change { case updated(UInt32), deleted(UInt32, storageID: UInt32?), rescan }

        let key: String
        let raw: RawDeviceInfo
        let device: MtpDevice
        let sessionID: String
        /// The area that keeps the device's own key and name: the lowest
        /// storage ID at open, which is internal storage on Android. A card
        /// that is present or not at connect time doesn't move it, so its
        /// Finder location, cache and pending uploads stay put.
        let primaryStorageID: UInt32?
        /// ObjectRemoved carries only a handle. With more than one storage,
        /// remember which one Finder saw it on, without caching any metadata.
        private(set) var storageOfHandle: [UInt32: UInt32] = [:]
        var journal: [(seq: UInt64, change: Change)] = []
        var changeSeq: UInt64 = 0
        /// Positions at or below this are no longer covered by the journal.
        var journalFloor: UInt64 = 0
        var names = FolderNames()
        /// Folders as last read, to see if a new session has the same handles.
        var folders: [UInt32: KnownFolder] = [:]
        let now: () -> Date

        init(key: String, raw: RawDeviceInfo, device: MtpDevice, sessionID: String, now: @escaping () -> Date) {
            self.key = key
            self.raw = raw
            self.device = device
            self.sessionID = sessionID
            self.now = now
            primaryStorageID = device.storages.map(\.id).min()
        }

        func remember(_ id: UInt32, on storageID: UInt32) {
            if device.storages.count > 1 { storageOfHandle[id] = storageID }
        }

        func forget(_ id: UInt32) -> UInt32? { storageOfHandle.removeValue(forKey: id) }

        func forgetStorages(except ids: Set<UInt32>) {
            storageOfHandle = storageOfHandle.filter { ids.contains($0.value) }
        }

        func record(_ change: Change) {
            changeSeq += 1
            journal.append((changeSeq, change))
            if journal.count > AgentService.journalLimit {
                let dropped = journal.count - AgentService.journalLimit
                journalFloor = journal[dropped - 1].seq
                journal.removeFirst(dropped)
            }
        }
    }

    /// One Finder location. All requests in it are scoped to one storage,
    /// including operations that use only a handle on the wire.
    /// Requests that read an object also record its storage and name (see
    /// `OpenDevice`).
    private struct Location {
        let open: OpenDevice
        let storageID: UInt32
        let key: String
        let name: String
        var device: MtpDevice { open.device }

        var status: DeviceStatus {
            DeviceStatus(key: key, name: name, serial: device.serialNumber(),
                         sessionID: open.sessionID, changeSeq: open.changeSeq)
        }

        func existing(_ id: UInt32) throws -> MtpEntry {
            guard let entry = try device.metadata(id: id), entry.storageID == storageID else {
                throw MtpError(.noSuchObject, "No such object on this storage.")
            }
            open.remember(id, on: storageID)
            open.names.update(entry)
            if entry.isFolder { open.folders[id] = .init(entry) }
            return entry
        }

        func list(parent: UInt32) throws -> [MtpEntry] {
            // GetObjectInfo can report either root sentinel. Never let a
            // foreign parent through to an upload or MoveObject.
            let parent = parent == PTP.all ? MtpAgentConfig.rootParent : parent
            if parent != MtpAgentConfig.rootParent, try !existing(parent).isFolder {
                throw MtpError(.noSuchObject, "The parent isn't a folder.")
            }
            let started = open.now()
            let entries = try device.list(storageID: storageID, parent: parent)
            for entry in entries {
                open.remember(entry.id, on: storageID)
                if entry.isFolder { open.folders[entry.id] = .init(entry) }
            }
            open.names.set(entries, in: .init(storageID: storageID, parent: parent),
                           started: started, finished: open.now())
            return entries
        }

        /// FAT/exFAT and many Android filesystems compare names case-insensitively.
        func checkNameFree(_ name: String, in parent: UInt32, excluding: UInt32? = nil) throws {
            let folder = FolderNames.Folder(storageID: storageID, parent: parent)
            open.names.expire(at: open.now())
            if open.names.isListed(folder) {
                do {
                    for id in open.names.unread { try reread(id) }
                } catch where !MtpError(error).kind.isTransport {
                    // An object the device won't describe, maybe in another
                    // folder. It must not block this one.
                    open.names.removeAll()
                }
            }
            if !open.names.isListed(folder) { _ = try list(parent: parent) }
            while let id = open.names.object(named: name, in: folder, excluding: excluding) {
                // The listing can be out of date: refuse only what is there now.
                // Each turn refuses or drops `id`, so this ends.
                try reread(id)
                if open.names.isNamed(id, name, in: folder) {
                    throw MtpError(.nameCollision, "“\(name)” already exists in that folder.")
                }
            }
        }

        private func reread(_ id: UInt32) throws {
            if let entry = try device.metadata(id: id) { open.names.update(entry) } else { open.names.remove(id) }
        }

        /// Change something on the device. After a failure its state is
        /// unknown, so the names are read again.
        func write<T>(_ body: () throws -> T) throws -> T {
            do {
                return try body()
            } catch {
                open.names.removeAll()
                throw error
            }
        }

        /// A new object, whose name later checks must see.
        func rememberCreated(_ id: UInt32, name: String, in parent: UInt32, isFolder: Bool) {
            guard id != 0 else {
                // The device didn't say which object it made.
                open.names.removeAll()
                return
            }
            open.remember(id, on: storageID)
            if isFolder { open.folders[id] = .init(storageID: storageID, parent: parent, name: name) }
            open.names.update(MtpEntry(id: id, parentID: parent, storageID: storageID, name: name,
                                       size: 0, isFolder: isFolder, modified: 0))
        }

        func deleteTree(_ id: UInt32, recursive: Bool) throws {
            let entry = try existing(id)
            if entry.isFolder {
                let children = try device.list(storageID: storageID, parent: id)
                if !recursive && !children.isEmpty {
                    throw MtpError(.directoryNotEmpty, "The folder “\(entry.name)” is not empty.")
                }
                for child in children { try deleteTree(child.id, recursive: true) }
            }
            try write { try device.delete(id: id) }
            open.names.remove(id)
            open.folders[id] = nil
        }
    }

    private func locations(for open: OpenDevice) -> [Location] {
        locations.values.filter { $0.open === open }
    }

    /// Reconcile storage changes without closing the USB session or removing
    /// another area's domain (which could have pending uploads).
    private func syncLocations(_ open: OpenDevice, storageChanged: Bool = false) {
        let storages = open.device.storages
        let ids = Set(storages.map(\.id))
        let mounted = locations(for: open)
        // A locked phone or a USB mode change can report no storage for a
        // moment. Keep the locations (and their pending uploads) until the
        // session itself fails.
        if ids.isEmpty && !mounted.isEmpty {
            log.notice("\(open.key, privacy: .public) reported no storage; keeping its locations")
            if storageChanged { open.record(.rescan) }
            return
        }
        let removed = mounted.filter { !ids.contains($0.storageID) }
        // Even without a StoreRemoved event, an old anchor must expire if
        // the slot later comes back with the same storage ID.
        if storageChanged || !removed.isEmpty { open.record(.rescan) }
        if removed.isEmpty && mounted.count == ids.count { return }
        for location in removed {
            locations[location.key] = nil
            onChange?(.lost(key: location.key, error: .noDevice))
        }
        if !removed.isEmpty { open.forgetStorages(except: ids) }
        let deviceName = open.device.deviceName() ?? "MTP Device"
        var names = Set(locations(for: open).map { $0.name.lowercased() })
        for storage in storages {
            let primary = storage.id == open.primaryStorageID
            let key = primary ? open.key : DeviceKey.storage(storage.id, on: open.key)
            guard locations[key] == nil else { continue }
            let name = Self.locationName(storage.name, primary: primary, deviceName: deviceName, taken: names)
            names.insert(name.lowercased())
            let location = Location(open: open, storageID: storage.id, key: key, name: name)
            locations[key] = location
            // `settleInterrupted` reports the others: uploads must not go on
            // before the handles are checked.
            if interrupted[key] == nil { onChange?(.opened(location.status)) }
        }
    }

    /// The Finder name of a storage area: the device name for the primary area,
    /// else "Device - Label". A clash gets " 2", " 3", as Finder does.
    static func locationName(_ label: String, primary: Bool, deviceName: String, taken: Set<String>) -> String {
        let label = label.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let base = primary ? deviceName : "\(deviceName) - \(label)"
        var name = base
        var n = 2
        while taken.contains(name.lowercased()) {
            name = "\(base) \(n)"
            n += 1
        }
        return name
    }

    /// Open every attached device that isn't open yet. Rate-limited unless forced.
    private func scan(force: Bool = false) {
        if !force, let last = lastScan, now().timeIntervalSince(last) < Self.rescanInterval { return }
        lastScan = now()
        scanProblem = nil
        openFailures = [:]
        let attached: [RawDeviceInfo]
        do {
            attached = try bus.detect()
        } catch {
            scanProblem = MtpError(error)
            return
        }
        lastAttached = attached
        let attachedLocations = Set(attached.map(\.location))
        // Re-read the descriptors of devices we left to Image Capture as PTP
        // cameras (cheap, no open). One that no longer looks like a camera --
        // a phone switched from "Photos"/PTP to "File transfer" -- drops out of
        // the ignore set and is opened below, without waiting for a replug.
        for raw in attached where ptpCameras.contains(raw.location) {
            if ptpCameraName(raw.vendor, raw.product) == nil {
                ignored[raw.location] = nil
                ptpCameras.remove(raw.location)
            }
        }
        ignored = ignored.filter { attachedLocations.contains($0.key) }
        loggedFailures = loggedFailures.filter { attachedLocations.contains($0.key) }
        autoReleased = autoReleased.intersection(attachedLocations)
        ptpCameras = ptpCameras.intersection(attachedLocations)
        let openLocations = Set(devices.values.map(\.raw.location))
        for raw in attached where !openLocations.contains(raw.location) && ignored[raw.location] == nil {
            // A PTP still-image camera (or a phone in "Photos"/PTP mode) can't
            // be opened as an MTP file device, and claiming it only keeps Image
            // Capture and Photos from it. Recognise it from its USB descriptors
            // and leave it alone, before any backend opens (and claims) it.
            if let camera = ptpCameraName(raw.vendor, raw.product) {
                log.info("leaving PTP camera alone (no MTP interface): \(camera, privacy: .public)")
                ignored[raw.location] = camera
                ptpCameras.insert(raw.location)
                continue
            }
            let device: MtpDevice
            do {
                device = try bus.open(raw)
            } catch {
                let e = MtpError(error)
                if e.kind == .notFileDevice {
                    ignored[raw.location] = e.message
                    continue
                }
                openFailures[raw.location] = e
                if loggedFailures[raw.location, default: []].insert(e.message).inserted {
                    log.error("opening \(raw.logName, privacy: .public) failed: \(e.message, privacy: .public)")
                }
                continue
            }
            if loggedFailures.removeValue(forKey: raw.location) != nil {
                log.notice("opened \(raw.logName, privacy: .public) after the earlier failure")
            }
            let key = DeviceKey.make(serial: device.serialNumber(), vendor: raw.vendor, product: raw.product)
            guard devices[key] == nil else {
                // The same device seen twice (e.g. at a new location before the
                // old one was noticed as gone): keep the existing session.
                device.close()
                continue
            }
            epoch += 1
            let open = OpenDevice(key: key, raw: raw, device: device, sessionID: "\(instance)-\(epoch)", now: now)
            devices[key] = open
            knownDevices.remember(raw)
            syncLocations(open)
        }
        settleInterrupted(attached: attachedLocations)
        autoRelease()
    }

    /// Report the interrupted locations that are gone, and those that came
    /// back with other object handles: Finder would copy into wrong folders.
    private func settleInterrupted(attached: Set<UInt64>) {
        for (key, old) in interrupted {
            if let location = locations[key] {
                interrupted[key] = nil
                if !hasSameHandles(location, old.folders) {
                    log.notice("\(key, privacy: .public) has new object handles; adding its location again")
                    onChange?(.lost(key: key, error: old.error))
                }
                onChange?(.opened(location.status))
            } else if !attached.contains(old.usbLocation) || ignored[old.usbLocation] != nil
                        || devices.values.contains(where: { $0.raw.location == old.usbLocation }) {
                interrupted[key] = nil
                onChange?(.lost(key: key, error: old.error))
            }
        }
    }

    private func hasSameHandles(_ location: Location, _ folders: [UInt32: KnownFolder]) -> Bool {
        folders.allSatisfy { id, folder in
            guard folder.storageID == location.storageID else { return true }
            return (try? location.existing(id)).map { $0.isFolder && KnownFolder($0) == folder } ?? false
        }
    }

    /// Devices the camera service holds, by USB location.
    private func heldByCameraService() -> [UInt64: MtpError] {
        openFailures.filter { $0.value.owner?.isCameraService == true }
    }

    /// See `autoReleaseWindow`.
    private func autoRelease() {
        let justStarted = now().timeIntervalSince(started) < Self.autoReleaseWindow
        let rawByLocation = Dictionary(lastAttached.map { ($0.location, $0) }, uniquingKeysWith: { a, _ in a })
        let held = heldByCameraService().filter { location, _ in
            guard !autoReleased.contains(location) else { return false }
            return justStarted || rawByLocation[location].map(knownDevices.contains) == true
        }
        guard !held.isEmpty else { return }
        autoReleased.formUnion(held.keys)
        let names = held.keys.sorted().compactMap { rawByLocation[$0]?.logName }.joined(separator: ", ")
        log.notice("the camera service took \(names, privacy: .public); releasing it")
        queue.async {
            self.release(held) { error in
                // The scans keep trying to open it, so this isn't final.
                if let error { log.notice("the device isn't open yet after the automatic release: \(error.localizedDescription, privacy: .public)") }
            }
        }
    }

    /// Resolve only an advertised location, scanning for its device if needed.
    private func openLocation(_ key: String) throws -> Location {
        if let location = locations[key] { return location }
        scan()
        if let location = locations[key] { return location }
        if let problem, problem.kind == .deviceBusy { throw problem }
        throw MtpError(.noDevice, "The device isn't connected.")
    }

    /// Close a device's session after a transport failure (or a cancelled
    /// transfer, which ends the session too) and open it again at once if it
    /// is still plugged in. If that fails, later scans try again.
    private func drop(_ open: OpenDevice, after error: MtpError) {
        guard devices[open.key] === open else { return }
        log.error("dropping \(open.key, privacy: .public): \(error.message, privacy: .public)")
        devices[open.key] = nil
        let released = open.device.close()
        for location in locations(for: open) {
            locations[location.key] = nil
            if released {
                interrupted[location.key] = Interrupted(usbLocation: open.raw.location, error: error.kind,
                                                        folders: open.folders)
            } else {
                onChange?(.lost(key: location.key, error: error.kind))
            }
        }
        guard released else {
            onUnsafeClose?()
            return
        }
        scan(force: true)
    }

    private func ping(_ open: OpenDevice, storageChanged: Bool = false) {
        do {
            try open.device.ping()
            syncLocations(open, storageChanged: storageChanged)
        } catch {
            let e = MtpError(error)
            if e.kind.isTransport || e.kind == .notFileDevice {
                drop(open, after: e)
            } else {
                if storageChanged { open.record(.rescan) }
                log.error("checking storage on \(open.key, privacy: .public) failed: \(e.message, privacy: .public)")
            }
        }
    }

    private func pingAll() {
        for open in Array(devices.values) { ping(open) }
    }

    /// USB devices came or went (from the hotplug monitor): check the open
    /// sessions and open newly attached devices.
    func usbDevicesChanged(completion: (() -> Void)? = nil) {
        queue.async {
            self.pingAll()
            self.scan(force: true)
            completion?()
        }
    }

    // MARK: - Device events

    /// Poll the devices for events every `interval` seconds on the device queue.
    func startEventPolling(interval: TimeInterval = 1) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.pollStep() }
        timer.resume()
        eventTimer = timer
    }

    /// One polling step (tests call this directly). Runs on the device queue.
    func pollDeviceEvents(completion: (() -> Void)? = nil) {
        queue.async {
            self.pollStep()
            completion?()
        }
    }

    private func pollStep() {
        pollDeviceEventsOnQueue()
        if !interrupted.isEmpty { scan() }
    }

    private func pollDeviceEventsOnQueue() {
        for open in Array(devices.values) {
            let events = open.device.pollEvents()
            guard !events.isEmpty else { continue }
            let previousSeq = open.changeSeq
            var storageChanged = false
            var linkLost = false
            for event in events {
                switch event {
                case .objectAdded(let id):
                    open.names.markUnread(id)
                    open.record(.updated(id))
                case .objectRemoved(let id):
                    open.names.remove(id)
                    open.folders[id] = nil
                    open.record(.deleted(id, storageID: open.forget(id)))
                case .storageChanged:
                    open.names.removeAll()
                    storageChanged = true
                case .linkLost: linkLost = true
                }
            }
            if storageChanged || linkLost { ping(open, storageChanged: storageChanged) }
            if previousSeq != open.changeSeq, devices[open.key] === open {
                log.info("\(open.key, privacy: .public) reported changes; journal at \(open.changeSeq)")
                for location in locations(for: open) { onChange?(.changed(location.status)) }
            }
        }
    }

    /// Describe a device's journal after `seq` as updated entries and deleted ids.
    private func changeSet(_ location: Location, since seq: UInt64) throws -> ChangeSet {
        let open = location.open
        let entries = open.journal.filter { $0.seq > seq }
        var result = ChangeSet(serial: open.device.serialNumber(), sessionID: open.sessionID,
                               latestSeq: open.changeSeq, expired: false, updated: [], deleted: [])
        let needsRescan = entries.contains {
            if case .rescan = $0.change { return true } else { return false }
        }
        if seq < open.journalFloor || seq > open.changeSeq || needsRescan {
            result.expired = true
            return result
        }
        // Coalesce before filtering by storage. Otherwise a removal on the
        // card can leave a stale add in another location's batch.
        var latest: [UInt32: OpenDevice.Change] = [:]
        var order: [UInt32] = []
        for (_, change) in entries {
            switch change {
            case .updated(let id), .deleted(let id, _):
                if latest[id] == nil { order.append(id) }
                latest[id] = change
            case .rescan: break
            }
        }
        for id in order {
            if case .updated = latest[id], let entry = try open.device.metadata(id: id) {
                open.names.update(entry)
                if entry.isFolder { open.folders[id] = .init(entry) }
                guard entry.storageID == location.storageID else { continue }
                open.remember(id, on: entry.storageID)
                result.updated.append(entry)
            } else {
                // Only report removals to the area that exposed the handle.
                // With one area there is no ambiguity, even for unseen IDs.
                let storageID: UInt32?
                if case .deleted(_, let removedFrom) = latest[id] {
                    storageID = removedFrom
                } else {
                    storageID = open.storageOfHandle[id]  // vanished before the re-read
                }
                if storageID == location.storageID || (storageID == nil && open.device.storages.count == 1) {
                    result.deleted.append(id)
                }
            }
        }
        return result
    }

    // MARK: - Request plumbing

    /// Run `body` on the device queue against the location `key` and reply
    /// with its result or a mapped error.
    private func perform<T>(_ key: String, _ what: @autoclosure @escaping () -> String,
                            _ body: @escaping (Location) throws -> T,
                            reply: @escaping (Result<T, MtpError>) -> Void) {
        queue.async {
            var target: OpenDevice?
            // Name checks must see what the device has reported until now.
            self.pollDeviceEventsOnQueue()
            do {
                let location = try self.openLocation(key)
                target = location.open
                reply(.success(try body(location)))
            } catch {
                let e = MtpError(error)
                if e.kind.isTransport, let target { self.drop(target, after: e) }
                // These messages name the user's files.
                if e.kind == .nameCollision || e.kind == .directoryNotEmpty {
                    log.error("\(what(), privacy: .public) on \(key, privacy: .public) failed: \(e.kind.rawValue) \(e.message, privacy: .private)")
                } else {
                    log.error("\(what(), privacy: .public) on \(key, privacy: .public) failed: \(e.message, privacy: .public)")
                }
                reply(.failure(e))
            }
        }
    }

    /// A transfer progress callback driving `progress` (the caller's progress
    /// propagated over XPC, if any) and honouring its cancellation.
    private static func transferProgress(_ progress: Progress?) -> TransferProgress? {
        guard let progress else { return nil }
        return { done, total in
            if total > 0, progress.totalUnitCount != Int64(total) {
                progress.totalUnitCount = Int64(total)
            }
            progress.completedUnitCount = Int64(done)
            return !progress.isCancelled
        }
    }

    /// The progress the XPC caller made current for this call, if any. Must be
    /// read synchronously in the exported method, before hopping queues.
    private static func callerProgress(size: UInt64) -> Progress? {
        guard Progress.current() != nil else { return nil }
        return Progress(totalUnitCount: Int64(max(size, 1)))
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        try JSONEncoder().encode(value)
    }

    private static func dataReply(_ reply: @escaping (Data?, NSError?) -> Void)
        -> (Result<Data, MtpError>) -> Void {
        { result in
            switch result {
            case .success(let data): reply(data, nil)
            case .failure(let e): reply(nil, e.nsError)
            }
        }
    }

    private static func idReply(_ reply: @escaping (UInt32, NSError?) -> Void)
        -> (Result<UInt32, MtpError>) -> Void {
        { result in
            switch result {
            case .success(let id): reply(id, nil)
            case .failure(let e): reply(0, e.nsError)
            }
        }
    }

    private static func voidReply(_ reply: @escaping (NSError?) -> Void) -> (Result<Void, MtpError>) -> Void {
        { result in
            if case .failure(let e) = result { reply(e.nsError) } else { reply(nil) }
        }
    }

    // MARK: - MtpAgentXPC

    func overview(reply: @escaping (Data?) -> Void) {
        queue.async {
            self.pingAll()
            self.scan()
            let problem = self.problem
            let overview = AgentOverview(
                devices: self.locations.values.map(\.status).sorted { $0.name < $1.name },
                problem: problem?.kind,
                message: problem?.message,
                owner: problem?.owner,
                needsUnlock: problem == .noStorage,
                ignoredDevices: self.ignored.values.sorted(),
                agentVersion: MtpAgentConfig.bundleVersion)
            reply(try? Self.encode(overview))
        }
    }

    func releaseFromCameraService(reply: @escaping (NSError?) -> Void) {
        queue.async {
            self.scan(force: true)
            let held = self.heldByCameraService()
            guard !held.isEmpty else {
                // Nothing for the camera service to let go of. If another app
                // holds a device, say so; else there is nothing to do.
                if let problem = self.problem, problem.kind == .deviceBusy {
                    reply(problem.nsError)
                } else {
                    reply(nil)
                }
                return
            }
            self.release(held, reply: reply)
        }
    }

    /// Stop the camera service where it holds `held`, then open those
    /// devices. On the device queue.
    private func release(_ held: [UInt64: MtpError], reply: @escaping (NSError?) -> Void) {
        let owners = Set(held.values.compactMap(\.owner))
        guard owners.allSatisfy(stopCameraService) else {
            reply(UsbOpenFailure.releaseFailed.nsError)
            return
        }
        openReleased(Set(held.keys), stopped: Set(owners.map(\.pid)), attempt: 1, askedForAccess: false,
                     reply: reply)
    }

    /// Open the devices at `usbLocations` once the kernel lets go of them,
    /// shortly after the camera service exits. launchd restarts the service,
    /// and a new instance can take a device again: that one is stopped too.
    /// Other failures can be the old owner letting go, so they end the tries
    /// only after the last one. A device that reported no storage gets longer
    /// (see `permissionAttempts`), also when the camera service takes it again
    /// in between. On the device queue.
    private func openReleased(_ usbLocations: Set<UInt64>, stopped: Set<Int32>, attempt: Int,
                              askedForAccess: Bool, reply: @escaping (NSError?) -> Void) {
        scan(force: true)
        let failures = usbLocations.sorted().compactMap { openFailures[$0] }
        guard !failures.isEmpty else {
            reply(nil)
            return
        }
        let restarted = Set(failures.compactMap(\.owner).filter { $0.isCameraService && !stopped.contains($0.pid) })
        if !restarted.isEmpty {
            log.notice("the camera service started again and took the device; stopping it again")
            guard restarted.allSatisfy(stopCameraService) else {
                reply(UsbOpenFailure.releaseFailed.nsError)
                return
            }
        }
        let waitingForPermission = failures.allSatisfy { $0 == .noStorage }
        let askedForAccess = askedForAccess || failures.contains(.noStorage)
        guard attempt < releaseAttempts + (askedForAccess ? permissionAttempts : 0) else {
            let cameraHeld = failures.contains { $0.owner?.isCameraService == true }
            reply(cameraHeld ? UsbOpenFailure.releaseFailed.nsError : failures[0].nsError)
            return
        }
        let stopped = stopped.union(restarted.map(\.pid))
        let delay = waitingForPermission ? permissionRetryDelay : releaseRetryDelay
        queue.asyncAfter(deadline: .now() + delay) {
            self.openReleased(usbLocations, stopped: stopped, attempt: attempt + 1,
                              askedForAccess: askedForAccess, reply: reply)
        }
    }

    func changes(device key: String, since seq: UInt64, reply: @escaping (Data?, NSError?) -> Void) {
        queue.async {
            // Don't open a device just to answer this: if it isn't open, the
            // anchor's session is over anyway.
            self.pollDeviceEventsOnQueue()
            guard let location = self.locations[key] else {
                reply(nil, MtpError(.noDevice, "The device isn't connected.").nsError)
                return
            }
            do {
                reply(try Self.encode(try self.changeSet(location, since: seq)), nil)
            } catch {
                let e = MtpError(error)
                if e.kind.isTransport { self.drop(location.open, after: e) }
                reply(nil, e.nsError)
            }
        }
    }

    func list(device key: String, parent: UInt32, reply: @escaping (Data?, NSError?) -> Void) {
        perform(key, "list(parent: \(parent))", { try Self.encode(try $0.list(parent: parent)) },
                reply: Self.dataReply(reply))
    }

    func item(device key: String, objectID: UInt32, reply: @escaping (Data?, NSError?) -> Void) {
        perform(key, "item(\(objectID))", { try Self.encode(try $0.existing(objectID)) },
                reply: Self.dataReply(reply))
    }

    func fetch(device key: String, objectID: UInt32, into destination: FileHandle,
               reply: @escaping (NSError?) -> Void) {
        let progress = Self.callerProgress(size: 0)
        perform(key, "fetch(\(objectID))", { (location: Location) -> Void in
            defer { try? destination.close() }
            let entry = try location.existing(objectID)
            try location.device.download(entry, toFileDescriptor: destination.fileDescriptor,
                                         progress: Self.transferProgress(progress))
        }) { result in
            if case .failure = result { try? destination.close() }
            Self.voidReply(reply)(result)
        }
    }

    func upload(device key: String, parent: UInt32, name: String, size: UInt64, modified: Double, from source: FileHandle,
                reply: @escaping (UInt32, NSError?) -> Void) {
        let progress = Self.callerProgress(size: size)
        perform(key, "upload to \(parent)", { (location: Location) -> UInt32 in
            defer { try? source.close() }
            try location.checkNameFree(name, in: parent)
            let id = try location.write {
                try location.device.upload(fromFileDescriptor: source.fileDescriptor,
                                           storageID: location.storageID, parent: parent,
                                           name: name, size: size,
                                           modified: modified != 0 ? Date(timeIntervalSince1970: modified) : Date(),
                                           progress: Self.transferProgress(progress))
            }
            location.rememberCreated(id, name: name, in: parent, isFolder: false)
            return id
        }) { result in
            if case .failure = result { try? source.close() }
            Self.idReply(reply)(result)
        }
    }

    func createFolder(device key: String, parent: UInt32, name: String,
                      reply: @escaping (UInt32, NSError?) -> Void) {
        perform(key, "createFolder in \(parent)", { (location: Location) -> UInt32 in
            try location.checkNameFree(name, in: parent)
            let id = try location.write {
                try location.device.createFolder(name: name, storageID: location.storageID, parent: parent)
            }
            location.rememberCreated(id, name: name, in: parent, isFolder: true)
            return id
        }, reply: Self.idReply(reply))
    }

    func delete(device key: String, objectID: UInt32, recursive: Bool, reply: @escaping (NSError?) -> Void) {
        perform(key, "delete(\(objectID))", { (location: Location) -> Void in
            try location.deleteTree(objectID, recursive: recursive)
        }, reply: Self.voidReply(reply))
    }

    func rename(device key: String, objectID: UInt32, to newName: String, reply: @escaping (NSError?) -> Void) {
        perform(key, "rename(\(objectID))", { (location: Location) -> Void in
            let entry = try location.existing(objectID)
            try location.checkNameFree(newName, in: entry.parentID, excluding: objectID)
            try location.write { try location.device.rename(id: objectID, to: newName) }
            location.open.names.markUnread(objectID)
            if entry.isFolder {
                location.open.folders[objectID] = .init(storageID: location.storageID, parent: entry.parentID, name: newName)
            }
        }, reply: Self.voidReply(reply))
    }

    func move(device key: String, objectID: UInt32, toParent newParent: UInt32,
              reply: @escaping (NSError?) -> Void) {
        perform(key, "move(\(objectID) → \(newParent))", { (location: Location) -> Void in
            let entry = try location.existing(objectID)
            try location.checkNameFree(entry.name, in: newParent, excluding: objectID)
            try location.write {
                try location.device.move(id: objectID, storageID: location.storageID, toParent: newParent)
            }
            location.open.names.markUnread(objectID)
            if entry.isFolder {
                location.open.folders[objectID] = .init(storageID: location.storageID, parent: newParent, name: entry.name)
            }
        }, reply: Self.voidReply(reply))
    }
}
