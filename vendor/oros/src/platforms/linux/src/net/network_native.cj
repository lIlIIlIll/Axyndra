/*
 * Native declarations and byte-level helpers for the Linux network provider.
 *
 * This file is the only place the `ol_network` C ABI appears in `oros_linux.net`.
 * The managed facade in `network.cj` works in `IPSocketAddress` values and never
 * sees a descriptor, a sockaddr or a poll set.
 *
 * Contract (see `linux/native/ol_network.h` and docs/oros/wirestack-interfaces.md):
 *   - Every call is a bounded state operation: no I/O wait, no join, and no
 *     managed object crosses the ABI.
 *   - Addresses are copied in as raw IP octets (4 for IPv4, 16 for IPv6) taken
 *     from `IPAddress.writeBigEndian`, never as a sockaddr image, and copied out
 *     as octets plus `[family, port, scope]`.
 *   - A result status of 0 is success, a positive value is that operation's
 *     errno, and a negative value is the stop class the adapter latched.
 */
package oros_linux.net

import oros.bytes.ByteView
import oros.io.{IOErrorKind, IOException}
import oros.net.{NetworkErrorCode, NetworkIOException, NetworkPhase, SocketEndpoint, SocketEndpointEvidence,
    SocketFailureStage, SocketOperation, TcpListenOptions, TcpListenerOptionName, TcpSocketOptions, UdpBindOptions, UnixEndpoint,
    UnixEndpointKind}
import std.net.{IPAddress, IPSocketAddress, IPv4Address, IPv6Address}

foreign {
    func ol_stream_request_overhead(): Int64
    func ol_net_new(requestCapacity: Int64, payloadCapacity: Int64, error: CPointer<Int32>): CPointer<Unit>
    func ol_net_take_wake_fd(engine: CPointer<Unit>): Int32
    func ol_net_listener_result_v2(engine: CPointer<Unit>, octets: CPointer<UInt8>, address: CPointer<Int32>,
        configuration: CPointer<Int32>, defaultBacklog: Int32, result: CPointer<Int32>): CPointer<Unit>
    func ol_net_tcp_listener_option_v2(endpoint: CPointer<Unit>, name: Int32, value: CPointer<Int32>): Int32
    func ol_net_udp_result(engine: CPointer<Unit>, octets: CPointer<UInt8>, address: CPointer<Int32>,
        configuration: CPointer<Int32>, result: CPointer<Int32>): CPointer<Unit>
    func ol_net_udp_set_peer_v2(endpoint: CPointer<Unit>, octets: CPointer<UInt8>, address: CPointer<Int32>,
        issued: CPointer<Int32>): Int32
    func ol_net_udp_option_v2(endpoint: CPointer<Unit>, name: Int32, setting: Int32, value: CPointer<Int32>): Int32
    func ol_net_udp_membership_v2(endpoint: CPointer<Unit>, octets: CPointer<UInt8>, family: Int32,
        interfaceIndex: Int32, join: Int32): Int32
    func ol_net_endpoint_close(endpoint: CPointer<Unit>): Int32
    func ol_net_endpoint_closed(endpoint: CPointer<Unit>): Int32
    func ol_net_endpoint_close_error(endpoint: CPointer<Unit>): Int32
    func ol_net_endpoint_free(endpoint: CPointer<Unit>): Int32
    func ol_net_endpoint_offer_close(endpoint: CPointer<Unit>, stopCode: Int32): Int32
    func ol_net_unix_listener_result(engine: CPointer<Unit>, kind: Int32, name: CPointer<UInt8>, length: Int32,
        backlog: Int32, error: CPointer<Int32>, bindEntered: CPointer<Int32>): CPointer<Unit>
    func ol_net_unix_datagram_result(engine: CPointer<Unit>, kind: Int32, name: CPointer<UInt8>, length: Int32,
        error: CPointer<Int32>, bindEntered: CPointer<Int32>): CPointer<Unit>
    func ol_net_listener_state(endpoint: CPointer<Unit>, stopCode: CPointer<Int32>, nativeStatus: CPointer<Int32>): Int32
    func ol_net_address(handle: CPointer<Unit>, which: Int32, octets: CPointer<UInt8>, capacity: Int32,
        family: CPointer<Int32>, port: CPointer<Int32>, scopeId: CPointer<Int32>): Int32
    func ol_net_prepare(engine: CPointer<Unit>, op: Int32, endpoint: CPointer<Unit>, size: Int64,
        key: Int64, error: CPointer<Int32>): CPointer<Unit>
    func ol_net_request_peer(request: CPointer<Unit>, octets: CPointer<UInt8>, family: Int32,
        port: Int32, scopeId: Int32): Int32
    func ol_net_request_unix_peer(request: CPointer<Unit>, kind: Int32, bytes: CPointer<UInt8>, count: Int32): Int32
    func ol_net_unix_address(handle: CPointer<Unit>, which: Int32, kind: CPointer<Int32>,
        name: CPointer<UInt8>, capacity: Int32): Int32
    func ol_net_request_tcp_options(request: CPointer<Unit>, noDelay: Int32, keepAlive: Int32,
        receiveBytes: Int32, sendBytes: Int32): Int32
    func ol_net_request_buffer(request: CPointer<Unit>): CPointer<UInt8>
    func ol_net_submit(engine: CPointer<Unit>, request: CPointer<Unit>): Int32
    func ol_net_offer_stop(request: CPointer<Unit>, stopCode: Int32): Int32
    func ol_net_request_stop(request: CPointer<Unit>, stopCode: Int32): Int32
    func ol_net_take(engine: CPointer<Unit>): CPointer<Unit>
    func ol_net_take_fault(engine: CPointer<Unit>): Int32
    func ol_net_result_status(request: CPointer<Unit>): Int32
    func ol_net_result_count(request: CPointer<Unit>): Int64
    func ol_net_result_value(request: CPointer<Unit>): Int64
    func ol_net_result_native(request: CPointer<Unit>): Int32
    func ol_net_result_connect_error(request: CPointer<Unit>): Int32
    func ol_net_result_socket_stage(request: CPointer<Unit>): Int32
    func ol_net_take_fd(request: CPointer<Unit>): Int32
    func ol_net_ack(engine: CPointer<Unit>, request: CPointer<Unit>): Int32
    func ol_net_free(request: CPointer<Unit>): Int32
    func ol_net_stop(engine: CPointer<Unit>): Unit
    func ol_net_request_shutdown(engine: CPointer<Unit>): CPointer<Unit>
    func ol_net_exit_outcome(exitControl: CPointer<Unit>): Int32
    func ol_net_ack_exit(engine: CPointer<Unit>): Int32
    func ol_net_destroyable(engine: CPointer<Unit>): Int32
    func ol_net_destroy(engine: CPointer<Unit>): Int32
    /* POSIX close, declared per package; used only to reclaim an owned fd. */
    func close(fd: Int32): Int32
    /*
     * Qualification only. Present in the instrumented archive, absent from the
     * shipping one, so these are referenced exclusively from the replaced
     * `network_qualification.cj`.
     */
    func ol_test_net_break_next_command(): Unit
}

