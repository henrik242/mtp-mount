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

    private func entry(_ name: String, id: UInt32 = 1, isFolder: Bool = true) -> MtpEntry {
        MtpEntry(id: id, parentID: 0, storageID: 1, name: name, size: 0, isFolder: isFolder, modified: 0)
    }

    /// The id found, or nil if nothing is found or the listing isn't there yet.
    private func find(_ name: String, isFolder: Bool = true, in cache: SiblingCache) -> UInt32? {
        var id: UInt32?
        cache.find(name, isFolder: isFolder, in: 21) { if case .success(let e) = $0 { id = e?.id } }
        return id
    }

    func testRequestsTogetherShareOneListing() {
        let c = cache()
        var found: [UInt32?] = []
        for name in ["App.Homey", "other", "app.homey"] {
            c.find(name, isFolder: true, in: 21) { if case .success(let e) = $0 { found.append(e?.id) } }
        }
        XCTAssertEqual(fetches, [21])
        pending.removeFirst()(.success([entry("app.homey")]))
        XCTAssertEqual(found, [1, nil, 1])

        XCTAssertEqual(find("app.homey", in: c), 1)
        XCTAssertNil(find("app.homey", isFolder: false, in: c))
        XCTAssertEqual(fetches, [21], "reused while fresh")
    }

    func testListsAgainWhenOldInvalidatedOrFailed() {
        let c = cache()
        _ = find("a", in: c)
        pending.removeFirst()(.success([]))
        clock += SiblingCache.minAge
        _ = find("a", in: c)
        XCTAssertEqual(fetches, [21, 21])
        pending.removeFirst()(.failure(NSError(domain: "x", code: 1)))
        _ = find("a", in: c)
        XCTAssertEqual(fetches, [21, 21, 21], "a failure isn't kept")
        c.invalidate(21)
        pending.removeFirst()(.success([]))
        _ = find("a", in: c)
        XCTAssertEqual(fetches.count, 4, "invalidated while it was read")
        pending.removeFirst()(.success([]))
        c.invalidate(21)
        _ = find("a", in: c)
        XCTAssertEqual(fetches.count, 5)
    }

    func testCreatedItemsAreAddedWithoutListingAgain() {
        let c = cache()
        _ = find("a", in: c)
        c.add(entry("early", id: 2), to: 21)
        pending.removeFirst()(.success([]))
        XCTAssertEqual(find("early", in: c), 2, "created while the folder was read")
        for id in 3...100 as ClosedRange<UInt32> {
            XCTAssertNil(find("\(id)", in: c))
            c.add(entry("\(id)", id: id), to: 21)
        }
        XCTAssertEqual(find("50", in: c), 50)
        XCTAssertEqual(fetches, [21])
    }

    func testASlowListingIsKeptLonger() {
        let c = cache()
        _ = find("a", in: c)
        clock += 20
        pending.removeFirst()(.success([]))
        clock += 20 * SiblingCache.ageFactor - 1
        _ = find("a", in: c)
        XCTAssertEqual(fetches, [21])
        clock += 1
        _ = find("a", in: c)
        XCTAssertEqual(fetches, [21, 21])
    }
}
