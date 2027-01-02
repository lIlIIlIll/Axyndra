package oros.http

import std.collection.HashMap
import std.sync.{AtomicBool, Mutex}
import oros.http.h2.Http2DataClaim

/**
 * 限制同一托管客户端或监听器上的发送缓冲；DATA 计入九字节帧头，普通控制帧单独计量，连接退役帧另有界限。
 */
public struct Http2OutboundLimits {
    /**
     * 记录已接纳 DATA 帧的总字节额度。
     * @return 已接纳 DATA 帧的总字节额度。
     */
    public let dataBytes: UInt64
    /**
     * 记录普通控制帧的总字节额度。
     * @return 普通控制帧的总字节额度。
     */
    public let ordinaryControlBytes: UInt64
    /**
     * 记录单个所有者的 DATA 字节上限。
     * @return 单个所有者的 DATA 字节上限。
     */
    public let dataBytesPerOwner: UInt64
    /**
     * 记录同时计量的所有者数量上限。
     * @return 同时计量的所有者数量上限。
     */
    public let maximumOwners: Int64
    /**
     * 记录可选的收发 DATA 联合限制，默认无。
     * @return 可选的收发 DATA 联合限制，默认无。
     */
    public let managedData: ?Http2ManagedDataLimits

    /**
     * 配置跨连接发送额度。
     * @param dataBytes 全局 DATA 字节数，默认 119 MiB。
     * @param ordinaryControlBytes 普通控制帧字节数，默认 1 MiB。
     * @param dataBytesPerOwner 单所有者 DATA 字节数，默认 32 MiB。
     * @param maximumOwners 最多所有者数，默认 8192。
     * @param managedData 可选托管收发限制，默认无。
     * @throws IllegalArgumentException 字节额度为零、单所有者超过总量、两类总量之和溢出或所有者数不在 1 至 65536。
     */
    public init(dataBytes!: UInt64 = 119u64 * 1048576u64, ordinaryControlBytes!: UInt64 = 1048576u64,
        dataBytesPerOwner!: UInt64 = 32u64 * 1048576u64, maximumOwners!: Int64 = 8192,
        managedData!: ?Http2ManagedDataLimits = None) {
        if (dataBytesPerOwner == 0u64 || dataBytesPerOwner > dataBytes || ordinaryControlBytes == 0u64 ||
            ordinaryControlBytes > UInt64.Max - dataBytes || maximumOwners < 1 || maximumOwners > 65536) {
            throw IllegalArgumentException("Invalid HTTP/2 aggregate outbound limits")
        }
        this.dataBytes = dataBytes
        this.ordinaryControlBytes = ordinaryControlBytes
        this.dataBytesPerOwner = dataBytesPerOwner
        this.maximumOwners = maximumOwners
        this.managedData = managedData
    }

    static func serverDefault(): Http2OutboundLimits {
        Http2OutboundLimits(dataBytes: 63u64 * 1048576u64, dataBytesPerOwner: 16u64 * 1048576u64)
    }
}

/**
 * 单列主机接收额度；路由和源站限制均合计保留的接收载荷与待发送 DATA。
 */
public struct Http2ManagedDataLimits {
    /**
     * 记录全局接收载荷的字节额度。
     * @return 全局接收载荷的字节额度。
     */
    public let receiveBytes: UInt64
    /**
     * 记录每条路由的收发合计字节额度。
     * @return 每条路由的收发合计字节额度。
     */
    public let bytesPerRoute: UInt64
    /**
     * 记录每个源站的收发合计字节额度。
     * @return 每个源站的收发合计字节额度。
     */
    public let bytesPerOrigin: UInt64

    /**
     * 配置托管 DATA 资源上限。
     * @param receiveBytes 接收字节数，默认 8388480。
     * @param bytesPerRoute 路由字节数，默认 32 MiB。
     * @param bytesPerOrigin 源站字节数，默认 64 MiB。
     * @throws IllegalArgumentException 接收或路由额度为零，或路由额度超过源站额度。
     */
    public init(receiveBytes!: UInt64 = 8388480u64, bytesPerRoute!: UInt64 = 32u64 * 1048576u64,
        bytesPerOrigin!: UInt64 = 64u64 * 1048576u64) {
        if (receiveBytes == 0u64 || bytesPerRoute == 0u64 || bytesPerRoute > bytesPerOrigin) {
            throw IllegalArgumentException("Invalid HTTP/2 aggregate DATA limits")
        }
        this.receiveBytes = receiveBytes
        this.bytesPerRoute = bytesPerRoute
        this.bytesPerOrigin = bytesPerOrigin
    }

    static func serverDefault(): Http2ManagedDataLimits {
        Http2ManagedDataLimits(receiveBytes: 67107840u64, bytesPerRoute: 16u64 * 1048576u64,
            bytesPerOrigin: 32u64 * 1048576u64)
    }
}

// All components come from one admitted origin or a validated request authority.
struct Http2OutboundOwner {
    let origin: HttpOriginKey
    let route: String

    init(host: String, port: Int64, secure: Bool, proxy!: ?String = None) {
        origin = HttpOriginKey(host, port, secure)
        route = proxy.getOrDefault({ => "" })
    }
}

struct HttpOriginKey <: Equatable<HttpOriginKey> & Hashable {
    HttpOriginKey(let host: String, let port: Int64, let secure: Bool) {}

