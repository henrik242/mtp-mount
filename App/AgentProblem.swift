// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// What's wrong when a device can't be shown, if anything.
enum AgentProblem: Equatable {
    case none
    case agentUnavailable
    /// `owner` is the process that holds the device, when known.
    case busy(message: String, owner: UsbOwner?)
    case error(message: String)

    init(_ overview: AgentOverview) {
        switch overview.problem {
        case nil: self = .none
        case .deviceBusy?: self = .busy(message: overview.message ?? "", owner: overview.owner)
        default: self = .error(message: overview.message ?? "Unknown error")
        }
    }

    /// A busy device is still plugged in, so its Finder location (with its
    /// downloaded copies and pending uploads) must stay.
    var keepsLocations: Bool {
        if case .busy = self { return true } else { return false }
    }
}
