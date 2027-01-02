// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// What's wrong when a device can't be shown, if anything.
enum AgentProblem: Equatable {
    case none
    case agentUnavailable
    /// Locked, or a phone that isn't in file transfer mode.
    case needsUnlock
    /// `owner` is the process that holds the device, when known.
    case busy(message: String, owner: UsbOwner?)
    case error(message: String)

    init(_ overview: AgentOverview) {
        switch overview.problem {
        case nil: self = .none
        case .deviceBusy? where overview.needsUnlock == true: self = .needsUnlock
        case .deviceBusy?: self = .busy(message: overview.message ?? "", owner: overview.owner)
        default: self = .error(message: overview.message ?? "Unknown error")
        }
    }

    /// One line for the log.
    var logDescription: String {
        switch self {
        case .none: "ok"
        case .agentUnavailable: "helper unavailable"
        case .needsUnlock: "device locked or not in file transfer mode"
        case .busy(let message, let owner):
            "device busy" + (owner.map { " (held by \($0.name) pid \($0.pid))" } ?? "") + ": \(message)"
        case .error(let message): "device error: \(message)"
        }
    }

    /// A device that is busy or can't be opened is still plugged in, so its
    /// Finder location (with its downloaded copies and pending uploads) must
    /// stay.
    var keepsLocations: Bool {
        switch self {
        case .needsUnlock, .busy, .error: true
        case .none, .agentUnavailable: false
        }
    }
}