/* Qualification-only parks on the dispatcher and the connection caller. */
class NetHandOffStage {
    static let BeforeAdopt: Int32 = 1
    static let AdoptedBeforeCommit: Int32 = 2
    static let Committed: Int32 = 3
    static let SealedBeforeDetach: Int32 = 4
    static let DetachedBeforeDecision: Int32 = 5
}

/* Opcodes, mirroring ol_network.h. */
class NetOp {
    static let Connect: Int32 = 1
    static let Accept: Int32 = 2
    static let ReceiveFrom: Int32 = 3
    static let SendTo: Int32 = 4
    static let Send: Int32 = 5
    static let UnixConnect: Int32 = 6
    static let UnixPeer: Int32 = 7
    // Managed tags; the endpoint family determines these native operation variants.
    static let UnixAccept: Int32 = 8
    static let UnixReceiveFrom: Int32 = 9
    static let UnixSendTo: Int32 = 10
    static let UnixSend: Int32 = 11

    static func isAccept(code: Int32): Bool { code == Accept || code == UnixAccept }
    static func isUnixStream(code: Int32): Bool { code == UnixConnect || code == UnixAccept }

    static func isReceive(code: Int32): Bool { code == ReceiveFrom || code == UnixReceiveFrom }

    static func nativeOpcode(code: Int32): Int32 {
        match (code) {
            case _ where code == UnixAccept => Accept
            case _ where code == UnixReceiveFrom => ReceiveFrom
            case _ where code == UnixSendTo => SendTo
            case _ where code == UnixSend => Send
            case _ => code
        }
    }

    static func needsDescriptor(code: Int32): Bool { code == Connect || code == UnixConnect || isAccept(code) }
}

/* ol_network.h: OL_NET_CONNECT_* result tags, not errno values. */
class NetConnectError {
    static let Unclassified: Int32 = 0
    static let Refused: Int32 = 1
    static let HostUnreachable: Int32 = 2
    static let NetworkUnreachable: Int32 = 3
    static let Reset: Int32 = 4
    static let BrokenPipe: Int32 = 5
    static let TimedOut: Int32 = 6
}

class NetFamily {
    static let IPv4: Int32 = 4
    static let IPv6: Int32 = 6
}

class NetUnixKind {
    static let Pathname: Int32 = 1
    static let Abstract: Int32 = 2
    static let Unnamed: Int32 = 3
    static let MaximumNameBytes: Int32 = 107
}

/* The ABI's "not decided" status; a decided record never reports it. */
class NetResult {
    static let NotDecided: Int32 = Int32.Min
    // Result value for UnixPeer even when the final class is a stop.
    static let UnixPeerChanged: Int64 = 1
}

class NetListenerResult {
    static let Stopped: Int32 = Int32.Min
}

class NetAddressSelector {
    static let Local: Int32 = 0
    static let Peer: Int32 = 1
    static let AttemptedPeer: Int32 = 2
    // Provenance selectors: an attempt that entered the kernel, or an actual
    // kernel observation, never a staged target or the configured name.
    static let AttemptedLocal: Int32 = 3
    static let ObservedLocal: Int32 = 4
    static let ObservedPeer: Int32 = 5
}

/* One address in the ABI's own shape: raw IP octets plus family, port, scope. */
class NetAddressParts {
    let octets: Array<Byte>
    let family: Int32
    let port: Int32
    let scope: Int32

    init(octets: Array<Byte>, family: Int32, port: Int32, scope: Int32) {
        this.octets = octets
        this.family = family
        this.port = port
        this.scope = scope
    }
}

/* Splits one `std.net` address into raw IP octets for the native copy-in. */
func splitNetAddress(address: IPSocketAddress): NetAddressParts {
    let ip = address.address
    if (address.isIPv6()) {
        let ipv6 = (ip as IPv6Address).getOrThrow()
        let octets = Array<Byte>(16, repeat: 0)
        ipv6.writeBigEndian(octets)
        let scope: Int32 = match (ipv6.scopeId) {
            case Some(value) => Int32(value)
            case None => Int32(0)
        }
        return NetAddressParts(octets, NetFamily.IPv6, Int32(address.port), scope)
    }
    let ipv4 = (ip as IPv4Address).getOrThrow()
    let octets = Array<Byte>(4, repeat: 0)
    ipv4.writeBigEndian(octets)
    NetAddressParts(octets, NetFamily.IPv4, Int32(address.port), 0)
}

/* Rebuilds one `std.net` address from the ABI's octets and metadata. */
func joinNetAddress(octets: Array<Byte>, family: Int32, port: Int32, scope: Int32): IPSocketAddress {
    if (family == NetFamily.IPv6 && octets.size == 16) {
        let ipv6 = IPv6Address.readBigEndian(octets)
        let scoped = if (scope == 0) { ipv6 } else { ipv6.scope(UInt32(scope)) }
        let address: IPAddress = scoped
        return IPSocketAddress(address, UInt16(port))
    }
    if (octets.size == 4) {
        let address: IPAddress = IPv4Address.readBigEndian(octets)
        return IPSocketAddress(address, UInt16(port))
    }
    throw IllegalStateException("Native network address has an unsupported octet count")
}

