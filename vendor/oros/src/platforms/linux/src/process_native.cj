package oros_linux

import oros.io.{IOException, IOErrorKind}
@When[orosProcess == "enabled"]
import oros.process.ProcessCommand

@When[orosProcess == "enabled"]
foreign {
    func ol_proc_new(maxChildren: Int32, maxLaunchBytes: Int64, error: CPointer<Int32>): CPointer<Unit>
    func ol_proc_port(engine: CPointer<Unit>): Int32
    func ol_proc_token(engine: CPointer<Unit>, index: Int32): Int32
    func ol_proc_launch_bytes(stages: Int32, vectorBytes: Int64, vectorEntries: Int64): Int64
    func ol_proc_plan_new(engine: CPointer<Unit>, key: Int64, stages: Int32, vectorBytes: Int64,
        vectorEntries: Int64, error: CPointer<Int32>): CPointer<Unit>
    func ol_proc_stage_prepare(plan: CPointer<Unit>, stage: Int32, argc: Int32, envc: Int32): Int32
    func ol_proc_stage_set(plan: CPointer<Unit>, stage: Int32, field: Int32, index: Int32,
        data: CPointer<Byte>, size: Int64): Int32
    func ol_proc_submit(plan: CPointer<Unit>): Int32
    func ol_proc_tool_enable(plan: CPointer<Unit>): Int32
    func ol_proc_tool_signal(plan: CPointer<Unit>, force: Int32): Int32
    func ol_proc_tool_release(plan: CPointer<Unit>): Int32
    func ol_proc_tool_cancel_launch(plan: CPointer<Unit>): Int32
    func ol_proc_take(engine: CPointer<Unit>, record: CPointer<Int64>): Int32
    func ol_proc_take_fault(engine: CPointer<Unit>): Int32
    func ol_proc_take_fd(plan: CPointer<Unit>, channel: Int32): Int32
    func ol_proc_plan_free(plan: CPointer<Unit>): Int32
    func ol_proc_stop_admission(engine: CPointer<Unit>): Unit
    func ol_proc_end_dispatch(engine: CPointer<Unit>): Unit
    func ol_proc_request_shutdown(engine: CPointer<Unit>): CPointer<Unit>
    func ol_proc_exit_outcome(confirmation: CPointer<Unit>): Int32
    func ol_proc_ack_exit(engine: CPointer<Unit>): Int32
    func ol_proc_destroyable(engine: CPointer<Unit>): Int32
    func ol_proc_destroy(engine: CPointer<Unit>): Int32
    func close(fd: Int32): Int32
}

// These are protocol constants, not mutable package state to initialize.
const ProcLaunch: Int64 = 1
const ProcExited: Int64 = 2
const ProcSignalled: Int64 = 3
const ProcReaped: Int64 = 4
const ProcWaitFailure: Int64 = 5

@When[orosProcess == "enabled"]
func checkProcessStatus(status: Int32): Unit {
    if (status >= 0) { return }
    let kind = match (status) {
        case -11 => IOErrorKind.Busy
        case -7 => IOErrorKind.LimitExceeded
        case -108 => IOErrorKind.Closed
        case _ => IOErrorKind.Other
    }
    throw IOException(kind, 0, nativeStatus: -status)
}

@When[orosProcess == "enabled"]
func newProcessDriver(children: Int32, launchBytes: Int64): CPointer<Unit> {
    let error = Array<Int32>(1, repeat: 0)
    let engine = unsafe {
        let pin = acquireArrayRawData(error)
        try { ol_proc_new(children, launchBytes, pin.pointer) }
        finally { releaseArrayRawData(pin) }
    }
    if (unsafe { engine.isNull() }) {
        checkProcessStatus(error[0])
        throw IllegalStateException("Native process engine did not initialize")
    }
    engine
}

@When[orosProcess == "enabled"]
func joinProcessDriver(engine: CPointer<Unit>): Unit {
    let confirmation = unsafe { ol_proc_request_shutdown(engine) }
    if (unsafe { confirmation.isNull() }) { throw IllegalStateException("Missing process exit confirmation") }
    var state = unsafe { ol_proc_exit_outcome(confirmation) }
    while (state == 0) {
        sleep(Duration.millisecond)
        state = unsafe { ol_proc_exit_outcome(confirmation) }
    }
    checkProcessStatus(state)
    checkProcessStatus(unsafe { ol_proc_ack_exit(engine) })
    while (unsafe { ol_proc_destroyable(engine) } == 0) { sleep(Duration.millisecond) }
    checkProcessStatus(unsafe { ol_proc_destroy(engine) })
}

