// SPDX-License-Identifier: GPL-2.0-or-later
import Darwin
import Foundation
import os

private let log = Logger(subsystem: MtpAgentConfig.logSubsystem, category: "usb")

/// Stops the macOS camera service (`ptpcamerad`) when it holds a device.
/// launchd starts it again by itself; the new process does not claim a device
/// that the agent already holds.
enum CameraService {
    /// Stop `owner` if it is the camera service. Returns true once it is gone.
    static func stop(_ owner: UsbOwner) -> Bool {
        // Check the name of the live process, not only the registry's, so a
        // reused pid is never signalled.
        guard owner.isCameraService, processName(owner.pid) == UsbOwner.cameraService else {
            log.error("not stopping pid \(owner.pid): it isn't \(UsbOwner.cameraService, privacy: .public)")
            return false
        }
        for signal in [SIGTERM, SIGKILL] {
            log.notice("sending signal \(signal) to \(UsbOwner.cameraService, privacy: .public) (pid \(owner.pid))")
            guard kill(owner.pid, signal) == 0 else { return errno == ESRCH }
            if waitForExit(owner.pid, timeout: 1.5) { return true }
        }
        return false
    }

    private static func processName(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    private static func waitForExit(_ pid: Int32, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if kill(pid, 0) != 0 && errno == ESRCH { return true }
            Thread.sleep(forTimeInterval: 0.05)
        } while Date() < deadline
        return false
    }
}
