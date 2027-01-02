// SPDX-License-Identifier: GPL-2.0-or-later
import FileProvider
import XCTest

final class UploadTests: XCTestCase {
    private func progress(files: Int?, done: Int, units: Int64) -> Progress {
        let p = Progress(totalUnitCount: 100)
        p.completedUnitCount = units
        p.fileTotalCount = files
        p.fileCompletedCount = done
        return p
    }

    func testStatusCountsFiles() {
        let status = UploadStatus(progress(files: 3, done: 1, units: 50))
        XCTAssertEqual(status?.filesDone, 1)
        XCTAssertEqual(status?.filesTotal, 3)
        XCTAssertEqual(try XCTUnwrap(status?.fraction), 1.0 / 3, accuracy: 0.001)
    }

    func testOneLargeFileDoesNotFillTheBar() throws {
        let p = progress(files: 2_651, done: 1, units: 0)
        p.totalUnitCount = 1_586_000_000
        p.completedUnitCount = 1_573_000_000
        XCTAssertEqual(try XCTUnwrap(UploadStatus(p)).fraction, 0.37, accuracy: 0.01)
        p.fileTotalCount = 1
        p.fileCompletedCount = 0
        XCTAssertGreaterThan(try XCTUnwrap(UploadStatus(p)).fraction, 0.98)
    }

    func testNoStatusWhenNothingIsSent() {
        XCTAssertNil(UploadStatus(progress(files: 3, done: 3, units: 100)))
        XCTAssertNil(UploadStatus(progress(files: nil, done: 0, units: 0)))
    }

    func testKeptFoldersAreListedUntilForgottenOrGone() throws {
        let suite = "no.synth.mtpmount.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sub = folder.appendingPathComponent("Music")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        XCTAssertFalse(KeptUploads.hasFiles(folder))
        try Data("x".utf8).write(to: sub.appendingPathComponent("a.mp3"))
        XCTAssertTrue(KeptUploads.hasFiles(folder))

        let kept = KeptUploads(defaults: defaults)
        kept.add(folder)
        kept.add(folder)
        XCTAssertEqual(kept.folders.map(\.path), [folder.path])
        kept.forget(folder)
        XCTAssertEqual(kept.folders, [])
        kept.add(folder)
        try FileManager.default.removeItem(at: folder)
        XCTAssertEqual(kept.folders, [])
    }

    func testStatusStaysUntilTheLastFileIsDone() {
        XCTAssertEqual(UploadStatus(progress(files: 3, done: 1, units: 100))?.filesDone, 1)
    }

    func testRemovalKeepsAndRecordsUnsentFiles() async throws {
        let suite = "no.synth.mtpmount.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let kept = KeptUploads(defaults: defaults)
        let domain = FP.domain(forDevice: "mtp-X", name: "X")

        let empty = try await FP.removeKeepingUploads(domain, kept: kept, hasUnsent: { _ in true }) { _, _ in folder }
        XCTAssertNil(empty)
        let none = try await FP.removeKeepingUploads(domain, kept: kept, hasUnsent: { _ in true }) { _, _ in nil }
        XCTAssertNil(none)
        XCTAssertEqual(kept.folders, [])

        try Data("x".utf8).write(to: folder.appendingPathComponent("a"))
        let found = try await FP.removeKeepingUploads(domain, kept: kept, hasUnsent: { _ in true }) { _, mode in
            XCTAssertEqual(mode, .preserveDirtyUserData)
            return folder
        }
        XCTAssertEqual(found, folder)
        kept.forget(folder)

        var used: NSFileProviderManager.DomainRemovalMode?
        let sent = try await FP.removeKeepingUploads(domain, kept: kept, hasUnsent: { _ in false }) { _, mode in
            used = mode
            return folder
        }
        XCTAssertNil(sent)
        XCTAssertEqual(used, .removeAll)
        XCTAssertEqual(kept.folders, [])
        kept.add(folder)
        XCTAssertEqual(kept.folders.map(\.path), [folder.path])
    }

