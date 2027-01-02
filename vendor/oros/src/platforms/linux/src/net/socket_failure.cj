package oros_linux.net

import oros.io.IOException
import oros.net.{NetworkErrorCode, NetworkIOException, NetworkPhase, SocketEndpoint, SocketEndpointEvidence,
    SocketFailure, SocketFailureStage, SocketOperation}
import std.net.IPSocketAddress

// OL_NET_STAGE_* identify native failure sites, not public lifecycle ordinals.
class NetSocketStage {
    static let Unspecified: Int32 = 0
    static let Configure: Int32 = 1
    static let Bind: Int32 = 2
    static let Connect: Int32 = 3
    static let Accept: Int32 = 4
    static let Create: Int32 = 5
    static let Listen: Int32 = 6
    static let GetLocal: Int32 = 7
    static let GetPeer: Int32 = 8
    static let GetOption: Int32 = 9
    static let Send: Int32 = 10
    static let Receive: Int32 = 11
    static let PortDisconnect: Int32 = 12
    static let PortRebind: Int32 = 13
    static let PeerVerify: Int32 = 14
}

// Do not infer a connect verdict from an infrastructure or option errno.
// Only the sealed connect tag can authorize the existing dial classification.
private func socketCode(errno: Int32): NetworkErrorCode {
    match (errno) {
        case 1 | 13 => NetworkErrorCode.PermissionDenied
        case 12 | 23 | 24 | 105 => NetworkErrorCode.ResourceExhausted
        case 22 => NetworkErrorCode.InvalidArgument
        case 32 => NetworkErrorCode.BrokenPipe
        case 90 => NetworkErrorCode.MessageTooLarge
        case 95 => NetworkErrorCode.Unsupported
        case 98 => NetworkErrorCode.AddressInUse
        case 104 => NetworkErrorCode.ConnectionReset
        case 107 => NetworkErrorCode.NotConnected
        case 110 => NetworkErrorCode.TimedOut
        case _ => NetworkErrorCode.SystemFailure
    }
}

func socketError(phase: NetworkPhase, stage: SocketFailureStage, operation: SocketOperation,
    cause: IOException, endpoints!: ?SocketEndpointEvidence = None): NetworkIOException {
    let detail = SocketFailure(stage, operation, cause, endpoints: endpoints)
    NetworkIOException((phase, socketCode(cause.nativeStatus)), detail)
}

func socketFactoryFailure(phase: NetworkPhase, site: Int32, address: IPSocketAddress,
    cause: IOException): IOException {
    match (site) {
        case _ where site == NetSocketStage.Unspecified => cause
        case _ where site == NetSocketStage.Create =>
            socketError(phase, SocketFailureStage.Creation, SocketOperation.Create, cause)
        case _ where site == NetSocketStage.Configure =>
            socketError(phase, SocketFailureStage.Configuration, SocketOperation.SetOption, cause)
        case _ where site == NetSocketStage.Bind =>
            let evidence = SocketEndpointEvidence(attemptedLocal: Some(SocketEndpoint.Internet(address)))
            socketError(phase, SocketFailureStage.Binding, SocketOperation.Bind, cause, endpoints: Some(evidence))
        case _ where site == NetSocketStage.PortDisconnect =>
            socketError(phase, SocketFailureStage.Binding, SocketOperation.Connect, cause)
        case _ where site == NetSocketStage.PortRebind =>
            socketError(phase, SocketFailureStage.Binding, SocketOperation.Bind, cause)
        case _ where site == NetSocketStage.Listen =>
            socketError(phase, SocketFailureStage.Listening, SocketOperation.Listen, cause)
        case _ where site == NetSocketStage.GetLocal =>
            let stage = if (let NetworkPhase.ServerAccept <- phase) { SocketFailureStage.Listening }
                else { SocketFailureStage.Binding }
            socketError(phase, stage, SocketOperation.GetLocalAddress, cause)
        case _ => throw IllegalStateException("Invalid socket factory site")
    }
}

