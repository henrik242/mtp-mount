// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest

/// File Provider finds the extension for the app through the extension's
/// document group, so the app and the extension must both be in it.
final class ProjectConfigTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private func plist(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: root.appendingPathComponent(path))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    func testAppAndExtensionShareTheDocumentGroup() throws {
        let ext = try XCTUnwrap(plist("Extension/Info.plist")["NSExtension"] as? [String: Any])
        let group = try XCTUnwrap(ext["NSExtensionFileProviderDocumentGroup"] as? String)
        for entitlements in ["App/App.entitlements", "Extension/Extension.entitlements"] {
            let groups = try plist(entitlements)["com.apple.security.application-groups"] as? [String] ?? []
            XCTAssertTrue(groups.contains(group), "\(entitlements) must list \(group)")
        }
    }
}
