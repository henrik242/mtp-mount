// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest

final class UploadTests: XCTestCase {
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

        let empty = try await FP.removeKeepingUploads(domain, kept: kept) { _, _ in folder }
        XCTAssertNil(empty)
        let none = try await FP.removeKeepingUploads(domain, kept: kept) { _, _ in nil }
        XCTAssertNil(none)
        XCTAssertEqual(kept.folders, [])

        try Data("x".utf8).write(to: folder.appendingPathComponent("a"))
        let found = try await FP.removeKeepingUploads(domain, kept: kept) { _, mode in
            XCTAssertEqual(mode, .preserveDirtyUserData)
            return folder
        }
        XCTAssertEqual(found, folder)
        XCTAssertEqual(kept.folders.map(\.path), [folder.path])
    }
}
