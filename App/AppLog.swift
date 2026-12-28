// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Reads what MtpMount's processes logged, with `/usr/bin/log`: a user can
/// read their own unified log that way, while `OSLogStore` only gives an app
/// its own process.
enum AppLog {
    /// The most lines shown, newest last.
    static let lineLimit = 2_000

    /// MtpMount's processes. The unit tests log under the same subsystem.
    static let predicate = "subsystem == \"\(MtpAgentConfig.logSubsystem)\" AND process != \"xctest\""

    static func recent(minutes: Int) async -> String {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
            process.arguments = ["show", "--last", "\(minutes)m", "--style", "compact", "--info",
                                 "--predicate", predicate]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
            } catch {
                return "Couldn't read the log: \(error.localizedDescription)"
            }
            // Drain before waiting: a full pipe would block `log` forever.
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return tidy(String(decoding: data, as: UTF8.self))
        }.value
    }

    /// Drop the header and the per-connection noise, and keep the newest lines.
    static func tidy(_ output: String) -> String {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: true)
            .filter { !$0.hasPrefix("Timestamp") && !$0.contains("accepted XPC connection") }
        return lines.suffix(lineLimit).joined(separator: "\n")
    }
}
