package oros_linux

/*
 * Package-private instrumentation seam for the Linux providers.
 *
 * The shipping package defines no probe type and no fault/window entry point:
 * `LinuxEngine`, `LinuxStreamEngine`, `LinuxCombined` and the wake bridge only
 * ever see this interface. It is populated by the qualification source overlay
 * (`consumer/qualification/probe_qualification.cj`), so an artifact built from
 * this source has no way to attach an instrument, and none of its code names
 * the native fault controls.
 */
interface Instrumentation {
    prop workers: Int32
    prop initialPosition: Int64
    prop invalidAuthentication: Bool
    prop escapeInvoke: Bool

    func pause(point: Int32): Unit
    func stage(request: CPointer<Unit>): Unit
    func retire(request: CPointer<Unit>): Unit
    func markFileShutdownFollower(): Unit
    func markFileNativeStopRequested(): Unit
    func markFileNativeFreed(): Unit
    func takeFileShutdownFailure(point: Int32): Option<Exception>
    func recordFileTrace(message: String): Unit
    func recordStreamEvent(key: Int64, stage: String, bytes: Int64, iterations: Int64): Unit
    func submitStream(key: Int64, size: Int64, native: CPointer<Unit>, request: CPointer<Unit>): Int32
    func markAdmissionStopped(): Unit
    func waitAdmissionStopped(): Unit
    func takeCorruption(): Int32
    func takeAuthorityFailure(): Option<Error>
}

/* Fixed interleaving points shared with the qualification probe. */
class ProbePoint {
    static let BeforeClaim: Int32 = 1
    static let AfterClaim: Int32 = 2
    static let AfterIO: Int32 = 4
    static let BeforeDrain: Int32 = 8
    static let AfterAck: Int32 = 16
    static let AfterPublish: Int32 = 32
    static let BeforeTake: Int32 = 64
    static let BeforeNativeStop: Int32 = 128
    static let BeforeBindCommit: Int32 = 256
    static let BeforeStopNotification: Int32 = 512
    static let BeforeNativeFree: Int32 = 1024
    static let AfterEmptyDrain: Int32 = 2048
}
