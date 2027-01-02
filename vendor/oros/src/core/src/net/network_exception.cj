package oros.net

import oros.io.{IOErrorKind, IOException}
import std.deriving.Derive
import std.net.IPSocketAddress

/**
 * 调用方指定或内核观察到的套接字端点。
 */
public enum SocketEndpoint {
    /**
     * 携带 IP 地址和端口的 Internet 端点。
     */
    | Internet(IPSocketAddress)
    /**
     * 携带路径、抽象名称或未命名状态的 Unix 域端点。
     */
    | Unix(UnixEndpoint)
}

/**
 * 同一次操作的输入和内核观察。各项相互独立，不用其他尝试的数据补齐缺项。
 */
public struct SocketEndpointEvidence {
    /**
     * 尝试使用的本地地址。
     *
     * @return 对应的 Internet 或 Unix 端点，未取得时为 None。
     */
    public let attemptedLocal: ?SocketEndpoint
    /**
     * 尝试访问的远端地址。
     *
     * @return 对应的 Internet 或 Unix 端点，未取得时为 None。
     */
    public let attemptedRemote: ?SocketEndpoint
    /**
     * 实际观察到的本地地址。
     *
     * @return 对应的 Internet 或 Unix 端点，未取得时为 None。
     */
    public let observedLocal: ?SocketEndpoint
    /**
     * 实际观察到的远端地址。
     *
     * @return 对应的 Internet 或 Unix 端点，未取得时为 None。
     */
    public let observedRemote: ?SocketEndpoint

    /**
     * 按原样保留一次操作中取得的地址事实。
     *
     * @param attemptedLocal 尝试使用的本地地址，默认 None。
     * @param attemptedRemote 尝试访问的远端地址，默认 None。
     * @param observedLocal 实际观察到的本地地址，默认 None。
     * @param observedRemote 实际观察到的远端地址，默认 None。
     */
    public init(attemptedLocal!: ?SocketEndpoint = None, attemptedRemote!: ?SocketEndpoint = None,
        observedLocal!: ?SocketEndpoint = None, observedRemote!: ?SocketEndpoint = None) {
        this.attemptedLocal = attemptedLocal
        this.attemptedRemote = attemptedRemote
        this.observedLocal = observedLocal
        this.observedRemote = observedRemote
    }
}

/**
 * 套接字操作失败时所处的生命周期阶段，不代表连接的当前状态。
 */
@Derive[Equatable, ToString]
public enum SocketFailureStage {
    /**
     * 创建套接字。
     */
    | Creation
    /**
     * 创建后设置初始选项。
     */
    | Configuration
    /**
     * 绑定本地端点，可涉及连接控制或本地地址查询。
     */
    | Binding
    /**
     * 启动监听或确认监听地址。
     */
    | Listening
    /**
     * 建立连接或核对选项和两端地址。
     */
    | Connecting
    /**
     * 接受连接、配置新流或确认本地地址。
     */
    | Accepting
    /**
     * 已交付端点的控制与数据传输。
     */
    | Active
    /**
     * 终结套接字。
     */
    | Closing
}

/**
 * 失败的具体操作，与外层生命周期阶段分别记录。
 */
@Derive[Equatable, ToString]
public enum SocketOperation {
    /**
     * 创建底层套接字。
     */
    | Create
    /**
     * 绑定本地地址。
     */
    | Bind
    /**
     * 使套接字开始监听。
     */
    | Listen
    /**
     * 发起连接或改变数据报默认对端。
     */
    | Connect
    /**
     * 从监听器接受连接。
     */
    | Accept
    /**
     * 查询内核选项。
     */
    | GetOption
    /**
     * 设置内核选项。
     */
    | SetOption
    /**
     * 查询实际本地端点。
     */
    | GetLocalAddress
    /**
     * 查询实际对端。
     */
    | GetPeerAddress
    /**
     * 接收字节或数据报。
     */
    | Receive
    /**
     * 发送字节或数据报。
     */
    | Send
    /**
     * 关闭套接字的传输方向。
     */
    | Shutdown
    /**
     * 关闭整个套接字。
     */
    | Close
}

/**
 * 保留一次已确认操作的不可变失败诊断，不从 errno 重建异常或跨尝试拼接地址。
 */
public struct SocketFailure {
    /**
     * 失败时的生命周期位置。
     *
     * @return 外层套接字阶段。
     */
    public let stage: SocketFailureStage
    /**
     * 实际失败的动作。
     *
     * @return 该阶段内的具体操作。
     */
    public let operation: SocketOperation
    /**
     * 保留提供方报告的原始 I/O 失败。
     *
     * @return 原异常对象，含已传输前缀。
     */
    public let cause: IOException
    /**
     * 本次失败时已知的端点。
     *
     * @return 未记录地址证据时为 None。
     */
    public let endpoints: ?SocketEndpointEvidence

