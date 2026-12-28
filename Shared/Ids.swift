// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import FileProvider

/// Each storage area has a File Provider domain. Its display name appears
/// in Finder's sidebar and is used for its ~/Library/CloudStorage folder.
enum FP {
    /// Changed when the item metadata the extension reports changes (2: file
    /// system flags). The app then has the system fetch all items again.
    static let itemMetadataFormat = 2

    /// Domains created by earlier versions (one shared location), removed on launch.
    static let legacyDomainIdentifiers: Set<String> = ["GarminEdge", "MtpDevice"]

    static func domain(forDevice key: String, name: String) -> NSFileProviderDomain {
        NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: key), displayName: name)
    }

    /// The location key (see `DeviceKey`) that routes requests to the device
    /// and storage area.
    static func locationKey(of domain: NSFileProviderDomain) -> String? {
        DeviceKey.isDeviceKey(domain.identifier.rawValue) ? domain.identifier.rawValue : nil
    }

    /// A manager for an existing domain (the display name doesn't matter for lookup).
    static func manager(forDevice key: String) -> NSFileProviderManager? {
        NSFileProviderManager(for: domain(forDevice: key, name: key))
    }
}
