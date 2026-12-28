// SPDX-License-Identifier: GPL-2.0-or-later
import FileProvider
import UniformTypeIdentifiers
import XCTest

final class MtpIDTests: XCTestCase {
    func testRootMapsToRootParent() {
        XCTAssertEqual(MtpID.listParent(for: .rootContainer), MtpAgentConfig.rootParent)
        XCTAssertNil(MtpID.objectID(for: .rootContainer))
    }

    func testObjectIdentifiersRoundTrip() {
        let id = MtpID.identifier(forObject: 16)
        XCTAssertEqual(id.rawValue, "16")
        XCTAssertEqual(MtpID.objectID(for: id), 16)
        XCTAssertEqual(MtpID.listParent(for: id), 16)
    }

    func testSystemContainersAndSentinelsAreNotObjects() {
        for raw in [NSFileProviderItemIdentifier.trashContainer, .workingSet,
                    NSFileProviderItemIdentifier("0"), NSFileProviderItemIdentifier("4294967295"),
                    NSFileProviderItemIdentifier("4294967296"), NSFileProviderItemIdentifier("abc")] {
            XCTAssertNil(MtpID.objectID(for: raw), raw.rawValue)
            XCTAssertNil(MtpID.listParent(for: raw), raw.rawValue)
        }
    }

    func testTopLevelParentsFoldToRoot() {
        XCTAssertEqual(MtpID.parentIdentifier(forParent: 0), .rootContainer)
        XCTAssertEqual(MtpID.parentIdentifier(forParent: 0xFFFF_FFFF), .rootContainer)
        XCTAssertEqual(MtpID.parentIdentifier(forParent: 7).rawValue, "7")
    }
}

final class FileProviderItemTests: XCTestCase {
    private func entry(_ name: String = "a.jpg", folder: Bool = false, size: UInt64 = 10,
                       parent: UInt32 = 0, modified: Double = 1_700_000_000) -> MtpEntry {
        MtpEntry(id: 5, parentID: parent, storageID: 1, name: name, size: size,
                 isFolder: folder, modified: modified)
    }

    func testRootCannotBeDeletedRenamedOrMoved() {
        let caps = FileProviderItem(root: "Galaxy S25").capabilities
        XCTAssertTrue(caps.contains(.allowsAddingSubItems))
        XCTAssertFalse(caps.contains(.allowsDeleting))
        XCTAssertFalse(caps.contains(.allowsRenaming))
        XCTAssertFalse(caps.contains(.allowsReparenting))
    }

    func testCapabilitiesNeverOfferInPlaceWritesOrTrash() {
        // (.allowsAddingSubItems is the same bit as .allowsWriting, so only
        // files can be checked for in-place writes.)
        XCTAssertFalse(FileProviderItem(entry: entry()).capabilities.contains(.allowsWriting))
        for item in [FileProviderItem(entry: entry()), FileProviderItem(entry: entry(folder: true))] {
            XCTAssertFalse(item.capabilities.contains(.allowsTrashing))
            XCTAssertTrue(item.capabilities.contains(.allowsDeleting))
        }
    }

    func testFolderAndFileAttributes() {
        let folder = FileProviderItem(entry: entry("Activity", folder: true))
        XCTAssertNil(folder.documentSize)
        XCTAssertEqual(folder.contentType, .folder)
        let file = FileProviderItem(entry: entry("notes.txt", size: 42))
        XCTAssertEqual(file.documentSize, 42)
        XCTAssertTrue(file.contentType.conforms(to: .plainText))
        XCTAssertNil(FileProviderItem(entry: entry(modified: 0)).contentModificationDate)
    }

    func testVersionTracksContentAndMetadata() {
        let base = FileProviderItem(entry: entry()).itemVersion
        XCTAssertTrue(base.isSame(as: FileProviderItem(entry: entry()).itemVersion))
        XCTAssertFalse(base.isSame(as: FileProviderItem(entry: entry(size: 11)).itemVersion))
        XCTAssertFalse(base.isSame(as: FileProviderItem(entry: entry(modified: 1)).itemVersion))
        XCTAssertFalse(base.isSame(as: FileProviderItem(entry: entry("b.jpg")).itemVersion))
        XCTAssertFalse(base.isSame(as: FileProviderItem(entry: entry(parent: 9)).itemVersion))
        // Both top-level parent encodings are the same location.
        XCTAssertTrue(base.isSame(as: FileProviderItem(entry: entry(parent: 0xFFFF_FFFF)).itemVersion))
    }