    /**
     * 验证失败操作可在所给阶段发生，再保留原异常。
     *
     * @param stage 失败所在的生命周期阶段。
     * @param operation 实际失败的操作。
     * @param cause 提供方抛出的原始异常。
     * @param endpoints 同次操作的地址证据，默认 None。
     * @throws IllegalArgumentException 操作不属于所给阶段。
     */
    public init(stage: SocketFailureStage, operation: SocketOperation, cause: IOException,
        endpoints!: ?SocketEndpointEvidence = None) {
        if (!validSocketOperation(stage, operation)) {
            throw IllegalArgumentException("Socket operation is not valid at this stage")
        }
        this.stage = stage
        this.operation = operation
        this.cause = cause
        this.endpoints = endpoints
    }
}

private func validSocketOperation(stage: SocketFailureStage, operation: SocketOperation): Bool {
    match (stage) {
        case Creation => operation == SocketOperation.Create
        case Configuration => operation == SocketOperation.SetOption
        // Linux can disconnect a provisional UDP port during bind.
        case Binding => match (operation) {
            case Bind | Connect | GetLocalAddress => true
            case _ => false
        }
        case Listening => operation == SocketOperation.Listen || operation == SocketOperation.GetLocalAddress
        case Connecting => match (operation) {
            case Connect | GetOption | GetLocalAddress | GetPeerAddress => true
            case _ => false
        }
        case Accepting => match (operation) {
            case Accept | SetOption | GetLocalAddress => true
            case _ => false
        }
        case Active => match (operation) {
            // A delivered UDP socket can change and verify its default peer.
            case Connect | GetPeerAddress | GetLocalAddress | GetOption | SetOption | Receive | Send | Shutdown => true
            case _ => false
        }
        case Closing => operation == SocketOperation.Close
    }
}

/**
 * 带网络环节和原因分类的 I/O 异常。原 I/O 类别、已传输前缀和原生状态独立保留，分类不代表允许重试。
 */
public class NetworkIOException <: IOException {
    /**
     * 发生错误的网络环节。
     *
     * @return 生产方确认的失败阶段。
     */
    public let phase: NetworkPhase
    /**
     * 网络失败原因。
     *
     * @return 独立于 I/O 类别的错误分类。
     */
    public let code: NetworkErrorCode
    /**
     * 本次失败关联的端点证据。
     *
     * @return 未取得地址信息时为 None。
     */
    public let endpoints: ?SocketEndpointEvidence
    /**
     * 具体套接字操作的失败诊断。
     *
     * @return 未确认具体失败操作时为 None。
     */
    public let socketFailure: ?SocketFailure

    /**
     * 记录未附带端点或具体套接字操作的网络失败。
     *
     * @param phase 失败发生的网络环节。
     * @param code 网络失败原因。
     * @param kind 底层 I/O 错误类别。
     * @param transferred 已传输的前缀字节数。
     * @param nativeStatus 原生状态码，默认 0。
     * @param causes 原始异常列表，默认为空。
     */
    public init(phase: NetworkPhase, code: NetworkErrorCode, kind: IOErrorKind, transferred: Int64,
        nativeStatus!: Int32 = 0, causes!: Array<Exception> = []) {
        this((phase, code), kind, transferred, None, nativeStatus: nativeStatus, causes: causes)
    }

    /**
     * 附带端点事实但不推断具体失败操作。
     *
     * @param classification 网络环节与原因代码组成的二元组。
     * @param kind 底层 I/O 错误类别。
     * @param transferred 已传输的前缀字节数。
     * @param endpoints 同一次操作取得的端点证据，未取得时为 None。
     * @param nativeStatus 原生状态码，默认 0。
     * @param causes 原始异常列表，默认为空。
     */
    public init(classification: (NetworkPhase, NetworkErrorCode), kind: IOErrorKind, transferred: Int64,
        endpoints: ?SocketEndpointEvidence, nativeStatus!: Int32 = 0, causes!: Array<Exception> = []) {
        super(kind, transferred, nativeStatus: nativeStatus, causes: causes)
        let (phase, code) = classification
        this.phase = phase
        this.code = code
        this.endpoints = endpoints
        socketFailure = None
    }

    /**
     * 保留提供方已确认的套接字失败，以原异常为直接原因并沿用其类别、进度和原生状态。
     *
     * @param classification 网络环节与原因代码组成的二元组。
     * @param failure 包含原异常及同次操作端点证据的记录。
     */
    public init(classification: (NetworkPhase, NetworkErrorCode), failure: SocketFailure) {
        super(failure.cause.kind, failure.cause.transferred, nativeStatus: failure.cause.nativeStatus,
            causes: [failure.cause])
        let (phase, code) = classification
        this.phase = phase
        this.code = code
        endpoints = failure.endpoints
        socketFailure = Some(failure)
    }

    internal init(primary: NetworkIOException, causes: Array<Exception>) {
        super(primary.kind, primary.transferred, nativeStatus: primary.nativeStatus, causes: causes)
        phase = primary.phase
        code = primary.code
        endpoints = primary.endpoints
        socketFailure = primary.socketFailure
    }

    /**
     * 为异常显示提供类型名称。
     *
     * @return 字符串 NetworkIOException。
     */

    protected override func getClassName(): String { "NetworkIOException" }
}
