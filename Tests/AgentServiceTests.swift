// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest

final class AgentServiceTests: XCTestCase {
    private var bus: FakeBus!
    private var phone: FakeDevice!
    private var clock: Date!
    private var service: AgentService!
    private var changes: [AgentService.DeviceChange] = []

    override func setUp() {
        bus = FakeBus()
        phone = bus.attach(FakeDevice())
        clock = Date(timeIntervalSince1970: 1_000)
        service = AgentService(bus: bus, now: { [unowned self] in self.clock })
        service.releaseRetryDelay = 0
        service.permissionRetryDelay = 0
        // Never signal a real process. Tests that release set their own.
        service.stopCameraService = { _ in false }
        // Past the start-up window, so busy devices aren't released by themselves.
        clock += AgentService.autoReleaseWindow
        changes = []
        service.onChange = { [unowned self] in self.changes.append($0) }
    }

    // MARK: - Helpers

    /// Call an XPC-style method and wait for its reply.
    private func call<T>(_ invoke: (@escaping (T) -> Void) -> Void) -> T {
        let done = expectation(description: "reply")
        var result: T?
        invoke { result = $0; done.fulfill() }
        wait(for: [done], timeout: 5)
        return result!
    }

    private func list(_ parent: UInt32 = 0, on device: FakeDevice? = nil) -> (entries: [MtpEntry]?, error: NSError?) {
        list(parent, key: (device ?? phone).key)
    }

    private func list(_ parent: UInt32 = 0, key: String) -> (entries: [MtpEntry]?, error: NSError?) {
        let (data, error): (Data?, NSError?) = call { reply in
            service.list(device: key, parent: parent) { reply(($0, $1)) }
        }
        return (data.flatMap { try? JSONDecoder().decode([MtpEntry].self, from: $0) }, error)
    }

    private func overview() -> AgentOverview {
        let data: Data? = call { reply in service.overview { reply($0) } }
        return try! JSONDecoder().decode(AgentOverview.self, from: data!)
    }

    private func status(_ device: FakeDevice? = nil) -> DeviceStatus? {
        overview().device((device ?? phone).key)
    }

    private func delete(_ id: UInt32, recursive: Bool) -> NSError? {
        call { reply in service.delete(device: phone.key, objectID: id, recursive: recursive) { reply($0) } }
    }