@When[orosProcess == "enabled"]
class ProcessLaunchVectors {
    private let commands: Array<ProcessCommand>
    private let paths: Array<String>
    private let environmentNames: Array<Array<String>>
    private let bytes: Int64
    private let entries: Int64

    init(commands: Array<ProcessCommand>, capacity: Int64) {
        let snapshot = commands.clone()
        this.commands = snapshot
        this.paths = Array<String>(snapshot.size, { i => snapshot[i].executable.toString() })
        this.environmentNames = Array<Array<String>>(snapshot.size, { i => snapshot[i].environment.names() })
        var bytes: Int64 = 0
        var entries: Int64 = 0
        for (i in 0..this.commands.size) {
            let command = this.commands[i]
            if (command.argumentCount >= Int64(Int32.Max) || environmentNames[i].size > Int64(Int32.Max)) {
                throw IOException(IOErrorKind.LimitExceeded, 0)
            }
            /* At most MaxChildren stages with two Int32-sized vectors each. */
            entries += 1 + command.argumentCount + environmentNames[i].size
            bytes = addString(bytes, paths[i].size, capacity)
            bytes = addString(bytes, command.argumentZero.size, capacity)
            for (j in 0..command.argumentCount) { bytes = addString(bytes, command.argument(j).size, capacity) }
            for (name in environmentNames[i]) {
                bytes = addString(bytes, name.size, capacity) // '='
                bytes = addString(bytes, command.environment.get(name).getOrThrow().size, capacity) // NUL
            }
        }
        let required = unsafe { ol_proc_launch_bytes(Int32(snapshot.size), bytes, entries) }
        if (required < 0 || required > capacity) { throw IOException(IOErrorKind.LimitExceeded, 0) }
        this.bytes = bytes
        this.entries = entries
    }

    private static func addString(total: Int64, size: Int64, capacity: Int64): Int64 {
        if (size >= capacity - total) { throw IOException(IOErrorKind.LimitExceeded, 0) }
        total + size + 1
    }

    func prepare(engine: CPointer<Unit>, key: Int64): CPointer<Unit> {
        let error = Array<Int32>(1, repeat: 0)
        let plan = unsafe {
            let pin = acquireArrayRawData(error)
            try { ol_proc_plan_new(engine, key, Int32(commands.size), bytes, entries, pin.pointer) }
            finally { releaseArrayRawData(pin) }
        }
        if (unsafe { plan.isNull() }) {
            checkProcessStatus(error[0])
            throw IllegalStateException("Native process plan did not initialize")
        }
        var prepared = false
        try {
            for (i in 0..commands.size) {
                let command = commands[i]
                let stage = Int32(i)
                let names = environmentNames[i]
                checkProcessStatus(unsafe {
                    ol_proc_stage_prepare(plan, stage, Int32(command.argumentCount) + 1, Int32(names.size))
                })
                set(plan, stage, 1, 0, paths[i])
                set(plan, stage, 2, 0, command.argumentZero)
                for (j in 0..command.argumentCount) { set(plan, stage, 2, Int32(j) + 1, command.argument(j)) }
                for (j in 0..names.size) {
                    let name = names[j]
                    set(plan, stage, 3, Int32(j), "${name}=${command.environment.get(name).getOrThrow()}")
                }
            }
            prepared = true
            plan
        } finally {
            if (!prepared) { unsafe { ol_proc_plan_free(plan) } }
        }
    }

    private static func set(plan: CPointer<Unit>, stage: Int32, field: Int32, index: Int32, text: String): Unit {
        let status = unsafe {
            let pin = acquireArrayRawData(text.rawData())
            try { ol_proc_stage_set(plan, stage, field, index, pin.pointer, text.size) }
            finally { releaseArrayRawData(pin) }
        }
        checkProcessStatus(status)
    }
}
