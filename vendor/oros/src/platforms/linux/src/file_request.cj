package oros_linux

import oros.bytes.ByteView
import oros.io.{Admission, Completion, IOErrorKind, OperationRequest, ProviderHost, RegistrationToken,
    RequestAuthority, SeekFrom, StopContext}

class NativeAuthority <: RequestAuthority {
    private let request: CPointer<Unit>

    init(request: CPointer<Unit>, probe: Option<Instrumentation>) {
        this.request = request
        if (let Some(p) <- probe) {
            if (let Some(failure) <- p.takeAuthorityFailure()) { throw failure }
        }
    }

    public func install(initialStop: Option<IOErrorKind>): Unit { unsafe { ol_request_install(request, if (let Some(kind) <- initialStop) { kind.statusCode } else { 0 }); () } }

    public func offerStop(kind: IOErrorKind): Bool { unsafe { ol_request_stop(request, kind.statusCode) != 0 } }
}

struct Submission {
    let opcode: Int32
    let argument: Int64
    let size: Int64
    let destination: Option<Array<Byte>>
    let source: Option<ByteView>

    init(opcode: Int32, argument!: Int64 = 0, size!: Int64 = 0, destination!: Option<Array<Byte>> = None,
        source!: Option<ByteView> = None) {
        this.opcode = opcode
        this.argument = argument
        this.size = size
        this.destination = destination
        this.source = source
    }

    static func from(request: OperationRequest): Submission {
        match (request) {
            case ReadSeq(dst, capacity) => Submission(1, size: capacity, destination: Some(dst))
            case ReadAt(offset, dst, capacity) => Submission(2, argument: offset, size: capacity, destination: Some(dst))
            case WriteSeq(src) => Submission(3, size: src.size, source: Some(src))
            case WriteAt(offset, src) => Submission(4, argument: offset, size: src.size, source: Some(src))
            case Seek(SeekFrom.Begin(offset)) => Submission(5, argument: offset)
            case Seek(SeekFrom.Current(offset)) => Submission(6, argument: offset)
            case Seek(SeekFrom.End(offset)) => Submission(7, argument: offset)
            case Position => Submission(8)
            case Length => Submission(9)
            case Flush => Submission(10)
            /*
             * The file adapter must never receive a half-close: streams are a
             * different resource kind. Treating it as a file write would
             * release the descriptor; mapping it to any opcode would be a
             * silent contract change. Refuse it as a protocol violation.
             */
            case ShutdownWrite => throw IllegalStateException("A file resource has no write direction to shut down")
            case Close => Submission(11)
        }
    }
}

class Pending {
    private let engine: LinuxEngine
    let host: ProviderHost
    private var admitted: ?Admission
    prop admission: Admission { get() { admitted.getOrThrow() } }
    let handle: CPointer<Unit>
    let file: CPointer<Unit>
    let submission: Submission
    /* Stop subscription and the context that must receive its retraction. */
    var stopContext: Option<StopContext> = None
    var stopToken: Option<RegistrationToken> = None

    init(engine: LinuxEngine, host: ProviderHost, admission: ?Admission, handle: CPointer<Unit>, file: CPointer<Unit>,
        submission: Submission) {
        this.engine = engine
        this.host = host
        this.admitted = admission
        this.handle = handle
        this.file = file
        this.submission = submission
    }

    func assignClose(admission: Admission): Unit { admitted = Some(admission) }

    func publish(completion: Completion, probe: Option<Instrumentation>): Unit {
        if (submission.opcode == 11) {
            engine.freeRequest(handle)
            engine.disposeFile(file)
            host.publish(admission, completion, true)
        } else {
            if (let Some(context) <- stopContext) {
                if (let Some(token) <- stopToken) {
                    stopToken = None
                    context.unregister(token)
                }
                if (probe.isSome()) { println("[adapter] stop-quiet key=${admission.sequence}") }
            }
            if (let Some(p) <- probe) {
                let damage = p.takeCorruption()
                if (damage != 0) {
                    let malformed = if (damage == 1) {
                        completion
                    } else { Completion(0, transferred: completion.transferred, value: completion.value + 1) }
                    var rejected = false
                    try { host.publish(admission, malformed, damage != 1) }
                    catch (_: IllegalStateException) { rejected = true }
                    if (!rejected) { throw IllegalStateException("Malformed completion accepted") }
                    println("[host] rejected-completion key=${admission.sequence} mode=${damage}")
                }
            }
            host.publish(admission, completion, true)
            if (let Some(p) <- probe) {
                p.recordFileTrace("[host] publish key=${admission.sequence}")
                p.pause(ProbePoint.AfterPublish)
            }
            engine.freeRequest(handle)
            if (let Some(p) <- probe) { p.recordFileTrace("[adapter] authority-returned key=${admission.sequence}") }
            host.authorityRetired(admission)
            if (probe.isSome()) { println("[host] authority-retired key=${admission.sequence}") }
        }
    }
}

