// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The helper removes the location of an unplugged device. The app does it
/// only if the location stays: when both do it at once, one of them sees the
/// files go away and takes them for files that were not sent.
struct DetachedLocations {
    /// Long enough for the helper to look for unsent files among thousands.
    static let delay: TimeInterval = 60
    private var since: [String: Date] = [:]

    /// `detached`: the locations without a device now. Returns those to remove.
    mutating func update(_ detached: Set<String>, now: Date) -> Set<String> {
        since = Dictionary(uniqueKeysWithValues: detached.map { ($0, since[$0] ?? now) })
        return Set(since.filter { now.timeIntervalSince($0.value) >= Self.delay }.keys)
    }
}
