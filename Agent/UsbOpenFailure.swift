// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Turns a failed open of a USB interface into an `MtpError`. IOUSBHost wraps
/// the cause ("Failed [super init]" around "Exclusive open of usb object
/// failed"), so the whole underlying-error chain is checked, and the registry's
/// `UsbExclusiveOwner` names the process that holds the interface.
enum UsbOpenFailure {
    /// kIOReturnExclusiveAccess
    static let exclusiveAccess = Int32(bitPattern: 0xE000_02C5)

    /// `interfaceOwner` holds the interface itself, which is enough to call the
    /// device busy. `deviceOwner` holds something above it, which counts only
    /// when the error also says exclusive access.
    static func error(for error: Error, interfaceOwner: UsbOwner?, deviceOwner: UsbOwner?,
                      ownPID: Int32) -> MtpError {
        let exclusive = codes(error).contains(exclusiveAccess)
        let owner = [interfaceOwner, exclusive ? deviceOwner : nil]
            .compactMap { $0 }.first { $0.pid != ownPID }
        guard exclusive || owner != nil else {
            return MtpError(.noDevice, "Couldn't open the USB interface: \(error.localizedDescription)")
        }
        return busy(owner)
    }

    static func busy(_ owner: UsbOwner?) -> MtpError {
        guard let owner else {
            return MtpError(.deviceBusy,
                "Found a device but couldn't open it. Another app is probably using it (Image Capture, "
                + "Android File Transfer, OpenMTP or the device maker's sync app). Quit that app, "
                + "then reconnect the device.")
        }
        if owner.isCameraService {
            return MtpError(.deviceBusy,
                "The macOS camera service (\(UsbOwner.cameraService)) holds the device, so MtpMount can't "
                + "open it. Open MtpMount and click Release Device.",
                owner: owner)
        }
        return MtpError(.deviceBusy, "\(owner.name) is using the device. Quit it, then reconnect the device.",
                        owner: owner)
    }

    /// The camera service was stopped but the device is still held, or it
    /// couldn't be stopped.
    static let releaseFailed = MtpError(.deviceBusy,
        "Couldn't release the device. Disconnect it, then connect it again.")

    /// The codes of `error` and of every error under it. The cap guards
    /// against a chain that loops.
    private static func codes(_ error: Error) -> [Int32] {
        var result: [Int32] = []
        var current: NSError? = error as NSError
        while let e = current, result.count < 8 {
            result.append(Int32(truncatingIfNeeded: e.code))
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return result
    }
}

extension UsbOwner {
    /// Parse a `UsbExclusiveOwner` value; nil if it isn't "pid <n>, <name>".
    init?(registryValue: String) {
        let parts = registryValue.split(separator: ",", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        let pidPart = parts[0].trimmingCharacters(in: .whitespaces)
        guard pidPart.hasPrefix("pid "), let pid = Int32(pidPart.dropFirst(4).trimmingCharacters(in: .whitespaces)),
              pid > 0 else { return nil }
        let name = parts[1].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        self.init(pid: pid, name: name)
    }
}
