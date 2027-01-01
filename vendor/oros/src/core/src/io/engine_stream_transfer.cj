package oros.io

import oros.bytes.ByteView
import oros.time.Clock
import std.sync.Monitor

// Only Admission.deliver signals this single observer, never the earlier seal.
class DirectStreamResult {
    private let gate = Monitor()
    private var result: ?Completion = None

    func finish(completion: Completion): Unit {
        synchronized(gate) {
            result = Some(completion)
            gate.notifyAll()
        }
    }

    func await(key: Admission): Int64 {
        if (synchronized(gate) { result.isNone() }) {
            // Callback dependency checks may take the engine lock.
            rejectCallbackWait(key)
            requireIOScope()
        }
        let completion = synchronized(gate) {
            while (result.isNone()) { gate.wait() }
            result.getOrThrow()
        }
        completion.get()
    }
}

private func readRequest(state: FileState, destination: Array<Byte>): OperationRequest {
    let capacity = state.capabilities.maxPayloadBytes
    let bounded = if (destination.size <= capacity) { destination.size } else { capacity }
    OperationRequest.ReadSeq(destination, bounded)
}

private func writeRequest(state: FileState, source: ByteView): OperationRequest {
    let capacity = state.capabilities.maxPayloadBytes
    let bounded = if (source.size <= capacity) { source.size } else { capacity }
    OperationRequest.WriteSeq(source.slice(0, bounded))
}

class AsyncStreamReader <: AsyncReader {
    private let state: FileState

    public prop clock: Clock { get() { state.engine.clockSource() } }

    init(state: FileState) { this.state = state }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        state.engine.start(state, readRequest(state, destination), options, destination.size == 0, { n => n })
    }
}

class AsyncStreamWriterImpl <: AsyncStreamWriter {
    private let state: FileState

    public prop clock: Clock { get() { state.engine.clockSource() } }

    init(state: FileState) { this.state = state }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Operation<Int64> {
        state.engine.start(state, writeRequest(state, source), options, source.size == 0, { n => n })
    }

    public func shutdownWrite(options!: IOOptions = IOOptions()): Operation<Unit> {
        state.engine.start(state, OperationRequest.ShutdownWrite, options, false, { _ => () })
    }
}

class DirectStreamReader <: DirectReader {
    private let state: FileState

    public prop clock: Clock { get() { state.engine.clockSource() } }

    init(state: FileState) { this.state = state }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        state.engine.transferDirect(state, readRequest(state, destination), options, destination.size == 0)
    }
}

class DirectStreamWriterImpl <: DirectStreamWriter {
    private let state: FileState

    public prop clock: Clock { get() { state.engine.clockSource() } }

    init(state: FileState) { this.state = state }

    public func write(source: ByteView, options!: IOOptions = IOOptions()): Int64 {
        state.engine.transferDirect(state, writeRequest(state, source), options, source.size == 0)
    }

    public func shutdownWrite(options!: IOOptions = IOOptions()): Unit {
        state.engine.start(state, OperationRequest.ShutdownWrite, options, false, { _ => () }).await()
    }
}
