package oros.io

import oros.concurrent.TaskScope
import oros.time.{Clock, SystemClock}
import std.sync.AtomicBool

let memoryIOClock: Clock = SystemClock()

/* The winner commits inline; no waiter, callback or task survives the call. */
class ImmediateSlot {
    private let busy = AtomicBool(false)

    func exclusive<T>(action: () -> T): T {
        if (!busy.compareAndSwap(false, true)) { throw IOException(IOErrorKind.Busy, 0) }
        try { action() } finally { busy.store(false) }
    }

    func run<T>(options: IOOptions, action: () -> T): T {
        options.checkClock(memoryIOClock)
        exclusive({ => admitAndRun(options, action) })
    }

    func start<T>(options: IOOptions, action: () -> T): Operation<T> {
        options.checkClock(memoryIOClock)
        let op = Operation<T>.reserveCarried(None, None, None, None)
        try {
            exclusive({ => op.finishValue(admitAndRun(options, action)) })
        } catch (e: Exception) {
            op.finishFailure(e)
        }
        op
    }

    private func admitAndRun<T>(options: IOOptions, action: () -> T): T {
        let inherited = options.inheritedKind()
        if (inherited != 0) { throw IOException(IOErrorKind.fromStatusCode(inherited), 0) }
        if (options.token.isCancellationRequested) { throw IOException(IOErrorKind.Cancelled, 0) }
        if (let Some(scope) <- TaskScope.current()) {
            if (scope.isCancellationRequested) { throw IOException(IOErrorKind.Cancelled, 0) }
        }
        if (let Some(due) <- options.deadline) {
            if (due - memoryIOClock.now() <= Duration.Zero) { throw IOException(IOErrorKind.TimedOut, 0) }
        }
        action()
    }
}

func validateAbsoluteSeek(from: SeekFrom): Unit {
    if (let SeekFrom.Begin(offset) <- from) {
        if (offset < 0) { throw IllegalArgumentException("Negative absolute position") }
    }
}

func validatePositionedRange(offset: Int64, size: Int64): Unit {
    if (offset < 0 || size > Int64.Max - offset) {
        throw IllegalArgumentException("Invalid positioned range")
    }
}

func requireNonnegative(amount: Int64, name: String): Unit {
    if (amount < 0) { throw IllegalArgumentException("Negative ${name}") }
}

func emptyMemoryOperation(options: IOOptions): Operation<Int64> {
    options.checkClock(memoryIOClock)
    Operation<Int64>.completed(0)
}
