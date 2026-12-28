// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Folder listings for re-imports. After a reset or a reimport the system asks
/// to adopt every item it has, one at a time, and each one needs its parent's
/// listing: without this, a folder of n items is listed n times over USB.
/// Requests for one folder that arrive together share one listing, and a
/// listing is reused for `maxAge`. Only for adopting, not for enumerating.
final class SiblingCache {
    static let maxAge: TimeInterval = 30

    private struct Listing {
        let entries: [MtpEntry]
        let fetched: Date
    }

    private let lock = NSLock()
    private var listings: [UInt32: Listing] = [:]
    private var waiting: [UInt32: [(Result<[MtpEntry], Error>) -> Void]] = [:]
    private let fetch: (UInt32, @escaping (Result<[MtpEntry], Error>) -> Void) -> Void
    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init,
         fetch: @escaping (UInt32, @escaping (Result<[MtpEntry], Error>) -> Void) -> Void) {
        self.fetch = fetch
        self.now = now
    }

    func list(parent: UInt32, completion: @escaping (Result<[MtpEntry], Error>) -> Void) {
        lock.lock()
        if let listing = listings[parent], now().timeIntervalSince(listing.fetched) < Self.maxAge {
            lock.unlock()
            completion(.success(listing.entries))
            return
        }
        let first = waiting[parent] == nil
        waiting[parent, default: []].append(completion)
        lock.unlock()
        guard first else { return }
        fetch(parent) { result in
            self.lock.lock()
            if case .success(let entries) = result {
                self.listings[parent] = Listing(entries: entries, fetched: self.now())
            }
            let completions = self.waiting.removeValue(forKey: parent) ?? []
            self.lock.unlock()
            completions.forEach { $0(result) }
        }
    }

    /// Something was added to or removed from `parent`.
    func invalidate(_ parent: UInt32) {
        lock.lock()
        listings[parent] = nil
        lock.unlock()
    }
}