    private func hotplug() {
        let done = expectation(description: "hotplug")
        service.usbDevicesChanged { done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    private func poll() {
        let done = expectation(description: "poll")
        service.pollDeviceEvents { done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    private func changeSet(since seq: UInt64, on device: FakeDevice? = nil) -> (set: ChangeSet?, error: NSError?) {
        changeSet(since: seq, key: (device ?? phone).key)
    }

    private func changeSet(since seq: UInt64, key: String) -> (set: ChangeSet?, error: NSError?) {
        let (data, error): (Data?, NSError?) = call { reply in
            service.changes(device: key, since: seq) { reply(($0, $1)) }
        }
        return (data.flatMap { try? JSONDecoder().decode(ChangeSet.self, from: $0) }, error)
    }

    // MARK: - Devices and sessions

    func testOpensLazilyAndLists() {
        phone.add("DCIM", folder: true)
        XCTAssertFalse(phone.isOpen)
        let result = list()
        XCTAssertNil(result.error)
        XCTAssertEqual(result.entries?.map(\.name), ["DCIM"])
        XCTAssertTrue(phone.isOpen)
        XCTAssertEqual(changes, [.opened(status()!)])
    }

    func testKeysComeFromSerialOrVendorProduct() {
        XCTAssertEqual(phone.key, "mtp-SER123")
        XCTAssertEqual(DeviceKey.make(serial: nil, vendor: 0x091E, product: 0x4F00), "mtp-091e-4f00")
        XCTAssertEqual(DeviceKey.make(serial: " a/b:c ", vendor: 1, product: 2), "mtp-abc")
        XCTAssertEqual(DeviceKey.make(serial: "///", vendor: 1, product: 2), "mtp-0001-0002")
    }

    func testSeveralDevicesAreServedSideBySide() {
        let gps = bus.attach(FakeDevice(name: "GPS", serial: "GPS9", location: 2))
        phone.add("DCIM", folder: true)
        gps.add("Activities", folder: true)
        hotplug()
        let o = overview()
        XCTAssertEqual(Set(o.devices.map(\.key)), [phone.key, gps.key])
        XCTAssertNotEqual(o.device(phone.key)?.sessionID, o.device(gps.key)?.sessionID)
        XCTAssertEqual(list(on: phone).entries?.map(\.name), ["DCIM"])
        XCTAssertEqual(list(on: gps).entries?.map(\.name), ["Activities"])
    }

    func testDetachingOneDeviceKeepsTheOther() {
        let gps = bus.attach(FakeDevice(name: "GPS", serial: "GPS9", location: 2))
        hotplug()
        bus.detach(phone)
        hotplug()
        XCTAssertEqual(overview().devices.map(\.key), [gps.key])
        XCTAssertTrue(changes.contains(.lost(key: phone.key, error: .disconnected)))
        XCTAssertEqual(list(on: phone).error?.mtpFailure, .noDevice)
        XCTAssertNil(list(on: gps).error)
    }

    func testTransportErrorReopensTheSessionWithANewID() {
        let first = status()?.sessionID
        XCTAssertNotNil(first)

        phone.alive = false
        XCTAssertEqual(list().error?.mtpFailure, .disconnected)
        XCTAssertEqual(phone.closeCount, 1, "a dead transport must close the session")

        XCTAssertNil(list().error)
        let second = status()?.sessionID
        XCTAssertNotNil(second)
        XCTAssertNotEqual(first, second, "a reopened session must get a new id")
    }

    func testLogicalErrorKeepsSession() {
        _ = list()
        let opens = bus.openCount
        phone.failNext = MtpError(.accessDenied, "read-only")
        XCTAssertEqual(list().error?.mtpFailure, .accessDenied)
        XCTAssertTrue(phone.isOpen)
        _ = list()
        XCTAssertEqual(bus.openCount, opens, "no reopen after a refusal")
    }

    func testUnknownDeviceIsNotRescannedWithinInterval() {
        bus.detach(phone)
        XCTAssertEqual(list().error?.mtpFailure, .noDevice)
        XCTAssertEqual(list().error?.mtpFailure, .noDevice)
        XCTAssertEqual(bus.detectCount, 1)

        clock += AgentService.rescanInterval + 0.1
        bus.attach(phone)
        XCTAssertNil(list().error)
        XCTAssertEqual(bus.detectCount, 2)
    }

    func testBusyDeviceIsReported() {
        bus.busy = [phone.info.location]
        let o = overview()
        XCTAssertEqual(o.devices, [])
        XCTAssertEqual(o.problem, .deviceBusy)
        XCTAssertEqual(list().error?.mtpFailure, .deviceBusy)
    }

    func testBusyDeviceNamesItsOwner() {
        bus.busy = [phone.info.location]
        bus.owners = [phone.info.location: UsbOwner(pid: 4321, name: "OpenMTP")]
        let o = overview()
        XCTAssertEqual(o.problem, .deviceBusy)
        XCTAssertEqual(o.owner, UsbOwner(pid: 4321, name: "OpenMTP"))
        XCTAssertTrue(o.message?.contains("OpenMTP") == true)
    }

    private let camerad = UsbOwner(pid: 934, name: "ptpcamerad")

    private func release() -> NSError? {
        call { reply in service.releaseFromCameraService { reply($0) } }
    }

    func testReleaseStopsTheCameraServiceAndOpensTheDevice() {
        bus.busy = [phone.info.location]
        bus.owners = [phone.info.location: camerad]
        var stopped: [UsbOwner] = []
        service.stopCameraService = { [unowned self] owner in
            stopped.append(owner)
            self.bus.busy = []
            return true
        }
        XCTAssertEqual(overview().owner, camerad)
        XCTAssertNil(release())
        XCTAssertEqual(stopped, [camerad])
        let o = overview()
        XCTAssertNil(o.problem)
        XCTAssertEqual(o.devices.map(\.key), [phone.key])
    }

    func testReleaseReportsADeviceThatStaysBusy() {
        bus.busy = [phone.info.location]
        bus.owners = [phone.info.location: camerad]
        service.stopCameraService = { _ in true }
        let error = release()
        XCTAssertEqual(error?.mtpFailure, .deviceBusy)
        XCTAssertFalse(error?.localizedDescription.contains("Release Device") == true,
                       "the failure doesn't send the user back to the same button")
    }

    func testReleaseReportsAServiceThatWontStop() {
        bus.busy = [phone.info.location]
        bus.owners = [phone.info.location: camerad]
        var stops = 0
        service.stopCameraService = { _ in stops += 1; return false }
        XCTAssertEqual(release()?.mtpFailure, .deviceBusy)
        XCTAssertEqual(stops, 1)
    }

    func testReleaseStopsACameraServiceThatTookTheDeviceAgain() {
        bus.busy = [phone.info.location]
        bus.owners = [phone.info.location: camerad]
        let restarted = UsbOwner(pid: 935, name: "ptpcamerad")
        var stopped: [Int32] = []
        service.stopCameraService = { [unowned self] owner in
            stopped.append(owner.pid)
            // launchd starts it again, and the new one takes the device.
            if owner == self.camerad { self.bus.owners = [self.phone.info.location: restarted] } else { self.bus.busy = [] }
            return true
        }
        XCTAssertNil(release())
        XCTAssertEqual(stopped, [934, 935], "each instance is stopped once")
        XCTAssertEqual(overview().devices.map(\.key), [phone.key])
    }

    func testReleaseReportsWhyTheDeviceStillWontOpen() {
        bus.busy = [phone.info.location]
        bus.owners = [phone.info.location: camerad]
        service.stopCameraService = { [unowned self] _ in
            // Free of the camera service, but busy for another reason.
            self.bus.owners = [:]
            return true
        }
        let error = release()
        XCTAssertEqual(error?.mtpFailure, .deviceBusy)
        XCTAssertNotEqual(error?.localizedDescription, UsbOpenFailure.releaseFailed.message,
                          "the real reason, not a generic release failure")
    }

    func testReleaseWaitsForAPhoneAskingToAllowAccess() {
        bus.busy = [phone.info.location]
        bus.owners = [phone.info.location: camerad]
        service.stopCameraService = { [unowned self] _ in
            self.bus.busy = []
            self.bus.failures = [self.phone.info.location: .noStorage]
            return true
        }
        var opens = 0
        // The user taps Allow after a while, past the usual tries.
        bus.onOpen = { [unowned self] _ in
            opens += 1
            if opens == service.releaseAttempts + 5 { self.bus.failures = [:] }
        }
        XCTAssertNil(release())
        XCTAssertEqual(overview().devices.map(\.key), [phone.key])
    }

    func testReleaseGivesUpOnAPhoneThatNeverAllowsAccess() {
        bus.busy = [phone.info.location]
        bus.owners = [phone.info.location: camerad]
        service.stopCameraService = { [unowned self] _ in
            self.bus.busy = []
            self.bus.failures = [self.phone.info.location: .noStorage]
            return true
        }
        XCTAssertEqual(release()?.localizedDescription, MtpError.noStorage.message)
        XCTAssertEqual(bus.openCount, 1 + service.releaseAttempts + service.permissionAttempts)
    }

    func testReleaseOfTwoDevicesWhereOneStaysHeld() {
        let other = bus.attach(FakeDevice(name: "Other", serial: "SER2", location: 0))
        bus.busy = [phone.info.location, other.info.location]
        bus.owners = [phone.info.location: camerad, other.info.location: camerad]
        service.stopCameraService = { [unowned self] _ in
            self.bus.busy = [other.info.location]
            return true
        }
        XCTAssertEqual(release()?.localizedDescription, UsbOpenFailure.releaseFailed.message)
        XCTAssertEqual(overview().devices.map(\.key), [phone.key], "the freed device opens all the same")
    }

    func testCameraServiceIsReleasedByItselfRightAfterStart() {
        clock -= AgentService.autoReleaseWindow   // the agent has just started
        bus.busy = [phone.info.location]
        bus.owners = [phone.info.location: camerad]
        var stops = 0
        service.stopCameraService = { [unowned self] _ in
            stops += 1
            self.bus.busy = []
            return true
        }
        hotplug()
        XCTAssertEqual(overview().devices.map(\.key), [phone.key])
        XCTAssertEqual(stops, 1)

    }

    func testAutomaticReleaseRunsOncePerAttachment() {
        clock -= AgentService.autoReleaseWindow
        bus.busy = [phone.info.location]
        bus.owners = [phone.info.location: camerad]
        var stops = 0
        service.stopCameraService = { _ in stops += 1; return true }   // but it keeps the device
        for _ in 1...3 {
            hotplug()
            _ = overview()
        }
        XCTAssertEqual(overview().owner, camerad)
        XCTAssertEqual(stops, 1, "after that the user decides")
    }

    func testAKnownDeviceIsReleasedEachTimeItIsAttached() {
        XCTAssertEqual(overview().devices.map(\.key), [phone.key])   // opened once: now known
        var stops = 0
        service.stopCameraService = { [unowned self] _ in
            stops += 1
            self.bus.busy = []
            return true
        }
        for round in 1...2 {
            bus.detach(phone)
            hotplug()
            phone = bus.attach(FakeDevice())
            bus.busy = [phone.info.location]
            bus.owners = [phone.info.location: camerad]
            hotplug()
            XCTAssertEqual(overview().devices.map(\.key), [phone.key])
            XCTAssertEqual(stops, round)
        }
    }

    func testKnownDevicesAreKeptAcrossRestarts() throws {
        let suite = "no.synth.mtpmount.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        KnownDevices(defaults: defaults).remember(phone.info)
        XCTAssertTrue(KnownDevices(defaults: defaults).contains(phone.info))
        var other = phone.info
        other.product &+= 1
        XCTAssertFalse(KnownDevices(defaults: defaults).contains(other))
    }

    func testReleaseKeepsWaitingForAccessWhenTheCameraServiceTakesItInBetween() {
        bus.busy = [phone.info.location]
        bus.owners = [phone.info.location: camerad]
        var pid: Int32 = camerad.pid
        service.stopCameraService = { [unowned self] _ in
            self.bus.busy = []
            self.bus.failures = [self.phone.info.location: .noStorage]
            return true
        }
        var opens = 0
        bus.onOpen = { [unowned self] _ in
            opens += 1
            if opens == 4 {   // a new camera service takes it once more
                pid += 1
                self.bus.failures = [:]
                self.bus.busy = [self.phone.info.location]
                self.bus.owners = [self.phone.info.location: UsbOwner(pid: pid, name: UsbOwner.cameraService)]
            }
            if opens == service.releaseAttempts + 5 { self.bus.failures = [:] }
        }
        XCTAssertNil(release())
        XCTAssertEqual(overview().devices.map(\.key), [phone.key])
    }

    func testCameraServiceIsNotReleasedByItselfLater() {
        bus.busy = [phone.info.location]
        bus.owners = [phone.info.location: camerad]
        var stops = 0
        service.stopCameraService = { _ in stops += 1; return true }
        hotplug()
        XCTAssertEqual(overview().owner, camerad)
        XCTAssertEqual(stops, 0)
    }

    func testReleaseWaitsForTheDeviceToBeFreed() {
        bus.busy = [phone.info.location]
        bus.owners = [phone.info.location: camerad]
        service.stopCameraService = { _ in true }
        var opens = 0
        // The kernel lets go a little after the stop: a later try succeeds.
        bus.onOpen = { [unowned self] _ in
            opens += 1
            if opens == 4 { self.bus.busy = [] }
        }
        XCTAssertNil(release())
        XCTAssertEqual(overview().devices.map(\.key), [phone.key])
    }

    func testReleaseReportsAnotherAppHoldingTheDevice() {
        bus.busy = [phone.info.location]
        bus.owners = [phone.info.location: UsbOwner(pid: 4321, name: "OpenMTP")]
        var called = false
        service.stopCameraService = { _ in called = true; return true }
        XCTAssertEqual(release()?.mtpFailure, .deviceBusy)
        XCTAssertFalse(called)
        XCTAssertEqual(overview().problem, .deviceBusy)
    }

    func testReleaseOfAnUnpluggedDeviceSucceeds() {
        bus.busy = [phone.info.location]
        bus.owners = [phone.info.location: camerad]
        XCTAssertEqual(overview().owner, camerad)
        bus.detach(phone)
        var called = false
        service.stopCameraService = { _ in called = true; return true }
        XCTAssertNil(release())
        XCTAssertFalse(called)
        XCTAssertNil(overview().problem)
    }

    func testCameraServiceIsReportedFirstAmongBusyDevices() {
        let other = bus.attach(FakeDevice(name: "Other", serial: "SER2", location: 0))
        bus.busy = [phone.info.location, other.info.location]
        bus.owners = [phone.info.location: camerad, other.info.location: UsbOwner(pid: 4321, name: "OpenMTP")]
        XCTAssertEqual(overview().owner, camerad, "the app offers to release it, whichever device scans last")

        service.stopCameraService = { [unowned self] _ in
            self.bus.busy = [other.info.location]
            return true
        }
        XCTAssertNil(release(), "the device it held opens; the other one is a separate problem")
        let o = overview()
        XCTAssertEqual(o.devices.map(\.key), [phone.key])
        XCTAssertEqual(o.owner?.name, "OpenMTP")
    }

    func testBusyDeviceIsReportedBeforeOtherErrors() {
        let other = bus.attach(FakeDevice(name: "Other", serial: "SER2", location: 0))
        bus.failures = [other.info.location: UsbOpenFailure.couldNotOpen]
        bus.busy = [phone.info.location]
        XCTAssertEqual(overview().problem, .deviceBusy, "whichever device scans first")
    }

    func testScanFailureHidesDeviceProblems() {
        bus.busy = [phone.info.location]
        bus.detectError = MtpError(.failed, "IOKit refused")
        let o = overview()
        XCTAssertEqual(o.problem, .failed)
        XCTAssertEqual(o.message, "IOKit refused")
    }

    func testFailedOpenIsReportedNotHidden() {
        bus.failures = [phone.info.location: UsbOpenFailure.couldNotOpen]
        let o = overview()
        XCTAssertEqual(o.devices, [])
        XCTAssertEqual(o.problem, .noDevice)
        XCTAssertEqual(o.message, UsbOpenFailure.couldNotOpen.message)
    }

    func testCamerasAreLeftAloneUntilDetached() {
        let camera = bus.attach(FakeDevice(name: "Camera X", serial: "CAM1", location: 3))
        bus.cameras = [camera.info.location]
        hotplug()
        var o = overview()
        XCTAssertEqual(o.devices.map(\.key), [phone.key], "the phone next to it still opens")
        XCTAssertEqual(o.ignoredDevices, ["Camera X"])
        XCTAssertNil(o.problem, "a camera isn't a problem")
        XCTAssertFalse(changes.contains { if case .opened(let s) = $0 { return s.key == camera.key } else { return false } })

        let opens = bus.openCount
        hotplug()
        XCTAssertEqual(bus.openCount, opens, "not opened again while it stays attached")

        bus.detach(camera)
        hotplug()
        o = overview()
        XCTAssertEqual(o.ignoredDevices, [])
        bus.attach(camera)
        hotplug()
        XCTAssertEqual(bus.openCount, opens + 1, "re-checked after being re-attached")
        XCTAssertEqual(overview().ignoredDevices, ["Camera X"])
    }

    func testPtpCameraReopensWhenItLeavesPtpMode() {
        // A device whose USB descriptors say "PTP camera" is left alone (never
        // opened). When it stops being a camera -- a phone switching from
        // "Photos"/PTP to "File transfer" -- the next scan opens it, no replug.
        var inPtpMode = true
        let svc = AgentService(bus: bus, now: { [unowned self] in self.clock },
                               ptpCameraName: { vendor, _ in (inPtpMode && vendor == 0x1111) ? "PTP Cam" : nil })
        let cam = bus.attach(FakeDevice(name: "Cam", serial: "C1", location: 7, vendor: 0x1111, product: 0x2))

        func scan() {
            let done = expectation(description: "hotplug")
            svc.usbDevicesChanged { done.fulfill() }
            wait(for: [done], timeout: 5)
        }
        func ov() -> AgentOverview {
            let data: Data? = call { reply in svc.overview { reply($0) } }
            return try! JSONDecoder().decode(AgentOverview.self, from: data!)
        }

        scan()
        XCTAssertEqual(ov().ignoredDevices, ["PTP Cam"])
        XCTAssertFalse(ov().devices.contains { $0.key == cam.key }, "a PTP camera isn't opened")
        let opensBefore = bus.openCount

        inPtpMode = false   // the phone switched to File transfer
        scan()
        XCTAssertEqual(ov().ignoredDevices, [], "no longer a camera")
        XCTAssertTrue(ov().devices.contains { $0.key == cam.key }, "opened without a replug")
        XCTAssertEqual(bus.openCount, opensBefore + 1, "opened exactly once on the mode switch")
    }

    func testOverviewNoticesDeadLink() {
        XCTAssertNotNil(status())
        bus.detach(phone)
        XCTAssertNil(status())
        XCTAssertTrue(changes.contains(.lost(key: phone.key, error: .disconnected)))
    }

    func testUnsafeCloseAsksForRestart() {
        var restartRequested = false
        service.onUnsafeClose = { restartRequested = true }
        _ = status()
        phone.releasable = false
        phone.alive = false
        _ = list()
        XCTAssertTrue(restartRequested)
    }

    // MARK: - Multiple storage areas

    private let card = MtpStorage(id: 2, name: "SD Card")
    private var cardKey: String { DeviceKey.storage(card.id, on: phone.key) }
    /// Internal storage (the lowest storage ID) keeps the device's own key.
    private var internalKey: String { phone.key }

    func testLocationsShareOneSessionAndCloseTogether() throws {
        phone.storages.append(card)
        phone.add("DCIM", folder: true)
        phone.add("Music", storageID: card.id, folder: true)
        let first = overview()
        let local = try XCTUnwrap(first.device(internalKey))
        let sd = try XCTUnwrap(first.device(cardKey))
        XCTAssertEqual(first.devices.count, 2)
        XCTAssertEqual(local.name, "Fake Phone")
        XCTAssertEqual(sd.name, "Fake Phone - SD Card")
        XCTAssertEqual(local.sessionID, sd.sessionID)
        XCTAssertTrue(changes.contains(.opened(local)))
        XCTAssertTrue(changes.contains(.opened(sd)))
        XCTAssertEqual(list(key: internalKey).entries?.map(\.name), ["DCIM"])
        XCTAssertEqual(list(key: cardKey).entries?.map(\.name), ["Music"])
        XCTAssertEqual(bus.openCount, 1)

        bus.detach(phone)
        XCTAssertEqual(list(key: cardKey).error?.mtpFailure, .disconnected)
        XCTAssertFalse(phone.isOpen)
        for key in [internalKey, cardKey] {
            XCTAssertTrue(changes.contains(.lost(key: key, error: .disconnected)))
        }
        bus.attach(phone)
        phone.storages.reverse()
        hotplug()
        XCTAssertEqual(overview().device(cardKey)?.name, sd.name)
        XCTAssertNotEqual(overview().device(cardKey)?.sessionID, sd.sessionID)
        XCTAssertEqual(list(key: internalKey).entries?.map(\.name), ["DCIM"])
    }

    func testInternalStorageKeepsItsLocationWhetherOrNotACardIsIn() throws {
        phone.storages.append(card)
        let withCard = try XCTUnwrap(overview().device(phone.key))
        XCTAssertEqual(withCard.name, phone.name, "the same location as before cards were supported")

        bus.detach(phone)
        hotplug()
        phone.storages = [MtpStorage(id: 1, name: "Internal Storage")]
        bus.attach(phone)
        hotplug()
        XCTAssertEqual(overview().devices.map(\.key), [phone.key])

        bus.detach(phone)
        hotplug()
        phone.storages = [card, MtpStorage(id: 1, name: "Internal Storage")]   // reported in another order
        bus.attach(phone)
        hotplug()
        let o = overview()
        XCTAssertEqual(Set(o.devices.map(\.key)), [phone.key, cardKey])
        XCTAssertEqual(o.device(phone.key)?.name, withCard.name)
        XCTAssertNotEqual(o.device(phone.key)?.sessionID, withCard.sessionID)
        XCTAssertFalse(changes.contains(.lost(key: phone.key, error: .noDevice)),
                       "only an unplug removes the internal location, never a card")
    }

    func testStorageKeyFormatIsStable() {
        // The domain identifier on disk: changing it orphans users' locations.
        XCTAssertEqual(DeviceKey.storage(0x0002_0001, on: "mtp-ABC"), "mtp-ABC~00020001")
        phone.storages.append(card)
        XCTAssertEqual(Set(overview().devices.map(\.key)), [phone.key, phone.key + "~00000002"])
    }

    func testClashingNamesGetANumber() {
        XCTAssertEqual(AgentService.locationName("SD Card", primary: false, deviceName: "Phone", taken: []),
                       "Phone - SD Card")
        XCTAssertEqual(AgentService.locationName("SD Card", primary: false, deviceName: "Phone",
                                                 taken: ["phone - sd card", "phone - sd card 2"]),
                       "Phone - SD Card 3")
        XCTAssertEqual(AgentService.locationName("x", primary: true, deviceName: "Phone", taken: []), "Phone")
    }

    func testNoStorageForAMomentKeepsTheLocations() {
        phone.storages.append(card)
        XCTAssertEqual(overview().devices.count, 2)
        let saved = phone.storages
        phone.storages = []   // locked, or switching USB mode
        phone.pendingEvents = [.storageChanged]
        poll()
        XCTAssertFalse(changes.contains { if case .lost = $0 { return true }; return false })
        XCTAssertEqual(overview().devices.count, 2)
        phone.storages = saved
        XCTAssertEqual(overview().devices.count, 2)
        XCTAssertEqual(bus.openCount, 1)
    }

    func testStorageLabelsDoNotDetermineIdentity() {
        phone.storages = [MtpStorage(id: 1, name: "SD/Card"), MtpStorage(id: 2, name: "SD:Card")]
        let locations = overview().devices
        XCTAssertEqual(Set(locations.map(\.key)), [internalKey, cardKey])
        XCTAssertEqual(Set(locations.map(\.name)).count, 2)
        XCTAssertFalse(locations.contains { $0.name.contains("/") || $0.name.contains(":") })
    }

    func testCardInsertionAndRemovalKeepTheOriginalLocationAndSession() throws {
        let first = try XCTUnwrap(status())
        XCTAssertEqual(first.name, phone.name)
        phone.storages.append(card)
        phone.pendingEvents = [.storageChanged]
        poll()
        XCTAssertTrue(changes.contains { if case .opened(let s) = $0 { return s.key == cardKey }; return false })
        XCTAssertEqual(status()?.sessionID, first.sessionID)
        XCTAssertEqual(overview().devices.count, 2)
        XCTAssertNil(list(key: cardKey).error)

        phone.storages.removeLast()
        phone.pendingEvents = [.storageChanged]
        poll()
        XCTAssertTrue(changes.contains(.lost(key: cardKey, error: .noDevice)))
        XCTAssertEqual(list(key: cardKey).error?.mtpFailure, .noDevice)
        XCTAssertEqual(overview().devices.map(\.key), [phone.key])
        XCTAssertEqual(status()?.sessionID, first.sessionID)
        XCTAssertEqual(bus.openCount, 1)
    }

    func testStorageChangesAreScopedToTheirLocation() {
        phone.storages.append(card)
        _ = overview()
        let id = phone.addOnDevice("photo", storageID: card.id)
        XCTAssertEqual(changeSet(since: 0, key: internalKey).set?.updated, [])
        XCTAssertEqual(changeSet(since: 0, key: cardKey).set?.updated.map(\.id), [id])
        phone.removeOnDevice(id)
        XCTAssertEqual(changeSet(since: 1, key: internalKey).set?.deleted, [])
        XCTAssertEqual(changeSet(since: 1, key: cardKey).set?.deleted, [id])
        // A lagging enumerator may see both events in one batch.
        XCTAssertEqual(changeSet(since: 0, key: internalKey).set?.deleted, [])
        XCTAssertEqual(changeSet(since: 0, key: cardKey).set?.deleted, [id])
    }

    func testOverviewDetectsCardReplacementWithoutStorageEvents() throws {
        phone.storages.append(card)
        let original = try XCTUnwrap(overview().device(cardKey))
        phone.storages.removeLast()
        XCTAssertEqual(overview().devices.map(\.key), [internalKey])
        XCTAssertEqual(list(key: cardKey).error?.mtpFailure, .noDevice)
        phone.storages.append(MtpStorage(id: card.id, name: "New Card"))
        let replacement = try XCTUnwrap(overview().device(cardKey))
        XCTAssertEqual(replacement.name, "Fake Phone - New Card")
        XCTAssertEqual(replacement.sessionID, original.sessionID)
        XCTAssertEqual(changeSet(since: original.changeSeq, key: cardKey).set?.expired, true)
        XCTAssertNil(list(key: internalKey).error)
    }

    func testWritesAndNameCollisionsUseSelectedStorage() throws {
        phone.storages.append(card)
        phone.add("Music", folder: true)
        phone.add("song")
        let (folder, error): (UInt32, NSError?) = call { reply in
            service.createFolder(device: cardKey, parent: 0, name: "Music") { reply(($0, $1)) }
        }
        XCTAssertNil(error)
        XCTAssertEqual(phone.objects[folder]?.storageID, card.id)
        let source = try XCTUnwrap(FileHandle(forReadingAtPath: "/dev/null"))
        let (id, uploadError): (UInt32, NSError?) = call { reply in
            service.upload(device: cardKey, parent: 0, name: "song", size: 10, modified: 0, from: source) { reply(($0, $1)) }
        }
        XCTAssertNil(uploadError)
        let moveError: NSError? = call { service.move(device: cardKey, objectID: id, toParent: folder, reply: $0) }
        XCTAssertNil(moveError)
        XCTAssertEqual(list(folder, key: cardKey).entries?.map(\.id), [id])
        let renameError: NSError? = call { service.rename(device: cardKey, objectID: folder, to: "SONG", reply: $0) }
        XCTAssertNil(renameError)
        let deleteError: NSError? = call {
            service.delete(device: cardKey, objectID: folder, recursive: true, reply: $0)
        }
        XCTAssertNil(deleteError)
        XCTAssertEqual(list(key: cardKey).entries, [])
        XCTAssertEqual(list(key: internalKey).entries?.map(\.name), ["Music", "song"])
    }

    func testRequestsCannotUseHandlesFromAnotherStorage() throws {
        phone.storages.append(card)
        let folder = phone.add("Private", folder: true)
        let file = phone.add("a", parent: folder)
        let other = phone.add("b", storageID: card.id)
        XCTAssertEqual(list(folder, key: cardKey).error?.mtpFailure, .noSuchObject)
        let item: NSError? = call { reply in
            service.item(device: cardKey, objectID: file) { _, error in reply(error) }
        }
        let target = try XCTUnwrap(FileHandle(forWritingAtPath: "/dev/null"))
        let fetch: NSError? = call { service.fetch(device: cardKey, objectID: file, into: target, reply: $0) }
        let rename: NSError? = call { service.rename(device: cardKey, objectID: file, to: "x", reply: $0) }
        let move: NSError? = call { service.move(device: cardKey, objectID: other, toParent: folder, reply: $0) }
        let remove: NSError? = call { service.delete(device: cardKey, objectID: folder, recursive: true, reply: $0) }
        let create: NSError? = call { reply in
            service.createFolder(device: cardKey, parent: folder, name: "bad") { _, error in reply(error) }
        }
        for error in [item, fetch, rename, move, remove, create] {
            XCTAssertEqual(error?.mtpFailure, .noSuchObject)
        }
        XCTAssertEqual(phone.objects[file]?.name, "a")
        XCTAssertEqual(phone.objects[other]?.parentID, 0)
        XCTAssertTrue(phone.isOpen)
    }

    // MARK: - Device events / change journal

    func testObjectAddedOnDeviceIsReportedAsUpdate() {
        let start = status()!
        let id = phone.addOnDevice("IMG_0001.jpg")
        poll()
        guard case .changed(let s)? = changes.last else { return XCTFail("no change signalled") }
        XCTAssertEqual(s.changeSeq, 1)
        let result = changeSet(since: start.changeSeq)
        XCTAssertNil(result.error)
        XCTAssertEqual(result.set?.expired, false)
        XCTAssertEqual(result.set?.updated.map(\.id), [id])
        XCTAssertEqual(result.set?.deleted, [])
        XCTAssertEqual(result.set?.latestSeq, 1)
        XCTAssertEqual(result.set?.sessionID, start.sessionID)
        XCTAssertEqual(changeSet(since: 1).set?.updated, [], "nothing new after the latest position")
    }

    func testEventsAreKeptPerDevice() {
        let gps = bus.attach(FakeDevice(name: "GPS", serial: "GPS9", location: 2))
        hotplug()
        phone.addOnDevice("IMG.jpg")
        poll()
        XCTAssertEqual(changeSet(since: 0, on: phone).set?.latestSeq, 1)
        XCTAssertEqual(changeSet(since: 0, on: gps).set?.latestSeq, 0)
    }

    func testObjectRemovedOnDeviceIsReportedAsDeletion() {
        let id = phone.add("old.jpg")
        _ = status()
        phone.removeOnDevice(id)
        poll()
        XCTAssertEqual(changeSet(since: 0).set?.deleted, [id])
    }

    func testAddedThenRemovedCollapsesToDeletion() {
        _ = status()
        let id = phone.addOnDevice("tmp.jpg")
        phone.removeOnDevice(id)
        poll()
        let set = changeSet(since: 0).set
        XCTAssertEqual(set?.updated, [])
        XCTAssertEqual(set?.deleted, [id])
        XCTAssertEqual(set?.latestSeq, 2)
    }

    func testStorageChangeExpiresTheAnchor() {
        _ = status()
        phone.pendingEvents = [.storageChanged]
        poll()
        XCTAssertEqual(changeSet(since: 0).set?.expired, true)
    }

    func testJournalOverflowExpiresOldAnchors() {
        _ = status()
        phone.pendingEvents = (0..<(AgentService.journalLimit + 1)).map { .objectRemoved(UInt32(10_000 + $0)) }
        poll()
        XCTAssertEqual(changeSet(since: 0).set?.expired, true)
        XCTAssertEqual(changeSet(since: 1).set?.expired, false)
    }

    func testChangesWithoutOpenDeviceFailInsteadOfOpening() {
        XCTAssertEqual(changeSet(since: 0).error?.mtpFailure, .noDevice)
        XCTAssertFalse(phone.isOpen)
    }

    func testReopenedSessionStartsANewJournal() {
        let first = status()!
        phone.addOnDevice("a.jpg")
        poll()
        bus.detach(phone)
        hotplug()
        bus.attach(phone)
        hotplug()
        let second = status()!
        XCTAssertNotEqual(first.sessionID, second.sessionID)
        XCTAssertEqual(second.changeSeq, 0)
    }

    func testLostEventChannelWithDeadLinkDropsSession() {
        _ = status()
        phone.alive = false
        phone.pendingEvents = [.linkLost]
        poll()
        XCTAssertEqual(phone.closeCount, 1)
    }

    // MARK: - Objects

    func testItemForMissingObjectIsNoSuchObject() {
        let key = phone.key
        let (_, error): (Data?, NSError?) = call { reply in
            service.item(device: key, objectID: 999) { reply(($0, $1)) }
        }
        XCTAssertEqual(error?.mtpFailure, .noSuchObject)
        XCTAssertTrue(phone.isOpen, "a missing object is not a transport failure")
    }

    func testNonRecursiveDeleteOfNonEmptyFolderIsRefused() {
        let folder = phone.add("Camera", folder: true)
        phone.add("a.jpg", parent: folder)
        XCTAssertEqual(delete(folder, recursive: false)?.mtpFailure, .directoryNotEmpty)
        XCTAssertNotNil(phone.objects[folder])
    }

    func testRecursiveDeleteRemovesTree() {
        let folder = phone.add("Camera", folder: true)
        let sub = phone.add("Old", parent: folder, folder: true)
        phone.add("a.jpg", parent: folder)
        phone.add("b.jpg", parent: sub)
        let keep = phone.add("keep.jpg")
        XCTAssertNil(delete(folder, recursive: true))
        XCTAssertEqual(Array(phone.objects.keys), [keep])
    }

    func testCreateFolderRefusesCaseInsensitiveDuplicate() {
        phone.add("Download", folder: true)
        let key = phone.key
        let (id, error): (UInt32, NSError?) = call { reply in
            service.createFolder(device: key, parent: 0, name: "download") { reply(($0, $1)) }
        }
        XCTAssertEqual(id, 0)
        XCTAssertEqual(error?.mtpFailure, .nameCollision)
    }

    func testRenameToOwnNameWithDifferentCaseIsAllowed() {
        let id = phone.add("photo.jpg")
        let key = phone.key
        let error: NSError? = call { reply in
            service.rename(device: key, objectID: id, to: "Photo.jpg") { reply($0) }
        }
        XCTAssertNil(error)
        XCTAssertEqual(phone.objects[id]?.name, "Photo.jpg")
    }

    func testMoveUnsupportedKeepsSession() {
        let folder = phone.add("Dst", folder: true)
        let id = phone.add("a.jpg")
        phone.supportsMove = false
        let key = phone.key
        let error: NSError? = call { reply in
            service.move(device: key, objectID: id, toParent: folder) { reply($0) }
        }
        XCTAssertEqual(error?.mtpFailure, .unsupported)
        XCTAssertTrue(phone.isOpen)
    }

    func testUploadAddsObject() throws {
        let handle = try XCTUnwrap(FileHandle(forReadingAtPath: "/dev/null"))
        let key = phone.key
        let (id, error): (UInt32, NSError?) = call { reply in
            service.upload(device: key, parent: 0, name: "w.jpg", size: 10, modified: 0, from: handle) { reply(($0, $1)) }
        }
        XCTAssertNil(error)
        XCTAssertEqual(phone.objects[id]?.name, "w.jpg")
    }

    // MARK: - Name checks

    private func upload(_ name: String, to parent: UInt32 = 0) -> (id: UInt32, error: NSError?) {
        let source = FileHandle(forReadingAtPath: "/dev/null")!
        return call { reply in
            service.upload(device: phone.key, parent: parent, name: name, size: 1, modified: 0, from: source) { reply(($0, $1)) }
        }
    }

    func testManyUploadsToOneFolderListItOnce() {
        let folder = phone.add("Music", folder: true)
        for n in 1...50 { XCTAssertNil(upload("\(n).mp3", to: folder).error) }
        XCTAssertEqual(phone.listCount, 1)
        XCTAssertEqual(upload("7.MP3", to: folder).error?.mtpFailure, .nameCollision)
        XCTAssertEqual(phone.listCount, 1)
    }

    func testNameCheckSeesChangesMadeOnTheDevice() {
        XCTAssertNil(upload("a").error)
        let added = phone.addOnDevice("b")
        poll()
        XCTAssertEqual(upload("B").error?.mtpFailure, .nameCollision)
        phone.removeOnDevice(added)
        poll()
        XCTAssertNil(upload("b").error)
        XCTAssertEqual(phone.listCount, 1)
    }

    func testNameCheckWithoutDeviceEvents() throws {
        let old = upload("a").id
        // Gone without an event: the clash is read again before it is refused.
        try phone.delete(id: old)
        XCTAssertNil(upload("a").error)
        phone.add("b")
        clock += FolderNames.minAge
        XCTAssertEqual(upload("b").error?.mtpFailure, .nameCollision)
    }

    func testNameCheckFollowsRenameMoveAndDelete() {
        let folder = phone.add("Dst", folder: true)
        let id = upload("a").id
        let key = phone.key
        let renamed: NSError? = call { service.rename(device: key, objectID: id, to: "b", reply: $0) }
        XCTAssertNil(renamed)
        XCTAssertEqual(upload("b").error?.mtpFailure, .nameCollision)
        XCTAssertNil(upload("a").error)
        XCTAssertNil(upload("c", to: folder).error)
        let moved: NSError? = call { service.move(device: key, objectID: id, toParent: folder, reply: $0) }
        XCTAssertNil(moved)
        XCTAssertEqual(upload("b", to: folder).error?.mtpFailure, .nameCollision)
        XCTAssertNil(upload("b").error)
        XCTAssertNil(delete(id, recursive: false))
        XCTAssertNil(upload("b", to: folder).error)
        XCTAssertEqual(phone.listCount, 2)
    }

    func testFailedUploadListsAgain() {
        XCTAssertNil(upload("a").error)
        phone.failNext = MtpError(.failed, "refused")
        XCTAssertEqual(upload("b").error?.mtpFailure, .failed)
        XCTAssertNil(upload("b").error)
        XCTAssertEqual(phone.listCount, 2)
    }

    func testNameCheckEndsWithTwoNamesThatDifferInCase() {
        // Dictionary order varies, so try many folders.
        for n in 0..<60 {
            let folder = phone.add("F\(n)", folder: true)
            for k in 0..<n { phone.add("pad\(k)", parent: folder) }
            phone.add("a.txt", parent: folder)
            phone.add("A.txt", parent: folder)
            XCTAssertEqual(upload("a.TXT", to: folder).error?.mtpFailure, .nameCollision)
        }
    }

    func testUnreadableObjectDoesNotBlockUploads() {
        XCTAssertNil(upload("a").error)
        phone.unreadable = [777]
        phone.pendingEvents = [.objectAdded(777)]
        XCTAssertNil(upload("b").error)
        XCTAssertEqual(upload("A").error?.mtpFailure, .nameCollision)
    }

    func testNameCheckSeesEventsNotPolledYet() {
        XCTAssertNil(upload("a").error)
        phone.addOnDevice("b")
        XCTAssertEqual(upload("B").error?.mtpFailure, .nameCollision)
    }

    func testNameChecksKeepStorageAreasApart() {
        phone.storages.append(card)
        func toCard(_ name: String) -> NSError? {
            let source = FileHandle(forReadingAtPath: "/dev/null")!
            let (_, error): (UInt32, NSError?) = call { reply in
                service.upload(device: cardKey, parent: 0, name: name, size: 1, modified: 0, from: source) { reply(($0, $1)) }
            }
            return error
        }
        XCTAssertNil(upload("a").error)
        XCTAssertNil(toCard("a"))
        XCTAssertEqual(toCard("A")?.mtpFailure, .nameCollision)
        phone.add("z", storageID: card.id)
        phone.pendingEvents = [.storageChanged]
        XCTAssertEqual(toCard("z")?.mtpFailure, .nameCollision)
    }

    func testListingAgeGrowsWithTheTimeItTook() {
        var names = FolderNames()
        let folder = FolderNames.Folder(storageID: 1, parent: PTP.all)
        names.set([], in: folder, started: clock, finished: clock + 20)
        names.expire(at: clock + 219)
        XCTAssertTrue(names.isListed(.init(storageID: 1, parent: 0)))
        names.expire(at: clock + 220)
        XCTAssertFalse(names.isListed(folder))
    }

    func testUploadRoundTripsDoNotGrowWithTheFolder() throws {
        final class SimBus: MtpBus {
            let sim = SimulatedMTPDevice()
            func detect() throws -> [RawDeviceInfo] { [RawDeviceInfo(location: 1, vendor: 1, product: 2)] }
            func open(_ device: RawDeviceInfo) throws -> MtpDevice { try NativeMtpDevice(transport: sim) }
        }
        let simBus = SimBus()
        for n in 0..<200 { simBus.sim.add("old\(n)") }
        let sim = AgentService(bus: simBus)
        let data: Data? = call { reply in sim.overview { reply($0) } }
        let key = try JSONDecoder().decode(AgentOverview.self, from: XCTUnwrap(data)).devices[0].key
        func send(_ name: String) -> NSError? {
            let source = FileHandle(forReadingAtPath: "/dev/null")!
            let (_, error): (UInt32, NSError?) = call { reply in
                sim.upload(device: key, parent: 0, name: name, size: 0, modified: 0, from: source) { reply(($0, $1)) }
            }
            return error
        }
        for n in 0..<100 { XCTAssertNil(send("new\(n)")) }
        XCTAssertEqual(simBus.sim.operations.filter { $0 == PTP.Op.getObjectHandles }.count, 1)
        XCTAssertLessThan(simBus.sim.operations.filter { $0 == PTP.Op.getObjectInfo }.count, 210)
        simBus.sim.event(PTP.Event.objectAdded, simBus.sim.add("b"))
        XCTAssertEqual(send("B")?.mtpFailure, .nameCollision)
    }

    // MARK: - Interrupted sessions

    private var lost: [String] {
        changes.compactMap { if case .lost(let key, _) = $0 { return key } else { return nil } }
    }

    func testFailedTransferKeepsTheLocationWhileAttached() {
        let folder = phone.add("Music", folder: true)
        XCTAssertNil(upload("a", to: folder).error)
        phone.failNext = MtpError(.disconnected, "cancelled")
        XCTAssertEqual(upload("b", to: folder).error?.mtpFailure, .disconnected)
        XCTAssertEqual(lost, [])
        XCTAssertNil(upload("b", to: folder).error)
    }

    func testLocationIsAddedAgainWhenHandlesChanged() {
        let folder = phone.add("Music", folder: true)
        XCTAssertNil(upload("a", to: folder).error)
        bus.onOpen = { [unowned self] _ in self.phone.renumber() }
        phone.failNext = MtpError(.disconnected, "link down")
        _ = upload("b", to: folder)
        XCTAssertEqual(lost, [phone.key])
        guard case .opened? = changes.last else { return XCTFail("the location must come back") }
    }

    /// Break the session, and let the phone come back with other handles.
    private func reconnectRenumbered() {
        bus.onOpen = { [unowned self] _ in self.phone.renumber() }
        phone.failNext = MtpError(.disconnected, "link down")
        changes = []
        _ = list()
        _ = list()
    }

    func testFoldersOnlySeenInAListingAreChecked() {
        phone.add("Music", folder: true)
        _ = list()
        reconnectRenumbered()
        XCTAssertEqual(lost, [phone.key])
    }

    func testLocationIsNotReportedOpenBeforeItsHandlesAreChecked() {
        phone.add("Music", folder: true)
        _ = list()
        reconnectRenumbered()
        XCTAssertEqual(changes, [.lost(key: phone.key, error: .disconnected), .opened(status()!)])
    }

    func testRenamedFolderIsStillKnown() {
        let folder = phone.add("Music", folder: true)
        _ = list()
        XCTAssertNil(call { service.rename(device: phone.key, objectID: folder, to: "Songs", reply: $0) } as NSError?)
        phone.failNext = MtpError(.disconnected, "link down")
        _ = list()
        _ = list()
        XCTAssertEqual(lost, [], "the same folder under its new name")
        reconnectRenumbered()
        XCTAssertEqual(lost, [phone.key])
    }

    func testLocationIsLostOnlyWhenADeviceThatCannotOpenIsUnplugged() {
        _ = list()
        bus.failures[phone.info.location] = MtpError(.failed, "no answer")
        phone.failNext = MtpError(.disconnected, "link down")
        _ = list()
        XCTAssertEqual(lost, [])
        bus.detach(phone)
        clock += AgentService.rescanInterval
        poll()
        XCTAssertEqual(lost, [phone.key])
    }
}