/* Runs `body` with the array's octets pinned for the duration of one call. */
func withNetOctets<T>(octets: Array<Byte>, body: (CPointer<UInt8>) -> T): T {
    unsafe {
        let pin = acquireArrayRawData(octets)
        try {
            body(CPointer<UInt8>(pin.pointer))
        } finally {
            releaseArrayRawData(pin)
        }
    }
}

/* Runs `create` with a one-element Int32 out-parameter pinned. */
func withNetError(create: (CPointer<Int32>) -> CPointer<Unit>): (Option<CPointer<Unit>>, Int32) {
    let error = Array<Int32>(1, repeat: 0)
    let handle = unsafe {
        let pin = acquireArrayRawData(error)
        try {
            create(CPointer<Int32>(pin.pointer))
        } finally {
            releaseArrayRawData(pin)
        }
    }
    (if (unsafe { handle.isNull() }) { None<CPointer<Unit>> } else { Some(handle) }, error[0])
}

/*
 * Maps a refused native call's errno onto an Oros kind.
 *
 * `ECANCELED` (125) from this ABI is never a caller stop: the adapter raises it
 * only when the engine was fenced or the endpoint handle is already closing
 * (`ol_net_prepare`, `ol_net_open_endpoint`, `ol_net_submit`), which is the same
 * condition `EBADF` reports for a retired handle. A caller's own stop arrives as
 * a decided negative stop class from a submitted record, never as this errno, so
 * reporting `Cancelled` here would invent a stop the caller never requested.
 * The original errno is kept in `nativeStatus` either way.
 */
func netCallKind(errno: Int32): IOErrorKind {
    if (errno == 11 || errno == 16) {
        IOErrorKind.Busy
    } else if (errno == 125 || errno == 9) {
        IOErrorKind.Closed
    } else {
        IOErrorKind.Other
    }
}

func netCallFailure(status: Int32, message: String): IOException {
    let errno = -status
    let kind = netCallKind(errno)
    IOException(kind, 0, nativeStatus: errno,
        causes: [IOException(kind, message)])
}

/* Negative errno from a refused call, as a thrown Oros error. */
func checkNetCall(status: Int32, message: String): Unit {
    if (status >= 0) { return }
    throw netCallFailure(status, message)
}

/*
 * A decided operation. A positive status is that operation's errno; a negative
 * status is the stop class. `nativeStatus` keeps the errno observed in the same
 * generation, so a real error is never lost behind a stop.
 */
/*
 * The errno a decided operation itself observed.
 *
 * This is the syscall's own result, not an admission refusal: `ECANCELED` here
 * means the kernel reported it for this generation, so it stays `Other` with its
 * real code instead of being folded into the staging "lane is closed" class.
 * Only retirement (`EBADF`) and capacity (`EAGAIN`/`EBUSY`) keep a class of their
 * own, and an already arbitrated negative stop class never reaches this map.
 */
func netDecidedKind(errno: Int32): IOErrorKind {
    if (errno == 11 || errno == 16) {
        IOErrorKind.Busy
    } else if (errno == 9) {
        IOErrorKind.Closed
    } else {
        IOErrorKind.Other
    }
}

private func netResultFailure(status: Int32, nativeStatus: Int32, transferred: Int64): IOException {
    let kind = if (status > 0) { netDecidedKind(status) } else { IOErrorKind.fromStatusCode(status) }
    let code: Int32 = if (nativeStatus > 0) { nativeStatus } else if (status > 0) { status } else { 0 }
    IOException(kind, transferred, nativeStatus: code)
}

func unixNativeFailure(errno: Int32, phase!: NetworkPhase = NetworkPhase.UnixSocket,
    transferred!: Int64 = 0, endpoints!: ?SocketEndpointEvidence = None): IOException {
    let reason = match (errno) {
        case 1 | 13 => NetworkErrorCode.PermissionDenied
        case 98 => NetworkErrorCode.AddressInUse
        case 111 => NetworkErrorCode.ConnectRefused
        case 89 | 107 => NetworkErrorCode.NotConnected
        case 90 => NetworkErrorCode.MessageTooLarge
        case _ => NetworkErrorCode.SystemFailure
    }
    let kind = if (errno == 90) { IOErrorKind.LimitExceeded } else { netDecidedKind(errno) }
    NetworkIOException((phase, reason), kind, transferred, endpoints, nativeStatus: errno)
}

/*
 * Failure evidence for a decided Unix stream record. Only a real, positive
 * terminal errno qualifies: a latched stop stays a stop, so a late native
 * errno beside it never gains an endpoint claim. Dial and accept retain any
 * local name successfully observed before the terminal failure. Only a dial
 * can also record the destination it passed to connect(2).
 */
private func unixStreamFailureEvidence(op: Int32, record: CPointer<Unit>): ?SocketEndpointEvidence {
    if (op == NetOp.UnixConnect) {
        let remote = readFailureUnixName(record, NetAddressSelector.AttemptedPeer)
        let local = readFailureUnixName(record, NetAddressSelector.ObservedLocal)
        if (remote.isNone() && local.isNone()) { return None }
        return Some(SocketEndpointEvidence(attemptedRemote: remote.map { value => SocketEndpoint.Unix(value) },
            observedLocal: local.map { value => SocketEndpoint.Unix(value) }))
    }
    if (op == NetOp.UnixAccept) {
        let local = readFailureUnixName(record, NetAddressSelector.ObservedLocal)
        return local.map { value => SocketEndpointEvidence(observedLocal: Some(SocketEndpoint.Unix(value))) }
    }
    None
}

