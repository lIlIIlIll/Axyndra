package oros_linux

import oros.io.*

foreign {
    func ol_stream_request_read_shutdown_result(request: CPointer<Unit>): Int32
}

func rejectTcpRequest(host: ProviderHost, admission: Admission, opcode: Int32, failure: Completion): Unit {
    let result = host.decideBeforeDelegation(admission, failure)
    if (opcode == StreamOp.ShutdownRead) {
        (host as ProviderTcpReadShutdown).getOrThrow().publishReadShutdown(admission, result,
            TcpReadShutdownOutcome.NotExecuted)
    } else {
        host.publish(admission, result, true)
    }
}

/* The native accessor also checks the opcode and that the record is sealed.
 * A winning stop can mask either syscall outcome, but cannot erase errno. */
func captureReadShutdown(job: StreamJob, result: Completion): Bool {
    let record = job.request
    let raw = unsafe { ol_stream_request_read_shutdown_result(record) }
    let status = result.status
    let stopped = status == IOErrorKind.Cancelled.statusCode || status == IOErrorKind.TimedOut.statusCode ||
        status == IOErrorKind.Closed.statusCode
    let first = if (status > 0) { status } else { 0i32 }
    if (raw < -1 || (status < 0 && !stopped) || unsafe {
        ol_stream_request_value(record) != 0 || ol_stream_request_first_native(record) != first ||
        ol_stream_request_failure_reason(record) != StreamFailureReason.Unclassified
    }) { return false }
    if (raw == -1 && status == 0) { return false }
    if (raw >= 0 && !stopped && status != raw) { return false }
    // At most one wake failure can precede a stopped syscall's actual errno.
    let maskedFailure = stopped && raw > 0
    if (result.laterCauseCount > (if (maskedFailure) { 2 } else { 1 })) { return false }
    if (maskedFailure && result.laterCauseCount == 0) { return false }
    for (index in 0..result.laterCauseCount) {
        let (kind, code, _) = result.laterCause(index)
        if (kind != IOErrorKind.Other.statusCode || code <= 0) { return false }
        if (maskedFailure && index == result.laterCauseCount - 1 && code != raw) { return false }
    }
    job.readOutcome = Some(match (raw) {
        case -1 => TcpReadShutdownOutcome.NotExecuted
        case 0 => TcpReadShutdownOutcome.Succeeded
        case _ => TcpReadShutdownOutcome.Failed(raw)
    })
    true
}

class LinuxTcpStreamAdapter <: LinuxStreamAdapter & AttachedTcpStreamOptions & AttachedTcpReadShutdown {
    private let tcpStream: CPointer<Unit>
    private let tcpHost: ProviderHost

    init(engine: LinuxStreamEngine, stream: CPointer<Unit>, host: ProviderHost, release: Option<StreamRelease>) {
        super(engine, stream, host, release)
        this.tcpStream = stream
        this.tcpHost = host
        if ((host as ProviderTcpReadShutdown).isNone()) {
            throw IllegalArgumentException("Missing TCP read shutdown completion port")
        }
    }

    public func invokeShutdownRead(admission: Admission, context: CallContext, nativeBytes: Int64): Unit {
        enter()
        try {
            let request = unsafe { ol_stream_request_new(tcpStream, StreamOp.ShutdownRead, 0, admission.sequence) }
            engine.submitTcpRequest(tcpHost, admission, request, StreamOp.ShutdownRead)
        } finally { leave() }
    }

    public func invokeTcpOptionQuery(admitted: AdmittedRequest, option: ProviderTcpOption): Unit {
        enter()
        try {
            let tag = match (option) {
                case NoDelay => StreamTcpTag.NoDelay
                case KeepAlive => StreamTcpTag.KeepAlive
                case ReceiveBuffer => StreamTcpTag.ReceiveBuffer
                case SendBuffer => StreamTcpTag.SendBuffer
            }
            engine.submitTcpOptions(tcpHost, admitted, tcpStream, [tag], [], true)
        } finally { leave() }
    }

    public func invokeTcpOptionBatch(admitted: AdmittedRequest, settings: Array<ProviderTcpSetting>): Unit {
        enter()
        try {
            /* Encode before returning: the host owns the array only for this call. */
            let tags = Array<Int32>(settings.size, repeat: 0)
            let values = Array<Int64>(settings.size, repeat: 0)
            var index: Int64 = 0
            for (setting in settings) {
                let (tag, value) = match (setting) {
                    case NoDelay(on) => (StreamTcpTag.NoDelay, if (on) { 1 } else { 0 })
                    case KeepAlive(on) => (StreamTcpTag.KeepAlive, if (on) { 1 } else { 0 })
                    case ReceiveBuffer(bytes) => (StreamTcpTag.ReceiveBuffer, Int64(bytes))
                    case SendBuffer(bytes) => (StreamTcpTag.SendBuffer, Int64(bytes))
                }
                tags[index] = tag
                values[index] = value
                index++
            }
            engine.submitTcpOptions(tcpHost, admitted, tcpStream, tags, values, false)
        } finally { leave() }
    }
}
