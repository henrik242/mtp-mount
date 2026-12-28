// SPDX-License-Identifier: GPL-2.0-or-later
import XCTest

final class SiblingCacheTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_000)
    private var fetches: [UInt32] = []
    private var pending: [(Result<[MtpEntry], Error>) -> Void] = []

    private func cache() -> SiblingCache {
        SiblingCache(now: { [unowned self] in self.clock }) { [unowned self] parent, completion in
            self.fetches.append(parent)
            self.pending.append(completion)
        }
    }

    private func entry(_ name: String) -> MtpEntry {
        MtpEntry(id: 1, parentID: 0, storageID: 1, name: name, size: 0, isFolder: true, modified: 0)
    }

    func testRequestsTogetherShareOneListing() {
        let c = cache()
        var names: [[String]] = []
        for _ in 1...3 {
            c.list(parent: 21) { if case .success(let e) = $0 { names.append(e.map(\.name)) } }
        }
        XCTAssertEqual(fetches, [21])
        pending.removeFirst()(.success([entry("app.homey")]))
        XCTAssertEqual(names, Array(repeating: ["app.homey"], count: 3))

        c.list(parent: 21) { _ in }
        XCTAssertEqual(fetches, [21], "reused while fresh")
    }

    func testListsAgainWhenOldInvalidatedOrFailed() {
        let c = cache()
        c.list(parent: 21) { _ in }
        pending.removeFirst()(.success([]))
        clock += SiblingCache.maxAge
        c.list(parent: 21) { _ in }
        XCTAssertEqual(fetches, [21, 21])
        pending.removeFirst()(.failure(NSError(domain: "x", code: 1)))
        c.list(parent: 21) { _ in }
        XCTAssertEqual(fetches, [21, 21, 21], "a failure isn't kept")
        pending.removeFirst()(.success([]))
        c.invalidate(21)
        c.list(parent: 21) { _ in }
        XCTAssertEqual(fetches.count, 4)
    }
}