func socketRequestFailure(op: Int32, site: Int32, cause: IOException, peer: ?IPSocketAddress): IOException {
    let accepting = op == NetOp.Accept
    let phase = if (accepting) { NetworkPhase.ServerAccept } else { NetworkPhase.TcpConnect }
    let stage = if (accepting) { SocketFailureStage.Accepting } else { SocketFailureStage.Connecting }
    match (site) {
        case _ where site == NetSocketStage.Create && !accepting =>
            socketError(phase, SocketFailureStage.Creation, SocketOperation.Create, cause)
        case _ where site == NetSocketStage.Configure =>
            let owner = if (accepting) { stage } else { SocketFailureStage.Configuration }
            socketError(phase, owner, SocketOperation.SetOption, cause)
        case _ where site == NetSocketStage.Accept && accepting =>
            socketError(phase, stage, SocketOperation.Accept, cause)
        case _ where site == NetSocketStage.GetLocal =>
            let observed = peer.map { value => SocketEndpointEvidence(observedRemote: Some(SocketEndpoint.Internet(value))) }
            socketError(phase, stage, SocketOperation.GetLocalAddress, cause, endpoints: observed)
        case _ where site == NetSocketStage.GetPeer && !accepting =>
            socketError(phase, stage, SocketOperation.GetPeerAddress, cause)
        case _ where site == NetSocketStage.GetOption && !accepting =>
            socketError(phase, stage, SocketOperation.GetOption, cause)
        case _ => throw IllegalStateException("Invalid socket acquisition site")
    }
}

func connectStageFailure(cause: IOException, tag: Int32, peer: ?IPSocketAddress): NetworkIOException {
    let code = match (tag) {
        case _ where tag == NetConnectError.Refused => NetworkErrorCode.ConnectRefused
        case _ where tag == NetConnectError.HostUnreachable => NetworkErrorCode.HostUnreachable
        case _ where tag == NetConnectError.NetworkUnreachable => NetworkErrorCode.NetworkUnreachable
        case _ where tag == NetConnectError.Reset => NetworkErrorCode.ConnectionReset
        case _ where tag == NetConnectError.BrokenPipe => NetworkErrorCode.BrokenPipe
        case _ where tag == NetConnectError.TimedOut => NetworkErrorCode.TimedOut
        case _ where tag == NetConnectError.Unclassified => socketCode(cause.nativeStatus)
        case _ => throw IllegalStateException("Invalid connect error classification")
    }
    let evidence = peer.map { value => SocketEndpointEvidence(attemptedRemote: Some(SocketEndpoint.Internet(value))) }
    let detail = SocketFailure(SocketFailureStage.Connecting, SocketOperation.Connect, cause, endpoints: evidence)
    NetworkIOException((NetworkPhase.TcpConnect, code), detail)
}

func udpPeerFailure(site: Int32, cause: IOException, bound: IPSocketAddress,
    target: ?IPSocketAddress): IOException {
    let operation = match (site) {
        case _ where site == NetSocketStage.Connect => SocketOperation.Connect
        case _ where site == NetSocketStage.GetPeer => SocketOperation.GetPeerAddress
        case _ where site == NetSocketStage.GetLocal => SocketOperation.GetLocalAddress
        case _ where site == NetSocketStage.Configure => SocketOperation.SetOption
        case _ where site == NetSocketStage.Unspecified || site == NetSocketStage.PeerVerify => return cause
        case _ => throw IllegalStateException("Invalid UDP peer operation")
    }
    let evidence = SocketEndpointEvidence(observedLocal: Some(SocketEndpoint.Internet(bound)),
        attemptedRemote: target.map { address => SocketEndpoint.Internet(address) })
    socketError(NetworkPhase.DatagramSend, SocketFailureStage.Active, operation, cause, endpoints: Some(evidence))
}