    func testEntryRoundTripsLargeSizesAndUnicode() throws {
        let original = entry("Løype 🚴‍♀️.gpx", size: 5_000_000_000)
        let decoded = try JSONDecoder().decode(MtpEntry.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
    }
}

final class ErrorMappingTests: XCTestCase {
    private func mapped(_ failure: MtpFailure) -> NSError {
        FileProviderErrors.map(NSError.mtp(failure, "msg")) as NSError
    }

    func testDeviceAbsenceIsServerUnreachable() {
        for failure in [MtpFailure.noDevice, .deviceBusy, .disconnected] {
            let e = mapped(failure)
            XCTAssertEqual(e.domain, NSFileProviderErrorDomain)
            XCTAssertEqual(e.code, NSFileProviderError.Code.serverUnreachable.rawValue)
            XCTAssertEqual(e.localizedDescription, "msg")
        }
    }

    func testObjectFailuresMapToFileProviderCodes() {
        let expected: [MtpFailure: NSFileProviderError.Code] = [
            .noSuchObject: .noSuchItem,
            .storageFull: .insufficientQuota,
            .directoryNotEmpty: .directoryNotEmpty,
            .nameCollision: .filenameCollision,
            .failed: .cannotSynchronize,
        ]
        for (failure, code) in expected {
            let e = mapped(failure)
            XCTAssertEqual(e.domain, NSFileProviderErrorDomain, "\(failure)")
            XCTAssertEqual(e.code, code.rawValue, "\(failure)")
        }
    }

    func testCocoaConventions() {
        XCTAssertEqual(mapped(.unsupported).code, NSFeatureUnsupportedError)
        XCTAssertEqual(mapped(.accessDenied).code, NSFileWriteNoPermissionError)
        XCTAssertEqual(mapped(.cancelled).code, NSUserCancelledError)
    }

    func testEveryFailureIsMappedAwayFromTheAgentDomain() {
        for failure in MtpFailure.allCases {
            XCTAssertNotEqual(mapped(failure).domain, MtpAgentConfig.errorDomain, "\(failure)")
        }
    }

    func testXPCFailuresAreServerUnreachable() {
        let e = FileProviderErrors.map(NSError(domain: NSCocoaErrorDomain, code: NSXPCConnectionInterrupted)) as NSError
        XCTAssertEqual(e.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(e.code, NSFileProviderError.Code.serverUnreachable.rawValue)
    }
}

final class SyncAnchorTests: XCTestCase {
    private func status(_ session: String, serial: String? = "S1") -> DeviceStatus {
        DeviceStatus(key: "mtp-S1", name: "Phone", serial: serial, sessionID: session, changeSeq: 0)
    }

    func testOfflineAnchor() {
        XCTAssertEqual(SyncAnchor.make(nil), SyncAnchor.offline)
        XCTAssertNil(SyncAnchor(SyncAnchor.offline))
        XCTAssertNil(SyncAnchor(Data("S1|x-1".utf8)), "anchors from older versions are not understood")
    }

    func testAnchorRoundTripsAndChangesWithSessionOrDevice() {
        let a = SyncAnchor.make(status("x-1"))
        XCTAssertEqual(SyncAnchor(a), SyncAnchor(serial: "S1", sessionID: "x-1", seq: 0))
        XCTAssertEqual(a, SyncAnchor.make(status("x-1")))
        XCTAssertNotEqual(a, SyncAnchor.make(status("x-2")))
        XCTAssertNotEqual(a, SyncAnchor.make(status("x-1", serial: "S2")))
    }

