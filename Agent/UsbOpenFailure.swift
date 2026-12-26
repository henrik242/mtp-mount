// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Turns a failed open of a USB interface into an `MtpError`. IOUSBHost wraps
/// the cause ("Failed [super init]" around "Exclusive open of usb object
/// failed"), so the whole underlying-error chain is checked, and the registry's
/// `UsbExclusiveOwner` names the process that holds the interface.
enum UsbOpenFailure {
    static let exclusiveAccess = Int32(bitPattern: 0xE000_02C5)

    /// The codes of `error` and of every error under it.
    static func codes(_ error: Error) -> [Int32] {
        var result: [Int32] = []
        var current: NSError? = error as NSError
        while let e = current, result.count < 8 {
            result.append(Int32(truncatingIfNeeded: e.code))
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return result
    }

    static func error(for error: Error, owner: UsbOwner?, ownPID: Int32) -> MtpError {
        let owner = owner?.pid == ownPID ? nil : owner
        guard owner != nil || codes(error).contains(exclusiveAccess) else {
            return MtpError(.noDevice, "Couldn't open the USB interface: \(error.localizedDescription)")
        }
        return busy(owner)
    }

    static func busy(_ owner: UsbOwner?) -> MtpError {
        guard let owner else {
            return MtpError(.deviceBusy,
                "Found a device but couldn't open it. Another app is probably using it (Image Capture, "
                + "Android File Transfer, OpenMTP or the device maker's sync app). Quit that app and try again.")
        }
        if owner.isCameraService {
            return MtpError(.deviceBusy,
                "The macOS camera service (ptpcamerad) holds the device, so MtpMount can't open it. "
                + "In MtpMount, click Release Device to stop the service. macOS starts it again by itself.",
                owner: owner)
        }
        return MtpError(.deviceBusy,
            "\(owner.name) (pid \(owner.pid)) is using the device. Quit it, then reconnect the device.",
            owner: owner)
    }
}
