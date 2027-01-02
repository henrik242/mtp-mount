// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// What is left to send to a device. Finder shows a copy as done when the
/// files are in the Mac's own copy of the location, before they are sent.
struct UploadStatus: Equatable {
    let filesDone: Int
    let filesTotal: Int
    let fraction: Double
    /// Nothing was sent for a while: the device is locked, or macOS waits.
    var stalled = false

    /// Each file costs USB round trips, about as long as sending this many
    /// bytes (measured on a Galaxy S25). By bytes alone, one large file fills
    /// the bar while thousands of small ones still wait.
    private static let bytesPerFile = 1_000_000.0

    /// Nil when nothing is being sent.
    init?(_ progress: Progress) {
        guard let total = progress.fileTotalCount, total > 0 else { return nil }
        let done = min(progress.fileCompletedCount ?? 0, total)
        // All bytes can be sent before the last files are done.
        if progress.isFinished && done == total { return nil }
        filesTotal = total
        filesDone = done
        let work = Double(progress.totalUnitCount) + Double(total) * Self.bytesPerFile
        let sent = Double(progress.completedUnitCount) + Double(done) * Self.bytesPerFile
        fraction = min(max(sent / work, 0), 1)
    }

    var text: String {
        let count = "\(filesDone.formatted()) of \(filesTotal.formatted()) file\(filesTotal == 1 ? "" : "s")"
        return stalled
            ? "Waiting to continue: \(count) copied. Keep the device connected and unlocked."
            : "Copying to the device: \(count). Don't disconnect it yet."
    }
}

/// Notices that an upload doesn't move.
struct UploadStall {
    static let delay: TimeInterval = 60
    private var last: (status: UploadStatus, since: Date)?

    mutating func check(_ status: UploadStatus?, now: Date) -> UploadStatus? {
        guard var status else {
            last = nil
            return nil
        }
        if last?.status != status { last = (status, now) }
        status.stalled = last.map { now.timeIntervalSince($0.since) >= Self.delay } ?? false
        return status
    }
}