    func testAnchorContinuesOnlyTheSameSession() {
        let anchor = SyncAnchor(serial: "S1", sessionID: "x-1", seq: 3)
        func set(_ session: String, serial: String? = "S1", latest: UInt64 = 5, expired: Bool = false) -> ChangeSet {
            ChangeSet(serial: serial, sessionID: session, latestSeq: latest, expired: expired, updated: [], deleted: [])
        }
        XCTAssertTrue(anchor.continues(set("x-1")))
        XCTAssertFalse(anchor.continues(set("x-2")))
        XCTAssertFalse(anchor.continues(set("x-1", serial: "S2")))
        XCTAssertFalse(anchor.continues(set("x-1", expired: true)))
        XCTAssertFalse(anchor.continues(set("x-1", latest: 2)))
    }
}

final class UsbOpenFailureTests: XCTestCase {
    func testParsesTheRegistryOwner() {
        XCTAssertEqual(UsbOwner(registryValue: "pid 934, ptpcamerad"), UsbOwner(pid: 934, name: "ptpcamerad"))
        XCTAssertEqual(UsbOwner(registryValue: "pid 4557, mtpmount-agent")?.name, "mtpmount-agent")
        XCTAssertTrue(UsbOwner(registryValue: "pid 934, ptpcamerad")?.isCameraService == true)
        for bad in ["", "ptpcamerad", "pid x, a", "pid 0, a", "pid 5,", "934, ptpcamerad"] {
            XCTAssertNil(UsbOwner(registryValue: bad), bad)
        }
    }

    /// IOUSBHost's error around the exclusive-access cause.
    private func wrapped(_ code: Int32) -> NSError {
        let cause = NSError(domain: "IOUSBHostErrorDomain", code: Int(code),
                            userInfo: [NSLocalizedDescriptionKey: "Exclusive open of usb object failed."])
        return NSError(domain: "IOUSBHostErrorDomain", code: Int(Int32(bitPattern: 0xE000_02BC)),
                       userInfo: [NSLocalizedDescriptionKey: "Failed to create IOUSBHostInterface.",
                                  NSUnderlyingErrorKey: cause])
    }

    private let camerad = UsbOwner(pid: 934, name: "ptpcamerad")
    private let openMTP = UsbOwner(pid: 4321, name: "OpenMTP")

    private func failure(_ error: Error, interface: UsbOwner? = nil, device: UsbOwner? = nil,
                         ownPID: Int32 = 1) -> MtpError {
        UsbOpenFailure.error(for: error, interfaceOwner: interface, deviceOwner: device, ownPID: ownPID)
    }

    func testOnlyTheCameraServiceSkipsTheOpen() {
        let held = UsbOpenFailure.heldBeforeOpen(interfaceOwner: camerad, ownPID: 1)
        XCTAssertEqual(held?.owner, camerad)
        XCTAssertEqual(held?.kind, .deviceBusy)
        XCTAssertNil(UsbOpenFailure.heldBeforeOpen(interfaceOwner: nil, ownPID: 1))
        XCTAssertNil(UsbOpenFailure.heldBeforeOpen(interfaceOwner: openMTP, ownPID: 1), "it may let go")
        XCTAssertNil(UsbOpenFailure.heldBeforeOpen(interfaceOwner: camerad, ownPID: camerad.pid))
    }

    func testWrappedExclusiveAccessIsBusy() {
        let e = failure(wrapped(UsbOpenFailure.exclusiveAccess))
        XCTAssertEqual(e.kind, .deviceBusy)
        XCTAssertNil(e.owner)
    }

    func testPlainExclusiveAccessIsBusy() {
        let error = NSError(domain: "IOUSBHostErrorDomain", code: Int(UsbOpenFailure.exclusiveAccess))
        XCTAssertEqual(failure(error).kind, .deviceBusy)
    }

    func testUnrelatedChainIsNoDevice() {
        let error = NSError(domain: "x", code: -1)
        let middle = NSError(domain: "x", code: -1, userInfo: [NSUnderlyingErrorKey: error])
        let top = NSError(domain: "x", code: -1, userInfo: [NSUnderlyingErrorKey: middle])
        XCTAssertEqual(failure(top).kind, .noDevice)
    }