    func testFilesAreUnsentUnlessTheSystemSaysOtherwise() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appendingPathComponent(".DS_Store"))
        XCTAssertFalse(UnsentFiles.exist(below: folder))
        try Data("x".utf8).write(to: folder.appendingPathComponent("a"))
        XCTAssertTrue(UnsentFiles.exist(below: folder))
        XCTAssertTrue(UnsentFiles.exist(below: folder.appendingPathComponent("missing")))
    }

    func testUploadWindowSkipsShortCopiesAndStaysHidden() {
        var rules = UploadPanelRules()
        let start = Date()
        func update(_ sending: Set<String>, at seconds: TimeInterval) -> Set<String> {
            rules.update(sending: sending, now: start.addingTimeInterval(seconds))
        }
        XCTAssertEqual(update(["a"], at: 0), [])
        XCTAssertEqual(update(["a"], at: 2), ["a"])
        XCTAssertEqual(update([], at: 3), ["a"], "a short gap")
        XCTAssertEqual(update(["a"], at: 4), ["a"])
        rules.hide()
        XCTAssertEqual(update(["a", "b"], at: 5), [])
        XCTAssertEqual(update(["a", "b"], at: 7), ["b"], "only the hidden one stays hidden")
        XCTAssertEqual(update([], at: 10), [])
        XCTAssertEqual(update(["a"], at: 11), [])
        XCTAssertEqual(update(["a"], at: 13), ["a"], "a new copy shows again")
    }

    func testAnUploadThatDoesNotMoveIsStalled() throws {
        var stall = UploadStall()
        let start = Date()
        func check(done: Int, at seconds: TimeInterval) throws -> UploadStatus {
            try XCTUnwrap(stall.check(UploadStatus(progress(files: 3, done: done, units: 100)),
                                      now: start.addingTimeInterval(seconds)))
        }
        XCTAssertFalse(try check(done: 1, at: 0).stalled)
        XCTAssertFalse(try check(done: 1, at: 59).stalled)
        XCTAssertTrue(try check(done: 1, at: 60).stalled)
        XCTAssertTrue(try check(done: 1, at: 61).text.hasPrefix("Waiting to continue: 1 of 3 files"))
        XCTAssertFalse(try check(done: 2, at: 62).stalled, "it moves again")
        XCTAssertNil(stall.check(nil, now: start.addingTimeInterval(63)))
        XCTAssertFalse(try check(done: 2, at: 200).stalled, "a new upload")
    }

    func testKeptFoldersAddedByTwoProcessesAreBothListed() throws {
        let suite = "no.synth.mtpmount.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folders = try (0..<20).map { _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        defer {
            defaults.removePersistentDomain(forName: suite)
            folders.forEach { try? FileManager.default.removeItem(at: $0) }
        }
        // No lock is shared, as between the app and the helper.
        DispatchQueue.concurrentPerform(iterations: folders.count) {
            KeptUploads(defaults: UserDefaults(suiteName: suite)!).add(folders[$0])
        }
        let kept = KeptUploads(defaults: defaults)
        XCTAssertEqual(kept.folders.map(\.path), folders.map(\.path).sorted())
        kept.forget(folders[0])
        XCTAssertEqual(kept.folders.count, folders.count - 1)
    }

    func testTheAppRemovesALocationOnlyIfTheHelperDidNot() {
        var locations = DetachedLocations()
        let start = Date()
        func update(_ detached: Set<String>, at seconds: TimeInterval) -> Set<String> {
            locations.update(detached, now: start.addingTimeInterval(seconds))
        }
        XCTAssertEqual(update(["a"], at: 0), [])
        XCTAssertEqual(update(["a", "b"], at: 59), [])
        XCTAssertEqual(update(["a", "b"], at: 60), ["a"])
        XCTAssertEqual(update(["b"], at: 61), [], "the device is back")
        XCTAssertEqual(update(["a", "b"], at: 119), ["b"], "the time starts again")
    }
}