func decidedNetworkFailure(op: Int32, record: CPointer<Unit>, status: Int32, nativeStatus: Int32,
    count: Int64): IOException {
    if (status > 0) {
        if (NetOp.isUnixStream(op)) {
            return unixNativeFailure(status, transferred: count, endpoints: unixStreamFailureEvidence(op, record))
        }
        if (op == NetOp.UnixPeer) { return unixNativeFailure(status, transferred: count) }
        if (op == NetOp.UnixReceiveFrom) {
            return unixNativeFailure(status, phase: NetworkPhase.DatagramReceive, transferred: count)
        }
        if (op == NetOp.UnixSendTo || op == NetOp.UnixSend) {
            return unixNativeFailure(status, phase: NetworkPhase.DatagramSend, transferred: count)
        }
    }
    let cause = netResultFailure(status, nativeStatus, count)
    if (status <= 0) { return cause }
    // The decided request remains owned through these synchronous reads, before ack.
    let site = unsafe { ol_net_result_socket_stage(record) }
    if (site == NetSocketStage.Unspecified) { return cause }
    if (site == NetSocketStage.Connect) {
        let tag = unsafe { ol_net_result_connect_error(record) }
        return connectStageFailure(cause, tag, readNetworkAddress(record, NetAddressSelector.Peer))
    }
    if (site == NetSocketStage.Send || site == NetSocketStage.Receive) {
        return datagramFailure(op, record, cause)
    }
    // GET_LOCAL follows a successful getpeername or accept4. Earlier sites
    // must not read PEER as an observation: it can still be the dial target.
    let peer = if (site == NetSocketStage.GetLocal) { readNetworkAddress(record, NetAddressSelector.Peer) }
        else { None<IPSocketAddress> }
    socketRequestFailure(op, site, cause, peer)
}

private func datagramFailure(op: Int32, record: CPointer<Unit>, cause: IOException): NetworkIOException {
    let local = readNetworkAddress(record, NetAddressSelector.Local)
    let target = if (op == NetOp.SendTo) { readNetworkAddress(record, NetAddressSelector.Peer) }
        else { None<IPSocketAddress> }
    let facts = SocketEndpointEvidence(observedLocal: local.map { address => SocketEndpoint.Internet(address) },
        attemptedRemote: target.map { address => SocketEndpoint.Internet(address) })
    let (phase, operation) = if (op == NetOp.ReceiveFrom) {
        (NetworkPhase.DatagramReceive, SocketOperation.Receive)
    } else {
        (NetworkPhase.DatagramSend, SocketOperation.Send)
    }
    socketError(phase, SocketFailureStage.Active, operation, cause, endpoints: Some(facts))
}

/* Creates the engine and one reactor thread; never returns a partial engine. */
func newNetworkDriver(requestCapacity: Int64, payloadCapacity: Int64): CPointer<Unit> {
    if (requestCapacity <= 0 || payloadCapacity < 0) {
        throw IllegalArgumentException("Network capacity must be positive (payload may be zero)")
    }
    let (handle, error) = withNetError { errorPin =>
        unsafe { ol_net_new(requestCapacity, payloadCapacity, errorPin) }
    }
    match (handle) {
        case Some(engine) => engine
        case None =>
            checkNetCall(error, "Native network engine could not start")
            throw IllegalStateException("Native network engine did not initialize")
    }
}

/* Takes ownership of the completion read end exactly once. */
func takeNetworkWakeFD(engine: CPointer<Unit>): Int32 {
    let fd = unsafe { ol_net_take_wake_fd(engine) }
    if (fd < 0) { throw netCallFailure(fd, "Completion channel is not transferable") }
    fd
}

func createNetworkListener(engine: CPointer<Unit>, address: IPSocketAddress, backlog: Int32,
    configuration: ?TcpListenOptions): CPointer<Unit> {
    let parts = splitNetAddress(address)
    let result = Array<Int32>(2, repeat: 0)
    let settings = configuration.map { value => encodeListenerConfiguration(backlog, value) }
    let handle = withSocketFactory(parts, settings, result) { octets, input, config, output =>
        unsafe { ol_net_listener_result_v2(engine, octets, input, config, backlog, output) }
    }
    if (unsafe { !handle.isNull() }) { return handle }
    if (result[0] >= 0) { throw IllegalStateException("Native listener was not created") }
    let cause = netCallFailure(result[0], "Listener could not be created")
    throw socketFactoryFailure(NetworkPhase.ServerAccept, result[1], address, cause)
}

func readTcpListenerOption(endpoint: CPointer<Unit>, setting: TcpListenerOptionName, bound: IPSocketAddress): Int64 {
    // Tag numbers are the closed ol_net_tcp_listener_option_name set.
    let tag: Int32 = match (setting) {
        case TcpListenerOptionName.ReuseAddress => 1
        case TcpListenerOptionName.ReusePort => 2
        case TcpListenerOptionName.ReceiveBuffer => 3
        case TcpListenerOptionName.SendBuffer => 4
        case TcpListenerOptionName.Ipv6Only => 5
    }
    let value = [0i32]
    let status = unsafe {
        // The endpoint pin and value array live for this one bounded copy-out.
        let pin = acquireArrayRawData(value)
        try { ol_net_tcp_listener_option_v2(endpoint, tag, CPointer<Int32>(pin.pointer)) }
        finally { releaseArrayRawData(pin) }
    }
    // These are pre-syscall refusals by the checked native owner.
    if (status == -9) { throw IOException(IOErrorKind.Closed, 0) }
    if (status == -16) { throw IOException(IOErrorKind.Busy, 0) }
    if (status < 0) { throw netCallFailure(status, "TCP listener option query refused") }
    if (status > 0) {
        let evidence = SocketEndpointEvidence(observedLocal: Some(SocketEndpoint.Internet(bound)))
        throw socketError(NetworkPhase.ServerAccept, SocketFailureStage.Active, SocketOperation.GetOption,
            netCallFailure(-status, "TCP listener option query failed"), endpoints: Some(evidence))
    }
    Int64(value[0])
}

