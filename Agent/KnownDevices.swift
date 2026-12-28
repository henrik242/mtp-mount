// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The USB vendor and product ids of devices the helper has opened, so it can
/// take them from the camera service when they are attached again. The serial
/// number is only known after an open, so the ids are all there is to go by.
final class KnownDevices {
    static let defaultsKey = "knownDevices"
    private let defaults: UserDefaults?
    private var ids: Set<String>

    /// With nil, the list is kept in memory only.
    init(defaults: UserDefaults?) {
        self.defaults = defaults
        ids = Set(defaults?.stringArray(forKey: Self.defaultsKey) ?? [])
    }

    func contains(_ raw: RawDeviceInfo) -> Bool { ids.contains(Self.id(raw)) }

    func remember(_ raw: RawDeviceInfo) {
        guard ids.insert(Self.id(raw)).inserted else { return }
        defaults?.set(ids.sorted(), forKey: Self.defaultsKey)
    }

    private static func id(_ raw: RawDeviceInfo) -> String {
        String(format: "%04x:%04x", raw.vendor, raw.product)
    }
}
