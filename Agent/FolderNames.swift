// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The names in recently listed folders, for name-collision checks. Listing a
/// folder costs a USB round trip per item, so without this, copying n files
/// into one folder costs n² of them.
///
/// Kept current by our own writes and by device events. Some devices send no
/// events, so a listing also expires.
struct FolderNames {
    struct Folder: Hashable {
        let storageID: UInt32
        let parent: UInt32

        init(storageID: UInt32, parent: UInt32) {
            self.storageID = storageID
            // GetObjectInfo can report either root sentinel.
            self.parent = parent == PTP.all ? MtpAgentConfig.rootParent : parent
        }
    }

    private struct Listing {
        var names: [UInt32: String]
        let expires: Date
    }

    static let minAge: TimeInterval = 30
    /// A listing is kept for this many times as long as it took to read, so
    /// that reading again stays a small part of a long copy.
    static let ageFactor: Double = 10

    private var listings: [Folder: Listing] = [:]
    /// Objects that may have changed since they were read.
    private(set) var unread: Set<UInt32> = []

    private static func fold(_ name: String) -> String { name.folding(options: .caseInsensitive, locale: nil) }

    mutating func set(_ entries: [MtpEntry], in folder: Folder, started: Date, finished: Date) {
        expire(at: finished)
        let age = max(Self.minAge, finished.timeIntervalSince(started) * Self.ageFactor)
        listings[folder] = Listing(names: Dictionary(entries.map { ($0.id, Self.fold($0.name)) },
                                                     uniquingKeysWith: { _, b in b }),
                                   expires: finished.addingTimeInterval(age))
    }

    /// Drop the listings that are too old at `date`.
    mutating func expire(at date: Date) {
        listings = listings.filter { $0.value.expires > date }
        if listings.isEmpty { unread = [] }
    }

    func isListed(_ folder: Folder) -> Bool { listings[folder] != nil }

    /// The object in `folder` called `name`, ignoring case.
    func object(named name: String, in folder: Folder, excluding: UInt32?) -> UInt32? {
        let name = Self.fold(name)
        return listings[folder]?.names.first { $0.key != excluding && $0.value == name }?.key
    }

    /// Whether the object `id` in `folder` is called `name`, ignoring case.
    func isNamed(_ id: UInt32, _ name: String, in folder: Folder) -> Bool {
        listings[folder]?.names[id] == Self.fold(name)
    }

    /// The object as just read from the device.
    mutating func update(_ entry: MtpEntry) {
        unread.remove(entry.id)
        for folder in listings.keys { listings[folder]?.names[entry.id] = nil }
        listings[Folder(storageID: entry.storageID, parent: entry.parentID)]?.names[entry.id] = Self.fold(entry.name)
    }

    /// The object may have changed; read it before the next check.
    mutating func markUnread(_ id: UInt32) {
        if !listings.isEmpty { unread.insert(id) }
    }

    mutating func remove(_ id: UInt32) {
        unread.remove(id)
        listings = listings.filter { $0.key.parent != id }
        for folder in listings.keys { listings[folder]?.names[id] = nil }
    }

    mutating func removeAll() {
        listings = [:]
        unread = []
    }
}