func createNetworkUnixEndpoint(engine: CPointer<Unit>, kind: Int32, name: Array<Byte>, backlog: ?Int32): CPointer<Unit> {
    let bindEntered = Array<Int32>(1, repeat: 0)
    let (handle, error) = withNetError { errorPin =>
        withNetOctets(name) { pointer =>
            // The ABI snapshots the name before starting the worker. No managed address escapes.
            unsafe {
                let enteredPin = acquireArrayRawData(bindEntered)
                try {
                    let entered = CPointer<Int32>(enteredPin.pointer)
                    if (let Some(queue) <- backlog) {
                        ol_net_unix_listener_result(engine, kind, pointer, Int32(name.size), queue, errorPin, entered)
                    } else {
                        ol_net_unix_datagram_result(engine, kind, pointer, Int32(name.size), errorPin, entered)
                    }
                } finally { releaseArrayRawData(enteredPin) }
            }
        }
    }
    match (handle) {
        case Some(endpoint) => endpoint
        case None =>
            if (error == NetListenerResult.Stopped) { throw IOException(IOErrorKind.Closed, 0) }
            /*
             * The same call that reported the errno also reports whether its
             * bind(2) ran. Only then is this call's own already-owned input an
             * attempted endpoint; a validation refusal, engine fence or failed
             * socket creation never becomes a failed attempt.
             */
            if (error < 0) {
                let endpoints: ?SocketEndpointEvidence =
                    if (bindEntered[0] != 0) { bindAttemptEvidence(kind, name) } else { None }
                throw unixNativeFailure(-error, endpoints: endpoints)
            }
            throw IllegalStateException("Native Unix endpoint was not created")
    }
}

func networkUnixEndpointIsOpening(endpoint: CPointer<Unit>): Bool {
    unsafe { ol_net_listener_state(endpoint, CPointer<Int32>(), CPointer<Int32>()) == 0 }
}

func requireNetworkUnixEndpointReady(endpoint: CPointer<Unit>): Unit {
    let stop = Array<Int32>(1, repeat: 0)
    let nativeStatus = Array<Int32>(1, repeat: 0)
    let state = unsafe {
        // The live endpoint is pinned by the caller; native fills both outputs in the same observation.
        let stopPin = acquireArrayRawData(stop)
        try {
            let statusPin = acquireArrayRawData(nativeStatus)
            try { ol_net_listener_state(endpoint, CPointer<Int32>(stopPin.pointer), CPointer<Int32>(statusPin.pointer)) }
            finally { releaseArrayRawData(statusPin) }
        } finally { releaseArrayRawData(stopPin) }
    }
    if (state == 1) { return }
    if (state == NetListenerResult.Stopped || (state == IOErrorKind.Closed.statusCode && stop[0] != 0)) {
        // A winning stop keeps its class; it is not an attempted-bind failure,
        // even when the worker observed a genuine errno beside it.
        throw IOException(IOErrorKind.fromStatusCode(stop[0]), 0, nativeStatus: nativeStatus[0])
    }
    if (state < 0) { throw unixNativeFailure(-state, endpoints: readEndpointAttemptEvidence(endpoint)) }
    throw IllegalStateException("Native Unix endpoint had no terminal state")
}


private func encodeListenerConfiguration(backlog: Int32, options: TcpListenOptions): Array<Int32> {
    let ipv6Only: Int32 = if (let Some(only) <- options.ipv6Only) { if (only) { 1 } else { 0 } } else { -1 }
    let accepted = options.accepted
    let (noDelay, keepAlive, receive, send) = if (let Some(tcp) <- accepted) {
        (if (tcp.noDelay) { 1i32 } else { -1i32 }, if (tcp.keepAlive) { 1i32 } else { -1i32 },
            tcp.receiveBufferBytes.getOrDefault({ => 0 }), tcp.sendBufferBytes.getOrDefault({ => 0 }))
    } else { (0i32, 0i32, 0i32, 0i32) }
    [backlog, if (options.reuseAddress) { 1i32 } else { 0i32 }, if (options.reusePort) { 1i32 } else { 0i32 },
        ipv6Only, options.receiveBufferBytes.getOrDefault({ => 0 }), options.sendBufferBytes.getOrDefault({ => 0 }),
        noDelay, keepAlive, receive, send]
}

// The factory synchronously consumes the IP octets and three address words,
// plus ten listener or five UDP config words, and fills two result words.
// NULL selects the default profile. No pointer is retained by the endpoint.
private func withSocketFactory(parts: NetAddressParts, settings: ?Array<Int32>, result: Array<Int32>,
    call: (CPointer<UInt8>, CPointer<Int32>, CPointer<Int32>, CPointer<Int32>) -> CPointer<Unit>): CPointer<Unit> {
    withNetOctets(parts.octets) { octets =>
        withNetAddressWords(parts) { input =>
            withSocketWords(result) { output =>
                if (let Some(words) <- settings) {
                    return withSocketWords(words) { config => call(octets, input, config, output) }
                }
                call(octets, input, CPointer<Int32>(), output)
            }
        }
    }
}

private func withSocketWords(words: Array<Int32>, call: (CPointer<Int32>) -> CPointer<Unit>): CPointer<Unit> {
    unsafe {
        let pin = acquireArrayRawData(words)
        try { call(CPointer<Int32>(pin.pointer)) } finally { releaseArrayRawData(pin) }
    }
}

func createNetworkDatagram(engine: CPointer<Unit>, address: IPSocketAddress, udp!: ?UdpBindOptions = None): CPointer<Unit> {
    let parts = splitNetAddress(address)
    let result = Array<Int32>(2, repeat: 0)
    let settings = udp.map { config => encodeUdpConfiguration(config) }
    let handle = withSocketFactory(parts, settings, result) { octets, input, config, output =>
        unsafe { ol_net_udp_result(engine, octets, input, config, output) }
    }
    if (unsafe { !handle.isNull() }) { return handle }
    if (result[0] >= 0) { throw IllegalStateException("Native datagram socket was not created") }
    let cause = netCallFailure(result[0], "Datagram socket could not be created")
    throw socketFactoryFailure(NetworkPhase.AddressSelection, result[1], address, cause)
}

