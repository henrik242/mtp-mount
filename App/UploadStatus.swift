// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// What is left to send to a device. Finder shows a copy as done when the
/// files are in the Mac's own copy of the location, before they are sent.
struct UploadStatus: Equatable {
    let filesDone: Int
    let filesTotal: Int
    let fraction: Double

    /// Nil when nothing is being sent.
    init?(_ progress: Progress) {
        guard let total = progress.fileTotalCount, total > 0 else { return nil }
        let done = min(progress.fileCompletedCount ?? 0, total)
        // All bytes can be sent before the last files are done.
        if progress.isFinished && done == total { return nil }
        filesTotal = total
        filesDone = done
        fraction = min(max(progress.fractionCompleted, 0), 1)
    }

    var text: String {
        "Copying to the device: \(filesDone.formatted()) of \(filesTotal.formatted()) file\(filesTotal == 1 ? "" : "s"). Don't disconnect it yet."
    }
}
