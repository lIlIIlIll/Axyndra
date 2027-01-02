package oros_linux.net

import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.time.Clock
import std.deriving.Derive
import std.sync.Monitor

enum DatagramLane { | Send | Receive | Peer }

@Derive[Equatable]
private enum DatagramUse { | Idle | Sending | Receiving | Duplex | ChangingPeer | Closing | Closed }

/** Owns admission and peer publication for one bound datagram endpoint. */
class DatagramEndpoint<Peer> {
    let engine: LinuxNetworkEngine
    let id: Int64
    private let gate = Monitor()
    private var use = DatagramUse.Idle
    private var peer: ?Peer = None

    init(engine: LinuxNetworkEngine, id: Int64) {
        this.engine = engine
        this.id = id
    }

    prop clock: Clock { get() { engine.clock } }

    func remoteAddress(): ?Peer {
        if (!engine.datagramEndpointLive(id)) { return None }
        synchronized(gate) { peer }
    }

    /* The caller owns a data or peer lane; a concurrent fence may still win. */
    func activePeer(): ?Peer {
        if (!engine.datagramEndpointLive(id)) { throw IOException(IOErrorKind.Closed, 0) }
        synchronized(gate) { requireOpen(); peer }
    }

    func publishPeer(next: ?Peer): Unit {
        engine.commitDatagramPeer(id, { => synchronized(gate) { requireOpen(); peer = next } })
    }

    func close(): Unit {
        try {
            engine.closeEndpoint(id, sealFacade: Some({ =>
                synchronized(gate) {
                    if (use != DatagramUse.Closed) {
                        use = DatagramUse.Closing
                        peer = None
                    }
                }
            }))
        } finally {
            // A release error is reported after removal; a pre-seal refusal
            // must leave the datagram usable.
            if (!engine.datagramEndpointLive(id)) {
                synchronized(gate) { use = DatagramUse.Closed }
            }
        }
    }

    private func requireOpen(): Unit {
        if (use == DatagramUse.Closed || use == DatagramUse.Closing) { throw IOException(IOErrorKind.Closed, 0) }
    }

    func borrow<T>(lane: DatagramLane, options: IOOptions, body: () -> T): T {
        options.checkActive(clock)
        synchronized(gate) {
            requireOpen()
            use = match ((use, lane)) {
                case (DatagramUse.Idle, DatagramLane.Send) => DatagramUse.Sending
                case (DatagramUse.Idle, DatagramLane.Receive) => DatagramUse.Receiving
                case (DatagramUse.Idle, DatagramLane.Peer) => DatagramUse.ChangingPeer
                case (DatagramUse.Receiving, DatagramLane.Send) |
                     (DatagramUse.Sending, DatagramLane.Receive) => DatagramUse.Duplex
                case _ => throw IOException(IOErrorKind.Busy, 0)
            }
        }
        try { body() }
        finally {
            synchronized(gate) {
                use = match ((use, lane)) {
                    case (DatagramUse.Duplex, DatagramLane.Send) => DatagramUse.Receiving
                    case (DatagramUse.Duplex, DatagramLane.Receive) => DatagramUse.Sending
                    case (DatagramUse.Closing, _) | (DatagramUse.Closed, _) => use
                    case _ => DatagramUse.Idle
                }
            }
        }
    }
}