    public operator func ==(other: HttpOriginKey): Bool {
        host == other.host && port == other.port && secure == other.secure
    }

    public func hashCode(): Int64 {
        var hasher = DefaultHasher()
        hasher.write(host)
        hasher.write(port)
        hasher.write(secure)
        hasher.finish()
    }
}

private class Http2OriginData {
    // Empty is the direct route. A selected proxy always has a nonempty
    // validated endpoint identity; no credential or address sample is stored.
    let routes = HashMap<String, UInt64>()
    var combined = 0u64
    var outbound = 0u64
}

private enum Http2DataLane { | Receive | Send }

private class Http2ReceivedDataClaim <: Http2DataClaim {
    private let ledger: Http2OutboundLedger
    private let owner: Http2OutboundOwner
    private let bytes: UInt64
    private let released = AtomicBool(false)

    init(ledger: Http2OutboundLedger, owner: Http2OutboundOwner, bytes: UInt64) {
        this.ledger = ledger
        this.owner = owner
        this.bytes = bytes
    }

    public func release(): Unit {
        if (released.compareAndSwap(false, true)) { ledger.returnReceivedData(owner, bytes) }
    }
}

/** Leaf lock shared by the scheduler and receive owners. A claim or ticket
 * holds the same charge through all parser, writer and application handoffs. */
class Http2OutboundLedger {
    let limits: Http2OutboundLimits
    private let managed: Http2ManagedDataLimits
    private let gate = Mutex()
    private let origins = HashMap<HttpOriginKey, Http2OriginData>()
    private var owners = 0
    private var data = 0u64
    private var received = 0u64
    private var control = 0u64

    init(limits: Http2OutboundLimits, listener!: Bool = false) {
        this.limits = limits
        managed = match (limits.managedData) {
            case Some(configured) => configured
            case None => if (listener) { Http2ManagedDataLimits.serverDefault() } else { Http2ManagedDataLimits() }
        }
    }

    func tryChargeData(owner: Http2OutboundOwner, bytes: UInt64): Bool {
        tryCharge(owner, bytes, Http2DataLane.Send)
    }

    func tryReceive(owner: Http2OutboundOwner, bytes: UInt64): ?Http2DataClaim {
        if (!tryCharge(owner, bytes, Http2DataLane.Receive)) { return None }
        var created = false
        try {
            let claim: Http2DataClaim = Http2ReceivedDataClaim(this, owner, bytes)
            created = true
            Some(claim)
        } finally {
            if (!created) { returnReceivedData(owner, bytes) }
        }
    }

    private func tryCharge(owner: Http2OutboundOwner, bytes: UInt64, lane: Http2DataLane): Bool {
        synchronized(gate) {
            if (!laneCanCharge(bytes, lane) || bytes > managed.bytesPerRoute) { return false }
            let existing = origins.get(owner.origin)
            let origin = if (let Some(row) <- existing) { row } else {
                if (owners >= limits.maximumOwners) { return false }
                Http2OriginData()
            }
            let routeBytes = origin.routes.get(owner.route)
            if (routeBytes.isNone() && owners >= limits.maximumOwners) { return false }
            let prior = routeBytes.getOrDefault({ => 0u64 })
            if (bytes > managed.bytesPerRoute - prior || bytes > managed.bytesPerOrigin - origin.combined) {
                return false
            }
            if (let Http2DataLane.Send <- lane && bytes > limits.dataBytesPerOwner - origin.outbound) { return false }
            origin.routes[owner.route] = prior + bytes
            if (existing.isNone()) { origins[owner.origin] = origin }
            if (routeBytes.isNone()) { owners++ }
            origin.combined += bytes
            if (let Http2DataLane.Send <- lane) { origin.outbound += bytes; data += bytes }
            else { received += bytes }
            true
        }
    }

    private func laneCanCharge(bytes: UInt64, lane: Http2DataLane): Bool {
        match (lane) {
            case Http2DataLane.Send => bytes <= limits.dataBytes - data
            case Http2DataLane.Receive => bytes <= managed.receiveBytes - received
        }
    }

    func returnData(owner: Http2OutboundOwner, bytes: UInt64): Unit {
        returnCharge(owner, bytes, Http2DataLane.Send)
    }

    func returnReceivedData(owner: Http2OutboundOwner, bytes: UInt64): Unit {
        returnCharge(owner, bytes, Http2DataLane.Receive)
    }

    private func returnCharge(owner: Http2OutboundOwner, bytes: UInt64, lane: Http2DataLane): Unit {
        synchronized(gate) {
            let origin = origins[owner.origin]
            let left = origin.routes[owner.route] - bytes
            if (left == 0u64) {
                let _ = origin.routes.remove(owner.route)
                owners--
                if (origin.routes.isEmpty()) { let _ = origins.remove(owner.origin) }
            } else { origin.routes[owner.route] = left }
            origin.combined -= bytes
            if (let Http2DataLane.Send <- lane) { origin.outbound -= bytes; data -= bytes }
            else { received -= bytes }
        }
    }

    func tryChargeControl(bytes: UInt64): Bool {
        synchronized(gate) {
            if (bytes > limits.ordinaryControlBytes - control) { return false }
            control += bytes
            true
        }
    }

    func returnControl(bytes: UInt64): Unit {
        synchronized(gate) {
            if (bytes > control) { throw IllegalStateException("HTTP/2 control charge returned twice") }
            control -= bytes
        }
    }
}
