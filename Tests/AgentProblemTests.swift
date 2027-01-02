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
        XCTAssertTrue(AgentProblem(overview(.failed, "x")).keepsLocations, "so is one that can't be opened")
        XCTAssertFalse(AgentProblem.agentUnavailable.keepsLocations)
    }

    func testLockedDeviceIsNotInUseByAnotherApp() {
        var locked = overview(.deviceBusy, "no storage")
        locked.needsUnlock = true
        XCTAssertEqual(AgentProblem(locked), .needsUnlock)
        XCTAssertTrue(AgentProblem(locked).keepsLocations)
    }
}

final class AppLogTests: XCTestCase {
    func testTidyDropsHeaderAndNoiseAndKeepsTheNewest() {
        let output = """
            Timestamp               Ty Process[PID:TID]
            2026-12-28 10:48:19.240 I  MtpMount[1:2] [no.synth.mtpmount:app] agent bootstrap exit=0
            2026-12-28 10:48:19.300 I  mtpmount-agent[3:4] [no.synth.mtpmount:agent] accepted XPC connection from pid 1

            2026-12-28 10:48:25.975 I  mtpmount-agent[3:4] [no.synth.mtpmount:agent] opened Phone
            """
        let lines = AppLog.tidy(output).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].hasSuffix("agent bootstrap exit=0"))
        XCTAssertTrue(lines[1].hasSuffix("opened Phone"))
        let many = (1...(AppLog.lineLimit + 5)).map { "line \($0)" }.joined(separator: "\n")
        let kept = AppLog.tidy(many).split(separator: "\n")
        XCTAssertEqual(kept.count, AppLog.lineLimit)
        XCTAssertEqual(kept.last, "line \(AppLog.lineLimit + 5)")
    }
}

final class OnceTests: XCTestCase {
    func testOnlyTheFirstValueIsPassedOn() {
        var got: [Int] = []
        let once = Once<Int> { got.append($0) }
        DispatchQueue.concurrentPerform(iterations: 50) { once.finish($0 + 1) }
        once.finish(0)
        XCTAssertEqual(got.count, 1)
    }
}
