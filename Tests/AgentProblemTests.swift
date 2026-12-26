// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest

final class AgentProblemTests: XCTestCase {
    private func overview(_ problem: MtpFailure?, _ message: String? = nil, owner: UsbOwner? = nil) -> AgentOverview {
        AgentOverview(devices: [], problem: problem, message: message, owner: owner)
    }

    func testNoProblem() {
        XCTAssertEqual(AgentProblem(overview(nil)), .none)
    }

    func testAttachedButUnopenableDeviceIsShown() {
        XCTAssertEqual(AgentProblem(overview(.noDevice, "Found a device but couldn't open it.")),
                       .error(message: "Found a device but couldn't open it."))
    }

    func testBusyDeviceKeepsItsOwnerAndLocations() {
        let camerad = UsbOwner(pid: 934, name: "ptpcamerad")
        let problem = AgentProblem(overview(.deviceBusy, "held", owner: camerad))
        XCTAssertEqual(problem, .busy(message: "held", owner: camerad))
        XCTAssertTrue(problem.keepsLocations, "a busy device is plugged in: its location stays")
        XCTAssertFalse(AgentProblem(overview(.failed, "x")).keepsLocations)
        XCTAssertFalse(AgentProblem.agentUnavailable.keepsLocations)
    }
}