private func encodeUdpConfiguration(config: UdpBindOptions): Array<Int32> {
    let only: Int32 = if (let Some(enabled) <- config.ipv6Only) { if (enabled) { 1 } else { 0 } } else { -1 }
    [if (config.reuseAddress) { 1i32 } else { 0i32 }, if (config.reusePort) { 1i32 } else { 0i32 },
        only, config.receiveBufferBytes.getOrDefault({ => 0 }), config.sendBufferBytes.getOrDefault({ => 0 })]
}

private func withNetAddressWords<T>(parts: NetAddressParts, body: (CPointer<Int32>) -> T): T {
    let words = [parts.family, parts.port, parts.scope]
    unsafe {
        let pinned = acquireArrayRawData(words)
        try { body(CPointer<Int32>(pinned.pointer)) }
        finally { releaseArrayRawData(pinned) }
    }
}

func changeNetworkUdpPeer(handle: CPointer<Unit>, peer: ?IPSocketAddress): (Int32, Int32) {
    let issued = Array<Int32>(1, repeat: 0)
    let status = unsafe {
        let pinned = acquireArrayRawData(issued)
        try { invokeUdpPeerChange(handle, peer, CPointer<Int32>(pinned.pointer)) }
        finally { releaseArrayRawData(pinned) }
    }
    (status, issued[0])
}

private func invokeUdpPeerChange(handle: CPointer<Unit>, peer: ?IPSocketAddress, issued: CPointer<Int32>): Int32 {
    // All words and addresses are pinned for the synchronous copy-in only.
    if (let Some(address) <- peer) {
        let parts = splitNetAddress(address)
        return withNetOctets(parts.octets, { octets =>
            withNetAddressWords(parts, { words => unsafe { ol_net_udp_set_peer_v2(handle, octets, words, issued) } })
        })
    }
    unsafe { ol_net_udp_set_peer_v2(handle, CPointer<UInt8>(), CPointer<Int32>(), issued) }
}

// Both v2 calls borrow the pinned scalar or address only during synchronous dispatch.
func networkUdpOption(handle: CPointer<Unit>, option: Int32, setting: ?Int32, bound: IPSocketAddress): Int64 {
    let result = [setting.getOrDefault({ => 0 })]
    let status = unsafe {
        let pin = acquireArrayRawData(result)
        try { ol_net_udp_option_v2(handle, option, if (setting.isSome()) { 1 } else { 0 }, CPointer<Int32>(pin.pointer)) }
        finally { releaseArrayRawData(pin) }
    }
    if (status != 0) {
        let operation = if (setting.isSome()) { SocketOperation.SetOption } else { SocketOperation.GetOption }
        checkUdpControl(status, "UDP option was refused", bound, operation)
    }
    Int64(result[0])
}

func networkUdpMembership(handle: CPointer<Unit>, group: NetAddressParts, index: Int32, join: Bool,
    bound: IPSocketAddress): Unit {
    let status = withNetOctets(group.octets, { octets =>
        unsafe { ol_net_udp_membership_v2(handle, octets, group.family, index, if (join) { 1 } else { 0 }) }
    })
    checkUdpControl(status, "UDP multicast membership was refused", bound, SocketOperation.SetOption)
}

private func checkUdpControl(status: Int32, message: String, bound: IPSocketAddress, operation: SocketOperation): Unit {
    // Only positive v2 results reached native dispatch. Admission has no operation evidence.
    if (status <= 0) { return checkNetCall(status, message) }
    let evidence = SocketEndpointEvidence(observedLocal: Some(SocketEndpoint.Internet(bound)))
    throw socketError(NetworkPhase.DatagramSend, SocketFailureStage.Active, operation,
        netCallFailure(-status, message), endpoints: Some(evidence))
}

func namedUnixKind(endpoint: UnixEndpoint): Int32 {
    match (endpoint.kind) {
        case UnixEndpointKind.Pathname => NetUnixKind.Pathname
        case UnixEndpointKind.Abstract => NetUnixKind.Abstract
        case UnixEndpointKind.Unnamed => throw IllegalArgumentException("Unnamed Unix endpoint is not a target")
    }
}

func setNetworkUnixPeer(request: CPointer<Unit>, kind: Int32, name: ByteView): Unit {
    let octets = name.toArray()
    let status = withNetOctets(octets, { pointer =>
        // The validated name is copied into native storage before this call returns.
        unsafe { ol_net_request_unix_peer(request, kind, pointer, Int32(octets.size)) }
    })
    checkNetCall(status, "Unix destination could not be staged")
}

func readNetworkUnixAddress(handle: CPointer<Unit>, which: Int32): ?UnixEndpoint {
    let name = Array<Byte>(Int64(NetUnixKind.MaximumNameBytes), repeat: 0)
    let kind = Array<Int32>(1, repeat: 0)
    let size = withNetOctets(name, { pointer =>
        // Both out buffers remain pinned only for the bounded copy from the live handle.
        unsafe {
            let tag = acquireArrayRawData(kind)
            try { ol_net_unix_address(handle, which, CPointer<Int32>(tag.pointer), pointer, NetUnixKind.MaximumNameBytes) }
            finally { releaseArrayRawData(tag) }
        }
    })
    if (size < 0) { throw netCallFailure(size, "Recorded Unix address could not be read") }
    if (size == 0) {
        if (kind[0] == 0) { return None }
        if (kind[0] == NetUnixKind.Unnamed) { return Some(UnixEndpoint.unnamed()) }
    } else if (size <= NetUnixKind.MaximumNameBytes) {
        let bytes = ByteView(name).slice(0, Int64(size))
        if (kind[0] == NetUnixKind.Pathname) { return Some(UnixEndpoint.pathname(bytes)) }
        if (kind[0] == NetUnixKind.Abstract) { return Some(UnixEndpoint.abstractName(bytes)) }
    }
    throw IllegalStateException("Native Unix address tag and length disagree")
}

/*
 * One recorded name for failure evidence. Unlike readNetworkUnixAddress this
 * never throws: evidence is optional, so an absent fact, a short buffer or an
 * inconsistent tag/length reports None and can never replace the primary errno
 * that is already being classified. Nothing here is copied beyond the native
 * record's own bytes and the UnixEndpoint's owned snapshot.
 */
