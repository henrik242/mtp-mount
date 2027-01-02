// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Folder listings for re-imports. After a reset or a reimport the system asks
/// to adopt every item it has, one at a time, and each one needs its parent's
/// listing: without this, a folder of n items is listed n times over USB.
/// Requests for one folder that arrive together share one listing. It can be
/// old, so read a match again before you adopt it. Not for enumerating.
final class SiblingCache {
    static let minAge: TimeInterval = 30
    /// A listing is kept for this many times as long as it took to read, so
    /// that reading again stays a small part of a long import.
    static let ageFactor: Double = 10

    typealias Completion = (Result<MtpEntry?, Error>) -> Void

    private struct Key: Hashable {
        let name: String
        let isFolder: Bool

        init(_ name: String, isFolder: Bool) {
            self.name = name.folding(options: .caseInsensitive, locale: nil)
            self.isFolder = isFolder
        }

        init(_ entry: MtpEntry) { self.init(entry.name, isFolder: entry.isFolder) }
    }

    private struct Listing {
        var entries: [Key: MtpEntry]
        let expires: Date
    }

    /// A listing on its way, and what happened to the folder meanwhile.
    private struct Fetch {
        var waiting: [(key: Key, completion: Completion)] = []
        var added: [MtpEntry] = []
        var outdated = false
    }

    private let lock = NSLock()
    private var listings: [UInt32: Listing] = [:]
    private var fetches: [UInt32: Fetch] = [:]
    private let fetch: (UInt32, @escaping (Result<[MtpEntry], Error>) -> Void) -> Void
    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init,
         fetch: @escaping (UInt32, @escaping (Result<[MtpEntry], Error>) -> Void) -> Void) {
        self.fetch = fetch
        self.now = now
    }

    static func matches(_ entry: MtpEntry, _ name: String, isFolder: Bool) -> Bool {
        Key(entry) == Key(name, isFolder: isFolder)
    }

    /// The entry in `parent` called `name`, ignoring case, or nil.
    func find(_ name: String, isFolder: Bool, in parent: UInt32, completion: @escaping Completion) {
        let key = Key(name, isFolder: isFolder)
        lock.lock()
        let started = now()
        if let listing = listings[parent], started < listing.expires {
            lock.unlock()
            completion(.success(listing.entries[key]))
            return
        }
        let first = fetches[parent] == nil
        fetches[parent, default: Fetch()].waiting.append((key, completion))
        lock.unlock()
        guard first else { return }
        fetch(parent) { result in
            self.lock.lock()
            let fetch = self.fetches.removeValue(forKey: parent) ?? Fetch()
            let entries = result.map { listed in
                Dictionary((listed + fetch.added).map { (Key($0), $0) }, uniquingKeysWith: { _, b in b })
            }
            if case .success(let entries) = entries, !fetch.outdated {
                let finished = self.now()
                let age = max(Self.minAge, finished.timeIntervalSince(started) * Self.ageFactor)
                self.listings[parent] = Listing(entries: entries, expires: finished.addingTimeInterval(age))
            }
            self.lock.unlock()
            for (key, completion) in fetch.waiting { completion(entries.map { $0[key] }) }
        }
    }

    /// `entry` was created in `parent`.
    func add(_ entry: MtpEntry, to parent: UInt32) {
        lock.lock()
        listings[parent]?.entries[Key(entry)] = entry
        fetches[parent]?.added.append(entry)
        lock.unlock()
    }

    /// The listing of `parent` is wrong.
    func invalidate(_ parent: UInt32) {
        lock.lock()
        listings[parent] = nil
        fetches[parent]?.outdated = true
        lock.unlock()
    }
}
