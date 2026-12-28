// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Passes on the first value it gets and drops the rest.
final class Once<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let handler: (Value) -> Void

    init(_ handler: @escaping (Value) -> Void) {
        self.handler = handler
    }

    func finish(_ value: Value) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { handler(value) }
    }
}