private func readFailureUnixName(handle: CPointer<Unit>, which: Int32): ?UnixEndpoint {
    try { decodedFailureUnixName(handle, which) } catch (_: Exception) { None } catch (_: Error) { None }
}

private func decodedFailureUnixName(handle: CPointer<Unit>, which: Int32): ?UnixEndpoint {
    let name = Array<Byte>(Int64(NetUnixKind.MaximumNameBytes), repeat: 0)
    let kind = Array<Int32>(1, repeat: 0)
    let size = withNetOctets(name, { pointer =>
        unsafe {
            let tag = acquireArrayRawData(kind)
            try { ol_net_unix_address(handle, which, CPointer<Int32>(tag.pointer), pointer, NetUnixKind.MaximumNameBytes) }
            finally { releaseArrayRawData(tag) }
        }
    })
    if (size < 0 || size > NetUnixKind.MaximumNameBytes) { return None }
    if (size == 0) {
        // Only an observed Unnamed is a fact; an absent slot reports kind 0.
        if (kind[0] == NetUnixKind.Unnamed) { return Some(UnixEndpoint.unnamed()) }
        return None
    }
    let bytes = ByteView(name).slice(0, Int64(size))
    if (kind[0] == NetUnixKind.Pathname) { return Some(UnixEndpoint.pathname(bytes)) }
    if (kind[0] == NetUnixKind.Abstract) { return Some(UnixEndpoint.abstractName(bytes)) }
    return None
}

/* Evidence from one decided Unix record. Each slot is read through its own
 * provenance selector, so a staged target never becomes an observation and a
 * refused bind never becomes an attempt. */
private func readUnixFailureEvidence(record: CPointer<Unit>): ?SocketEndpointEvidence {
    let local = readFailureUnixName(record, NetAddressSelector.AttemptedLocal)
    let remote = readFailureUnixName(record, NetAddressSelector.AttemptedPeer)
    if (local.isNone() && remote.isNone()) { return None }
    SocketEndpointEvidence(
        attemptedLocal: local.map { value => SocketEndpoint.Unix(value) },
        attemptedRemote: remote.map { value => SocketEndpoint.Unix(value) })
}

/*
 * Evidence for a synchronously refused Unix open: the call's own input bytes,
 * attached only when that same native call certified its bind(2) ran. The
 * bytes are already owned here (`createNetworkUnixEndpoint` snapshots them
 * before the call), and `UnixEndpoint` snapshots once more so the evidence
 * never aliases caller storage.
 */
private func bindAttemptEvidence(kind: Int32, name: Array<Byte>): ?SocketEndpointEvidence {
    let view = ByteView(name)
    let endpoint: ?UnixEndpoint = if (kind == NetUnixKind.Pathname && name.size > 0) {
        Some(UnixEndpoint.pathname(view))
    } else if (kind == NetUnixKind.Abstract && name.size > 0) {
        Some(UnixEndpoint.abstractName(view))
    } else { None }
    endpoint.map { value => SocketEndpointEvidence(attemptedLocal: Some(SocketEndpoint.Unix(value))) }
}

/* Evidence for a refused pathname open, whose handle still exists: only the
 * bind input the worker really entered with is a fact. */
private func readEndpointAttemptEvidence(endpoint: CPointer<Unit>): ?SocketEndpointEvidence {
    let local = readFailureUnixName(endpoint, NetAddressSelector.AttemptedLocal)
    local.map { value => SocketEndpointEvidence(attemptedLocal: Some(SocketEndpoint.Unix(value))) }
}

/* Reads one recorded address; None when the ABI reports it was never recorded. */
func readNetworkAddress(handle: CPointer<Unit>, which: Int32): Option<IPSocketAddress> {
    let octets = Array<Byte>(16, repeat: 0)
    let family = Array<Int32>(1, repeat: 0)
    let port = Array<Int32>(1, repeat: 0)
    let scope = Array<Int32>(1, repeat: 0)
    let size = withNetOctets(octets) { buffer =>
        unsafe {
            let familyPin = acquireArrayRawData(family)
            let portPin = acquireArrayRawData(port)
            let scopePin = acquireArrayRawData(scope)
            try {
                ol_net_address(handle, which, buffer, 16, CPointer<Int32>(familyPin.pointer),
                    CPointer<Int32>(portPin.pointer), CPointer<Int32>(scopePin.pointer))
            } finally {
                releaseArrayRawData(scopePin)
                releaseArrayRawData(portPin)
                releaseArrayRawData(familyPin)
            }
        }
    }
    if (size < 0) { throw netCallFailure(size, "Recorded address could not be read") }
    if (size == 0) { return None }
    let used = if (size == 4) { 4 } else { 16 }
    let copy = Array<Byte>(used, repeat: 0)
    for (index in 0..used) { copy[index] = octets[index] }
    Some(joinNetAddress(copy, family[0], port[0], scope[0]))
}

/*
 * Stages one request, with the exact admission status. `-EBUSY` is the only
 * refusal that means "capacity"; every other NULL is a rejected staging, a
 * closed handle or allocation failure, and is reported as such.
 */
func prepareNetworkRequest(engine: CPointer<Unit>, opcode: Int32, endpoint: ?CPointer<Unit>,
    size: Int64): CPointer<Unit> {
    let endpointHandle = match (endpoint) {
        case Some(value) => value
        case None => unsafe { CPointer<Unit>() }
    }
    let error = Array<Int32>(1, repeat: 0)
    let request = unsafe {
        let pin = acquireArrayRawData(error)
        try {
            ol_net_prepare(engine, opcode, endpointHandle, size, 0, CPointer<Int32>(pin.pointer))
        } finally {
            releaseArrayRawData(pin)
        }
    }
    if (!unsafe { request.isNull() }) {
        if (error[0] != 0) { throw IllegalStateException("Staged network request reported a status") }
        return request
    }
    throw netStagingFailure(error[0])
}