    /// `depth` errors, the last one exclusive access.
    private func chain(depth: Int) -> NSError {
        var error = NSError(domain: "x", code: Int(UsbOpenFailure.exclusiveAccess))
        for _ in 1..<depth { error = NSError(domain: "x", code: -1, userInfo: [NSUnderlyingErrorKey: error]) }
        return error
    }

    func testExclusiveAccessDeepInTheChain() {
        XCTAssertEqual(failure(chain(depth: 8)).kind, .deviceBusy)
        XCTAssertEqual(failure(chain(depth: 9)).kind, .noDevice, "the search stops, so a loop ends")
    }

    func testExclusiveAccessAsAPositiveCode() {
        let error = NSError(domain: "IOUSBHostErrorDomain", code: 0xE000_02C5)
        XCTAssertEqual(failure(error).kind, .deviceBusy)
    }

    func testInterfaceOwnerMakesItBusyWhateverTheCode() {
        let e = failure(wrapped(-1), interface: camerad)
        XCTAssertEqual(e.kind, .deviceBusy)
        XCTAssertEqual(e.owner, camerad)
        XCTAssertTrue(e.message.contains("ptpcamerad"))
        XCTAssertTrue(e.message.contains("Release Device"), "Finder shows this, so it says what to do in the app")
    }

    func testDeviceOwnerCountsOnlyWithExclusiveAccess() {
        XCTAssertEqual(failure(wrapped(-1), device: camerad).kind, .noDevice,
                       "an unrelated failure isn't blamed on the camera service")
        XCTAssertEqual(failure(wrapped(UsbOpenFailure.exclusiveAccess), device: camerad).owner, camerad)
        XCTAssertEqual(failure(wrapped(UsbOpenFailure.exclusiveAccess), interface: openMTP, device: camerad).owner,
                       openMTP, "the interface's own owner wins")
    }

    func testOtherOwnerIsNamedWithoutPid() {
        let e = failure(wrapped(-1), interface: openMTP)
        XCTAssertEqual(e.owner, openMTP)
        XCTAssertTrue(e.message.hasPrefix("OpenMTP is using the device"))
        XCTAssertFalse(e.message.contains("4321"))
    }

    func testOtherFailuresAreNoDevice() {
        let e = failure(wrapped(-1))
        XCTAssertEqual(e.kind, .noDevice)
        XCTAssertFalse(e.message.contains("interface"), "no USB words for the user")
    }

    func testOwnClaimIsNotBlamedOnAnotherApp() {
        let own = UsbOwner(pid: 77, name: "mtpmount-agent")
        let e = failure(wrapped(UsbOpenFailure.exclusiveAccess), interface: own, device: camerad, ownPID: 77)
        XCTAssertEqual(e.kind, .deviceBusy)
        XCTAssertNil(e.owner, "no Release Device for the camera service")
        XCTAssertEqual(e.message, UsbOpenFailure.heldByUs.message)
    }

    func testOwnerRoundTripsAndOldOverviewsDecode() throws {
        XCTAssertEqual(try JSONDecoder().decode(UsbOwner.self, from: JSONEncoder().encode(camerad)), camerad)
        let old = Data(#"{"devices":[],"problem":2,"message":"busy","ignoredDevices":[],"agentVersion":"0.2.8"}"#.utf8)
        let overview = try JSONDecoder().decode(AgentOverview.self, from: old)
        XCTAssertEqual(overview.problem, .deviceBusy)
        XCTAssertNil(overview.owner)
    }

    func testCameraServiceStopChecksTheLiveProcess() {
        var killed: [Int32] = []
        let kill: (Int32) -> Bool = { killed.append($0); return true }
        XCTAssertFalse(CameraService.stop(camerad, processName: { _ in "Safari" }, kill: kill),
                       "a reused pid is left alone")
        XCTAssertFalse(CameraService.stop(camerad, processName: { _ in nil }, kill: kill))
        XCTAssertFalse(CameraService.stop(openMTP, processName: { _ in "OpenMTP" }, kill: kill))
        XCTAssertEqual(killed, [])
        XCTAssertTrue(CameraService.stop(camerad, processName: { _ in "ptpcamerad" }, kill: kill))
        XCTAssertEqual(killed, [934])
    }
}
