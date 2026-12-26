// SPDX-License-Identifier: GPL-2.0-or-later
import Darwin
import Foundation
import os

private let log = Logger(subsystem: MtpAgentConfig.logSubsystem, category: "usb")

/// Stops the macOS camera service (`ptpcamerad`) when it holds a device.
/// launchd starts it again by itself.
enum CameraService {
    /// Kill `owner` if it is the camera service. True if the signal was sent
    /// or the process is gone already. The caller waits for the device.
    static func stop(_ owner: UsbOwner,
                     processName: (Int32) -> String? = CameraService.processName,
                     kill: (Int32) -> Bool = CameraService.kill) -> Bool {
        // Check the name of the live process, not only the registry's, so a
        // reused pid is never signalled.
        guard owner.isCameraService, processName(owner.pid) == UsbOwner.cameraService else {
            log.error("not stopping pid \(owner.pid): it isn't \(UsbOwner.cameraService, privacy: .public)")
            return false
        }
        log.notice("stopping \(UsbOwner.cameraService, privacy: .public) (pid \(owner.pid))")
        return kill(owner.pid)
    }

    static func processName(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    /// It keeps no user data, so it gets SIGKILL, as `killall -9` does.
    static func kill(_ pid: Int32) -> Bool {
        Darwin.kill(pid, SIGKILL) == 0 || errno == ESRCH
    }
}