/*
 * Admission refusal as its own class. Capacity is `Busy(0)`; a fenced engine is
 * `Closed`, an already-closed handle is `Closed`, and a rejected staging or an
 * allocation failure is `Other` — never a capacity claim it did not make.
 */
func netStagingFailure(status: Int32): IOException {
    let errno = -status
    let kind = match (errno) {
        case 16 => IOErrorKind.Busy
        /* A fenced engine or an already-closing endpoint handle: the staging
         * itself is closed, not cancelled by its caller. */
        case 125 => IOErrorKind.Closed
        case 9 => IOErrorKind.Closed
        /* -7 (E2BIG) arrives when one request exceeds the engine's whole
         * payload budget; that is a limit, not contention. */
        case 7 => IOErrorKind.LimitExceeded
        case _ => IOErrorKind.Other
    }
    IOException(kind, 0, nativeStatus: errno,
        causes: [IOException(kind, "Network request admission was refused")])
}

func setNetworkRequestPeer(request: CPointer<Unit>, address: IPSocketAddress): Unit {
    let parts = splitNetAddress(address)
    let status = withNetOctets(parts.octets) { octets =>
        unsafe { ol_net_request_peer(request, octets, parts.family, parts.port, parts.scope) }
    }
    checkNetCall(status, "Request peer address could not be set")
}

func setNetworkTcpOptions(request: CPointer<Unit>, options: TcpSocketOptions): Unit {
    let receiveBytes = options.receiveBufferBytes.getOrDefault({ => 0 })
    let sendBytes = options.sendBufferBytes.getOrDefault({ => 0 })
    let status = unsafe {
        ol_net_request_tcp_options(request, if (options.noDelay) { 1 } else { 0 },
            if (options.keepAlive) { 1 } else { 0 }, receiveBytes, sendBytes)
    }
    checkNetCall(status, "TCP socket options could not be staged")
}

/*
 * Copies the caller's bytes straight into the native payload this request
 * already reserved. Nothing is staged into a second managed array first, so an
 * oversize source is rejected by the reservation instead of being copied.
 */
func writeNetworkPayload(request: CPointer<Unit>, source: ByteView, size: Int64): Unit {
    if (size <= 0) { return }
    if (size > source.size) { throw IllegalArgumentException("Datagram payload exceeds its declared length") }
    unsafe {
        let buffer = ol_net_request_buffer(request)
        if (buffer.isNull()) { throw IllegalStateException("Network request has no payload buffer") }
        for (index in 0..size) { buffer.write(index, source[index]) }
    }
}

/* Copies the decided prefix into caller storage; never reads past `count`. */
func readNetworkPayload(request: CPointer<Unit>, destination: Array<Byte>, count: Int64): Unit {
    if (count <= 0) { return }
    if (count > destination.size) { throw IllegalStateException("Decided prefix exceeds caller storage") }
    unsafe {
        let buffer = ol_net_request_buffer(request)
        if (buffer.isNull()) { throw IllegalStateException("Network request has no payload buffer") }
        for (index in 0..count) { destination[index] = buffer.read(index) }
    }
}

/* Reclaims a descriptor this adapter already owns, after a failed hand-off. */
func closeOwnedFD(fd: Int32): Unit {
    if (fd < 0) { return }
    unsafe { close(fd); () }
}

func netHandleIdentity(handle: CPointer<Unit>): UIntNative {
    unsafe { handle.toUIntNative() }
}

/*
 * Requests endpoint closure without waiting. The descriptor may already be gone
 * (no request referenced it), so the closed probe is sampled to finish the
 * handle only when the close is already complete; otherwise the caller keeps
 * the handle registered until its last request settles.
 */
func requestEndpointClose(endpoint: CPointer<Unit>): Unit {
    checkNetCall(unsafe { ol_net_endpoint_close(endpoint) }, "Endpoint close was refused")
}

/* 1 once the endpoint descriptor is really gone, 0 while a request owns it. */
func endpointClosed(endpoint: CPointer<Unit>): Bool {
    unsafe { ol_net_endpoint_closed(endpoint) } == 1
}

/*
 * Frees a closed endpoint handle. Returns false when a request still references
 * the endpoint (its native record is not finished), which is the caller's
 * signal to retry after the last decided record rather than a fault.
 */
func freeClosedEndpoint(endpoint: CPointer<Unit>): Bool {
    let status = unsafe { ol_net_endpoint_free(endpoint) }
    if (status == 0) { return true }
    if (status == -16) { return false }
    throw netCallFailure(status, "Endpoint handle is still in use")
}

/*
 * Confirms the reactor thread is joined and its final control state retired.
 * Admission was already fenced by the caller, which drained every decided
 * record first; this only observes the join and releases the handle. Waiting is
 * on the native join confirmation and the destroyable handshake, never a
 * periodic probe of unrelated state.
 */
func retireNetworkDriver(engine: CPointer<Unit>): Int32 {
    unsafe { ol_net_stop(engine) }
    let confirmation = unsafe { ol_net_request_shutdown(engine) }
    if (unsafe { confirmation.isNull() }) {
        throw IllegalStateException("Missing network exit confirmation")
    }
    var outcome = unsafe { ol_net_exit_outcome(confirmation) }
    while (outcome == 0) {
        /* The reactor thread publishes this outcome in response to our own
         * shutdown request, so the spin is the join observation itself. */
        outcome = unsafe { ol_net_exit_outcome(confirmation) }
    }
    if (outcome != 1) { throw netCallFailure(outcome, "Network reactor could not join") }
    checkNetCall(unsafe { ol_net_ack_exit(engine) }, "Network exit confirmation is not ready")
    while (unsafe { ol_net_destroyable(engine) } == 0) {
        /* Only control references the caller already retired can remain. */
    }
    /* The joined reactor cannot publish another completion or fault. The
     * final hint might have failed after the managed dispatcher drained. */
    let fault = unsafe { ol_net_take_fault(engine) }
    checkNetCall(unsafe { ol_net_destroy(engine) }, "Network engine still owns control state")
    fault
}
