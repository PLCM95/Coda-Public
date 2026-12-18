//
//  Created by Dimitrios Chatzieleftheriou on 27/10/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation
import os

protocol Lock {
    func lock()
    func unlock()

    // Execute a closure while acquiring a lock and returns the closure value
    func withLock<Result>(body: () throws -> Result) rethrows -> Result

    // Execute a closure while acquiring a lock
    func withLock(body: () -> Void)

    func deallocate()
}

/// A wrapper for `os_unfair_lock`
/// - Tag: UnfairLock
final class UnfairLock: Lock {

    var unfairLock: Lock

    init() {
        unfairLock = OSStorageLock()
    }

    deinit {
        deallocate()
    }

    func deallocate() {
        unfairLock.deallocate()
    }

    @inlinable
    func withLock<Result>(body: () throws -> Result) rethrows -> Result {
        try unfairLock.withLock(body: body)
    }

    @inlinable
    func withLock(body: () -> Void) {
        unfairLock.withLock(body: body)
    }

    @inlinable
    func lock() {
        unfairLock.lock()
    }

    @inlinable
    func unlock() {
        unfairLock.unlock()
    }
}

private class OSStorageLock: Lock {
    @usableFromInline
    let osLock = OSAllocatedUnfairLock()

    @inlinable
    func lock() {
        osLock.lock()
    }

    @inlinable
    func unlock() {
        osLock.unlock()
    }

    func withLock<Result>(body: () throws -> Result) rethrows -> Result {
        try osLock.withLockUnchecked(body)
    }

    func withLock(body: () -> Void) {
        osLock.withLockUnchecked(body)
    }

    func deallocate() {} // no-op
}
