package oros.http

import oros.io.{IOErrorKind, IOException}
import std.deriving.Derive
import std.sync.Monitor

@Derive[Equatable]
enum HttpClientSecurityPinState { | Reserved | Active | Returned }

/**
 * 协调同一安全配置的预留与激活，不调用外部回调；凭据和在用连接仍归提供方管理。
 */
public class HttpClientSecurityPins {
    private static let MaximumPins: Int64 = 65536
    private let gate = Monitor()
    private var prepared: Int64 = 0
    private var active: Int64 = 0
    private var sealed = false

    /**
     * 创建尚未封闭且无使用者的配置授权器。
     */
    public init() {}

    /**
     * 为候选代保留资格，不授权创建 TLS 引擎。
     * @return 需要激活或归还的预留。
     * @throws IllegalStateException 配置已封闭。
     * @throws IOException 预留和活动资格达到上限时报 Busy(0)。
     */
    public func reserve(): HttpClientSecurityPin {
        let pin = HttpClientSecurityPin(this)
        synchronized(gate) {
            if (sealed) { throw IllegalStateException("the HTTP security profile is sealed") }
            if (prepared + active == MaximumPins) { throw IOException(IOErrorKind.Busy, 0) }
            prepared++
        }
        pin
    }

    /**
     * 永久拒绝新预留、激活和工厂授权，重复封闭无效。
     */
    public func seal(): Unit { synchronized(gate) { sealed = true } }

    /**
     * 检查配置是否已封闭且所有预留及活动资格都已归还。
     * @return 一旦为真即保持；不代表引擎或传输已退役，清除凭据前仍须等待实际使用结束。
     */
    public func retirementReady(): Bool { synchronized(gate) { sealed && prepared == 0 && active == 0 } }

    func activate(pin: HttpClientSecurityPin): Unit {
        synchronized(gate) {
            if (sealed || pin.state != HttpClientSecurityPinState.Reserved) {
                throw IllegalStateException("the HTTP security pin cannot activate")
            }
            prepared--
            active++
            pin.state = HttpClientSecurityPinState.Active
        }
    }

    func requireActive(pin: HttpClientSecurityPin): Unit {
        synchronized(gate) {
            if (sealed || pin.state != HttpClientSecurityPinState.Active) {
                throw IllegalStateException("the HTTP security pin does not authorize a connection")
            }
        }
    }

    func returned(pin: HttpClientSecurityPin): Bool {
        synchronized(gate) { pin.state == HttpClientSecurityPinState.Returned }
    }

    func giveBack(pin: HttpClientSecurityPin): Unit {
        synchronized(gate) {
            match (pin.state) {
                case HttpClientSecurityPinState.Returned => return
                case HttpClientSecurityPinState.Reserved => prepared--
                case HttpClientSecurityPinState.Active =>
                    active--
                    if (active == 0) { sealed = true }
            }
            pin.state = HttpClientSecurityPinState.Returned
        }
    }
}

/**
 * 一次安全配置使用资格。归还未激活的预留不封闭配置，归还最后一个活动资格则永久封闭。
 */
public class HttpClientSecurityPin {
    private let owner: HttpClientSecurityPins
    var state = HttpClientSecurityPinState.Reserved // guarded by owner

    init(owner: HttpClientSecurityPins) { this.owner = owner }

    /**
     * 读取该资格是否已经归还。
     * @return 该资格是否已经归还。
     */
    public prop isReturned: Bool { get() { owner.returned(this) } }

    /**
     * 将一次预留提升为活动资格。
     * @throws IllegalStateException 配置已封闭或资格不处于预留状态。
     */
    public func activate(): Unit { owner.activate(this) }

    /**
     * 确认当前仍有权创建连接。
     * @throws IllegalStateException 资格未激活、已归还或配置已封闭。
     */
    public func requireActive(): Unit { owner.requireActive(this) }

    /**
     * 归还预留或活动资格，重复归还无效。
     */
    public func release(): Unit { owner.giveBack(this) }
}
