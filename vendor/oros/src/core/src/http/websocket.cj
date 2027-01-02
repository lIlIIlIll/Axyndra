/*
 * RFC 6455 WebSocket framing, handshake and an upgraded HTTP/1.1 session.
 *
 * Adapted from Wirestack `src/http/websocket.cj`,
 * `src/http/websocket_handshake.cj`, `src/http/websocket_url.cj` and
 * `src/http/upgrade.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-http1.md).
 *
 * Changed for Oros:
 *   - the package is `oros.http` and the transport is the existing
 *     `HttpDuplex` (a `DirectReader`, a `DirectWriter` and one terminal
 *     resource), so no second duplex SPI exists and no TLS module is imported;
 *   - secrets and the SHA-1 accept digest come from an injected
 *     `WebSocketCrypto`. This SDK's standard library exposes neither a SHA-1
 *     digest nor a CSPRNG, so the package implements no cipher of its own: an
 *     application selects a provider, and a missing provider is a hard failure
 *     rather than a weak fallback;
 *   - `OperationContext` became `oros.io.IOOptions`, and the signalled
 *     admission slots use `Mutex`/`Condition` instead of `Monitor`;
 *   - the upgrade path is a handshake over a duplex the caller already owns.
 *     A `101` response's prefetched bytes are delivered exactly once, before
 *     any later transport read, and the duplex is never returned to a pool
 *     because this package has no pool.
 *
 * Unchanged: opcode/RSV/masking rules, control-frame limits, canonical length
 * encodings, fragmentation progression, incremental UTF-8 validation, close
 * status grammar, automatic Pong, the RFC accept-key construction and the
 * one-reader/one-writer-with-one-waiter admission policy.
 */

package oros.http

import oros.text.utf8.{Utf8ContinuationLower, Utf8ContinuationUpper, utf8LeadShape}
import oros.binary.{getU16BE, getU64BE, putU16BE, putU64BE}
import oros.text.asciiCaseEquals
import std.collection.ArrayList

import oros.bytes.ByteView
import oros.crypto.{SecureRandom, Sha1Base64Digest}
import oros.io.{DirectReader, DirectResource, DirectWriter, IOErrorKind, IOException, IOOptions}
import oros.time.Clock
import oros.encoding.{base64Encode, isCanonicalBase64}
import std.sync.{Condition, Mutex}

private const WEBSOCKET_ACCEPT_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
private const WEBSOCKET_CLIENT_KEY_BYTES: Int64 = 16
private const WEBSOCKET_MASK_BYTES: Int64 = 4
private const WEBSOCKET_CONTROL_BYTES: Int64 = 125
/* The protocol token this endpoint speaks; never the client's spelling. */
private const WEBSOCKET_PROTOCOL_TOKEN = "websocket"
/* Bound on a distinct subprotocol offer, matching the client-side limit. */
private const WEBSOCKET_MAX_SUBPROTOCOLS: Int64 = 32

/**
 * 决定 WebSocket 帧强制掩码方向的端点角色。
 */
public enum WebSocketRole {
    /**
     * 客户端发送帧必须加掩码，接收帧不得带掩码。
     */
    | Client
    /**
     * 服务端发送帧不加掩码，接收帧必须带掩码。
     */
    | Server
}

/**
 * 不使用扩展时支持的 RFC 6455 帧操作码。
 */
public enum WebSocketOpcode <: Equatable<WebSocketOpcode> {
    /**
     * 继续前一条尚未结束的分片消息。
     */
    | Continuation
    /**
     * 开始 UTF-8 文本消息。
     */
    | Text
    /**
     * 开始二进制消息。
     */
    | Binary
    /**
     * 请求或确认关闭的控制帧。
     */
    | Close
    /**
     * 携带探测载荷的控制帧。
     */
    | Ping
    /**
     * 确认探测的控制帧。
     */
    | Pong

    /**
     * 比较帧操作码。
     * @param other 另一操作码。
     * @return 两者表示相同帧类型时为真。
     */
    public operator func ==(other: WebSocketOpcode): Bool {
        match ((this, other)) {
            case (WebSocketOpcode.Continuation, WebSocketOpcode.Continuation) |
                (WebSocketOpcode.Text, WebSocketOpcode.Text) |
                (WebSocketOpcode.Binary, WebSocketOpcode.Binary) |
                (WebSocketOpcode.Close, WebSocketOpcode.Close) |
                (WebSocketOpcode.Ping, WebSocketOpcode.Ping) |
                (WebSocketOpcode.Pong, WebSocketOpcode.Pong) => true
            case _ => false
        }
    }
}

/**
 * 区分 WebSocket 帧、会话状态、握手或传输错误。
 */
public enum WebSocketErrorCode <: Equatable<WebSocketErrorCode> {
    /**
     * 本地帧超限或违反角色对应的关闭规则。
     */
    | InvalidFrame
    /**
     * 分帧、掩码方向、顺序或长度编码错误。
     */
    | ProtocolViolation
    /**
     * 单帧或完整消息超过配置的字节上限。
     */
    | MessageTooLarge
    /**
     * 文本消息或关闭原因不是有效 UTF-8。
     */
    | InvalidPayload
    /**
     * 会话已经终止或发送关闭帧后不能再接受该帧。
     */
    | Closed
    /**
     * 调用已取消或绝对期限到达。
     */
    | ContextStopped
    /**
     * 同方向唯一的等待位置已占用，会话仍可继续使用。
     */
    | CapacityExceeded
    /**
     * 传输失败、未收到关闭帧即结束或读写进度无效。
     */
    | TransportFailure
    /**
     * 缺少所需密码服务或提供方操作失败。
     */
    | CryptoFailure
    /**
     * 握手或协议切换未通过验证。
     */
    | HandshakeFailed

    /**
     * 比较 WebSocket 失败类别。
     * @param other 另一错误码。
     * @return 两者表示相同错误类别时为真。
     */
    public operator func ==(other: WebSocketErrorCode): Bool {
        match ((this, other)) {
            case (WebSocketErrorCode.InvalidFrame, WebSocketErrorCode.InvalidFrame) |
                (WebSocketErrorCode.ProtocolViolation, WebSocketErrorCode.ProtocolViolation) |
                (WebSocketErrorCode.MessageTooLarge, WebSocketErrorCode.MessageTooLarge) |
                (WebSocketErrorCode.InvalidPayload, WebSocketErrorCode.InvalidPayload) |
                (WebSocketErrorCode.Closed, WebSocketErrorCode.Closed) |
                (WebSocketErrorCode.ContextStopped, WebSocketErrorCode.ContextStopped) |
                (WebSocketErrorCode.CapacityExceeded, WebSocketErrorCode.CapacityExceeded) |
                (WebSocketErrorCode.TransportFailure, WebSocketErrorCode.TransportFailure) |
                (WebSocketErrorCode.CryptoFailure, WebSocketErrorCode.CryptoFailure) |
                (WebSocketErrorCode.HandshakeFailed, WebSocketErrorCode.HandshakeFailed) => true
            case _ => false
        }
    }
}

/**
 * 带关闭状态和可选原始异常的 WebSocket 失败诊断。
 */
public class WebSocketException <: Exception {
    /**
     * 记录WebSocket 失败类别。
     * @return WebSocket 失败类别。
     */
    public let code: WebSocketErrorCode
    /**
     * 记录适用的 RFC 关闭状态码，无对应状态时为 None。
     * @return 适用的 RFC 关闭状态码，无对应状态时为 None。
     */
    public let closeCode: ?UInt16
    /**
     * 记录关联的底层异常，未保留时为 None。
     * @return 关联的底层异常，未保留时为 None。
     */
    public let cause: ?Exception

    /**
     * 构造结构化会话错误。
     * @param code 失败类别。
     * @param message 诊断说明。
     * @param closeCode 可选的关闭状态码，默认无。
     * @param cause 可选的原始异常，默认无。
     */
    public init(code: WebSocketErrorCode, message: String,
        closeCode!: ?UInt16 = None<UInt16>, cause!: ?Exception = None<Exception>) {
        super(message)
        this.code = code
        this.closeCode = closeCode
        this.cause = cause
    }

    /**
     * 提供异常显示名称。
     * @return WebSocket 异常类名。
     */
    protected override func getClassName(): String { "WebSocketException" }
}

/**
 * 显式提供安全随机字节和握手摘要；随机输出须为指定字节数，摘要使用 SHA-1 的标准 Base64 表示。
 */
public interface WebSocketCrypto <: SecureRandom & Sha1Base64Digest {}

/**
 * 限制单帧、完整消息、掩码暂存和关闭等待。
 */
public class WebSocketLimits {
    /**
     * 记录单帧允许的最大载荷字节数。
     * @return 单帧允许的最大载荷字节数。
     */
    public let maximumFrameBytes: Int64
    /**
     * 记录包括所有分片的消息净字节上限。
     * @return 包括所有分片的消息净字节上限。
     */
    public let maximumMessageBytes: Int64
    /**
     * 记录处理传输及掩码时的缓冲区字节数。
     * @return 处理传输及掩码时的缓冲区字节数。
     */
    public let ioBufferBytes: Int64
    /**
     * 记录等待关闭握手的最长时长。
     * @return 等待关闭握手的最长时长。
     */
    public let closeTimeout: Duration

    /**
     * 配置一次会话的资源边界。
     * @param maximumFrameBytes 单帧净字节数，默认 16 MiB。
     * @param maximumMessageBytes 完整消息字节数，默认 64 MiB。
     * @param ioBufferBytes 缓冲区字节数，默认 16 KiB，最多 1 MiB。
     * @param closeTimeout 关闭时限，默认 5 秒。
     * @throws IllegalArgumentException 任一限制非正、帧上限超过消息上限或缓冲区超过 1 MiB。
     */
    public init(maximumFrameBytes!: Int64 = 16 * 1024 * 1024,
        maximumMessageBytes!: Int64 = 64 * 1024 * 1024,
        ioBufferBytes!: Int64 = 16 * 1024, closeTimeout!: Duration = Duration.second * 5) {
        if (maximumFrameBytes <= 0 || maximumMessageBytes <= 0 || ioBufferBytes <= 0 ||
            ioBufferBytes > 1024 * 1024 || closeTimeout <= Duration.Zero) {
            throw IllegalArgumentException("WebSocket limits are invalid")
        }
        if (maximumFrameBytes > maximumMessageBytes) {
            throw IllegalArgumentException("WebSocket frame bound cannot exceed the message bound")
        }
        this.maximumFrameBytes = maximumFrameBytes
        this.maximumMessageBytes = maximumMessageBytes
        this.ioBufferBytes = ioBufferBytes
        this.closeTimeout = closeTimeout
    }
}

/**
 * 不可变的单帧快照；控制帧必须为最终分片且载荷不超过 125 字节。
 */
public class WebSocketFrame {
    /**
     * 记录该帧的数据或控制类型。
     * @return 该帧的数据或控制类型。
     */
    public let opcode: WebSocketOpcode
    /**
     * 记录是否为消息的最终分片。
     * @return 是否为消息的最终分片。
     */
    public let finalFragment: Bool
    private let ownedPayload: Array<Byte>

    /**
     * 读取帧载荷的独立数组副本。
     * @return 帧载荷的独立数组副本。
     */
    public prop payload: Array<Byte> {
        get() { ownedPayload.clone() }
    }

    internal prop wirePayload: Array<Byte> {
        get() { ownedPayload }
    }

    /**
     * 验证本地控制帧并复制载荷。
     * @param opcode 帧类型。
     * @param payload 有效载荷，默认空数组。
     * @param finalFragment 是否设置 FIN，默认为真。
     * @throws IllegalArgumentException 控制帧分片、载荷过大或关闭帧状态或原因非法。
     */
    public init(opcode: WebSocketOpcode, payload!: Array<Byte> = [],
        finalFragment!: Bool = true) {
        validateLocalFrame(opcode, payload, finalFragment)
        this.opcode = opcode
        this.finalFragment = finalFragment
        ownedPayload = payload.clone()
    }

    /*
     * Wire construction differs from the public constructor only by skipping
     * local validation; the compiler cannot tell the two apart by arity, so
     * this path takes the payload as a `ByteView` instead.
     */
    private init(wireOpcode: WebSocketOpcode, wirePayload: ByteView, wireFinal: Bool) {
        this.opcode = wireOpcode
        this.finalFragment = wireFinal
        ownedPayload = wirePayload.toArray()
    }

    internal static func fromWire(opcode: WebSocketOpcode, payload: Array<Byte>,
        finalFragment: Bool): WebSocketFrame {
        WebSocketFrame(opcode, ByteView(payload), finalFragment)
    }
}

/*
 * One upgraded WebSocket session over a duplex the caller has already handed
 * over. The session owns the duplex and terminates it exactly once.
 */
private enum WsPeerClose {
    | NotClaimed
    | Retiring(Thread)
    | Finished(Option<() -> Unit>)
}

/**
 * 拥有升级传输的 WebSocket 会话，按帧收发并跨分片校验消息；同一方向至多容纳一个等待者。
 */
public class WebSocketSession <: DirectResource {
    /**
     * 记录决定掩码方向的本端角色。
     * @return 决定掩码方向的本端角色。
     */
    public let role: WebSocketRole
    /**
     * 记录握手选定的子协议，未协商时为 None。
     * @return 握手选定的子协议，未协商时为 None。
     */
    public let subProtocol: ?String
    /**
     * 记录本会话的帧、消息和关闭限制。
     * @return 本会话的帧、消息和关闭限制。
     */
    public let limits: WebSocketLimits

    private let duplex: HttpDuplex
    private let crypto: ?WebSocketCrypto
    private let reader: DirectReader
    private let writer: DirectWriter
    private let clockValue: Clock
    private let gate = Mutex()
    private var changed: Condition
    private var readerActive = false
    private var writerActive = false
    private var readerWaiting = false
    private var writerWaiting = false
    private var terminal = false
    private var closeSent = false
    private var peerClose = WsPeerClose.NotClaimed

    private var inboundFragment: ?WebSocketOpcode = None<WebSocketOpcode>
    private var inboundMessageBytes: Int64 = 0
    private let inboundUtf8 = WebSocketUtf8Validator()
    private var outboundFragment: ?WebSocketOpcode = None<WebSocketOpcode>
    private var outboundMessageBytes: Int64 = 0
    private let outboundUtf8 = WebSocketUtf8Validator()

    /*
     * Takes exclusive ownership of `duplex`. `prefix` is bytes already read
     * after the handshake head; they are delivered before any later transport
     * read, exactly once.
     */
    internal init(duplex: HttpDuplex, role: WebSocketRole, crypto: ?WebSocketCrypto,
        prefix!: ByteView = ByteView.empty, subProtocol!: ?String = None<String>,
        limits!: WebSocketLimits = WebSocketLimits()) {
        if (let Some(value) <- subProtocol) { validateWebSocketSubProtocol(value) }
        this.duplex = duplex
        this.role = role
        this.crypto = crypto
        this.subProtocol = subProtocol
        this.limits = limits
        this.clockValue = duplex.clock
        /*
         * `Mutex.condition()` requires the calling thread to hold the lock, so
         * the condition is created under `synchronized` rather than in the
         * field initializer.
         */
        this.changed = synchronized(gate) { gate.condition() }
        this.reader = if (prefix.size == 0) {
            duplex.reader
        } else {
            UpgradedPrefixedReader(prefix.toArray(), duplex.reader, duplex.resource)
        }
        this.writer = duplex.writer
    }

    /**
     * 读取底层传输判断期限的时钟。
     * @return 底层传输判断期限的时钟。
     */
    public prop clock: Clock {
        get() { clockValue }
    }

    /**
     * 按调用方绝对预算发送一帧；开始 I/O 前校验失败不提交分片状态，开始后写入失败则终止会话。
     * @param frame 符合角色和分片顺序的待发送帧。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws WebSocketException 帧非法、同向等待已满、会话关闭、停止或传输失败。
     */
    public func send(frame: WebSocketFrame, options!: IOOptions = IOOptions()): Unit {
        checkStopped(options)
        acquireSlot(options, reader: false)
        let outboundState = outboundUtf8.snapshot()
        var startedIo = false
        try {
            requireWritable(frame.opcode)
            validateOutbound(frame)
            startedIo = true
            writeWireFrame(frame.opcode, frame.finalFragment, frame.wirePayload, options)
            commitOutbound(frame)
            if (isCloseOpcode(frame.opcode)) {
                synchronized(gate) {
                    closeSent = true
                    changed.notifyAll()
                }
            }
        } catch (error: WebSocketException) {
            if (!startedIo) { outboundUtf8.restore(outboundState) }
            if (startedIo) { failClosed() }
            throw error
        } catch (error: Exception) {
            if (!startedIo) { outboundUtf8.restore(outboundState) }
            if (startedIo) { failClosed() }
            throw wrapOperationFailure(error)
        } finally {
            releaseSlot(reader: false)
        }
    }

    /**
     * 接收一个完整帧，不合并消息分片。返回 Ping 前先回复同载荷 Pong，收到 Close 时限时回复并终止传输。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @return 包含独立载荷的下一帧。
     * @throws WebSocketException 掩码、顺序、UTF-8 或长度非法，等待已满、操作停止或传输失败。
     */
    public func receive(options!: IOOptions = IOOptions()): WebSocketFrame {
        checkStopped(options)
        acquireSlot(options, reader: true)
        var startedIo = false
        try {
            startedIo = true
            let frame = readWireFrame(options)
            validateInbound(frame)
            if (isPingOpcode(frame.opcode)) {
                let remaining = frame.wirePayload
                try {
                    sendControl(WebSocketOpcode.Pong, remaining, bounded(options))
                } catch (error: Exception) {
                    failClosed()
                    throw error
                }
            } else if (isCloseOpcode(frame.opcode)) {
                let deadline = bounded(options)
                try {
                    sendCloseIfNeeded(closeReplyPayload(role, frame.wirePayload), deadline)
                } catch (error: Exception) {
                    failClosed()
                    throw error
                }
                completeGracefully(deadline, peer: true)
            }
            frame
        } catch (error: WebSocketException) {
            if (startedIo && protocolClose(error).isSome()) {
                terminateProtocol(protocolClose(error).getOrThrow(), options)
            } else if (startedIo && !isClosed()) {
                failClosed()
            }
            throw error
        } catch (error: Exception) {
            if (startedIo) { failClosed() }
            throw wrapOperationFailure(error)
        } finally {
            releaseSlot(reader: true)
        }
    }

    /**
     * 发送关闭帧并等待对端关闭，随后终止传输；取配置关闭时长和调用方期限中更早者。
     * @param code 默认 1000，服务端不得发送 1010。
     * @param reason 默认空串，最多 123 个 UTF-8 字节。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalArgumentException 状态码非法、角色不允许或原因超长。
     * @throws WebSocketException 握手被停止或传输失败。
     */
    public func closeHandshake(code!: UInt16 = 1000u16, reason!: String = "",
        options!: IOOptions = IOOptions()): Unit {
        checkStopped(options)
        if (isServerRole(role) && code == 1010u16) {
            throw IllegalArgumentException("WebSocket servers cannot send close status 1010")
        }
        let payload = encodeClose(code, reason)
        let deadline = bounded(options)
        sendCloseIfNeeded(payload, deadline)
        while (true) {
            if (joinPeerClose(deadline)) { return }
            try {
                let _ = receive(options: deadline)
            } catch (error: WebSocketException) {
                // Either claim the abort now or join the owner that already won.
                if (claimTerminal()) { try { duplex.resource.abort() } finally { throw error } }
                if (joinPeerClose(deadline)) { return }
                throw error
            }
        }
    }

    /**
     * 直接终止会话，重复调用无效，不进行关闭握手。
     * @param options 保留资源接口的选项，当前不用于协议等待，默认 IOOptions()。
     */
    public func close(options!: IOOptions = IOOptions()): Unit { failClosed() }

    /**
     * 立即停止使用传输，不发送关闭握手。
     */
    public func abort(): Unit {
        failClosed()
    }

    /**
     * 查看会话是否进入终止状态。
     * @return 已进入终止状态时为真。
     */
    public func isClosed(): Bool { synchronized(gate) { terminal } }

    /* ---- admission ---- */

    private func acquireSlot(options: IOOptions, reader!: Bool): Unit {
        synchronized(gate) {
            checkStopped(options)
            if (terminal) { throw webSocketClosed() }
            // A waiter owns the next turn even after the active call leaves.
            let reserved = if (reader) { readerWaiting } else { writerWaiting }
            if (reserved) {
                throw WebSocketException(WebSocketErrorCode.CapacityExceeded,
                    "WebSocket same-direction admission capacity is exhausted")
            }
            let active = if (reader) { readerActive } else { writerActive }
            if (!active) {
                if (reader) { readerActive = true } else { writerActive = true }
                return
            }
            if (reader) { readerWaiting = true } else { writerWaiting = true }
        }
        try {
            options.withStopNotifications(clockValue, { =>
                synchronized(gate) { changed.notifyAll() }
            }, { =>
                synchronized(gate) {
                    while ((if (reader) { readerActive } else { writerActive }) && !terminal) {
                        checkStopped(options)
                        changed.wait()
                    }
                }
            })
            // The waiting flag keeps this turn reserved until stop registration
            // has detached successfully. A failed detach cannot leak an active slot.
            synchronized(gate) {
                checkStopped(options)
                if (terminal) { throw webSocketClosed() }
                if (reader) { readerActive = true } else { writerActive = true }
            }
        } finally {
            synchronized(gate) {
                if (reader) { readerWaiting = false } else { writerWaiting = false }
                changed.notifyAll()
            }
        }
    }

    private func releaseSlot(reader!: Bool): Unit {
        synchronized(gate) {
            if (reader) { readerActive = false } else { writerActive = false }
            changed.notifyAll()
        }
    }

    private func requireWritable(opcode: WebSocketOpcode): Unit {
        synchronized(gate) {
            if (terminal) { throw webSocketClosed() }
            if (closeSent && !isCloseOpcode(opcode)) {
                throw WebSocketException(WebSocketErrorCode.Closed,
                    "WebSocket cannot send frames after its close frame")
            }
        }
    }

    /* ---- outbound progression ---- */

    private func validateOutbound(frame: WebSocketFrame): Unit {
        if (frame.wirePayload.size > limits.maximumFrameBytes) {
            throw WebSocketException(WebSocketErrorCode.InvalidFrame,
                "WebSocket frame exceeds the configured byte limit")
        }
        if (isCloseOpcode(frame.opcode) && isServerRole(role) &&
            closeCodeOf(frame.wirePayload) == Some(1010u16)) {
            throw WebSocketException(WebSocketErrorCode.InvalidFrame,
                "WebSocket servers cannot send close status 1010")
        }
        validateProgression(frame, outboundFragment, outboundMessageBytes, outboundUtf8)
    }

    private func commitOutbound(frame: WebSocketFrame): Unit {
        let next = nextProgression(frame, outboundFragment, outboundMessageBytes)
        outboundFragment = next[0]
        outboundMessageBytes = next[1]
    }

    private func validateInbound(frame: WebSocketFrame): Unit {
        if (isCloseOpcode(frame.opcode)) {
            validateWireClose(frame.wirePayload)
            if (isClientRole(role) && closeCodeOf(frame.wirePayload) == Some(1010u16)) {
                throw protocolViolation("WebSocket servers cannot send close status 1010")
            }
        }
        validateProgression(frame, inboundFragment, inboundMessageBytes, inboundUtf8)
        let next = nextProgression(frame, inboundFragment, inboundMessageBytes)
        inboundFragment = next[0]
        inboundMessageBytes = next[1]
    }

    private func validateProgression(frame: WebSocketFrame, fragmented: ?WebSocketOpcode,
        messageBytes: Int64, utf8: WebSocketUtf8Validator): Unit {
        if (isControlOpcode(frame.opcode)) { return }
        let payload = frame.wirePayload
        match (frame.opcode) {
            case WebSocketOpcode.Continuation =>
                if (fragmented.isNone()) {
                    throw protocolViolation("WebSocket continuation has no fragmented message")
                }
                requireMessageBound(messageBytes, payload.size)
                if (isTextOpcode(fragmented.getOrThrow())) {
                    utf8.feed(payload, finalChunk: frame.finalFragment)
                }
            case WebSocketOpcode.Text | WebSocketOpcode.Binary =>
                if (fragmented.isSome()) {
                    throw protocolViolation("WebSocket data frame interrupted a fragmented message")
                }
                requireMessageBound(0, payload.size)
                if (isTextOpcode(frame.opcode)) {
                    utf8.reset()
                    utf8.feed(payload, finalChunk: frame.finalFragment)
                }
            case _ => ()
        }
    }

    private func nextProgression(frame: WebSocketFrame, fragmented: ?WebSocketOpcode,
        messageBytes: Int64): (?WebSocketOpcode, Int64) {
        if (isControlOpcode(frame.opcode)) { return (fragmented, messageBytes) }
        match (frame.opcode) {
            case WebSocketOpcode.Continuation =>
                if (frame.finalFragment) {
                    (None<WebSocketOpcode>, 0)
                } else {
                    (fragmented, messageBytes + frame.wirePayload.size)
                }
            case WebSocketOpcode.Text | WebSocketOpcode.Binary =>
                if (frame.finalFragment) {
                    (None<WebSocketOpcode>, 0)
                } else {
                    (Some(frame.opcode), frame.wirePayload.size)
                }
            case _ => (fragmented, messageBytes)
        }
    }

    private func requireMessageBound(current: Int64, added: Int64): Unit {
        if (added > limits.maximumMessageBytes - min(current, limits.maximumMessageBytes)) {
            throw WebSocketException(WebSocketErrorCode.MessageTooLarge,
                "WebSocket message exceeds the configured byte limit", closeCode: Some(1009u16))
        }
    }

    /* ---- wire I/O ---- */

    private func sendControl(opcode: WebSocketOpcode, payload: Array<Byte>,
        options: IOOptions): Unit {
        acquireSlot(options, reader: false)
        var started = false
        try {
            synchronized(gate) { if (terminal) { throw webSocketClosed() } }
            started = true
            writeWireFrame(opcode, true, payload, options)
        } catch (error: Exception) {
            if (started) { failClosed() }
            throw error
        } finally {
            releaseSlot(reader: false)
        }
    }

    private func sendCloseIfNeeded(payload: Array<Byte>, options: IOOptions): Unit {
        if (synchronized(gate) { closeSent }) { return }
        acquireSlot(options, reader: false)
        var started = false
        try {
            if (synchronized(gate) { closeSent }) { return }
            synchronized(gate) { if (terminal) { throw webSocketClosed() } }
            started = true
            writeWireFrame(WebSocketOpcode.Close, true, payload, options)
            synchronized(gate) {
                closeSent = true
                changed.notifyAll()
            }
        } catch (error: Exception) {
            if (started) { failClosed() }
            throw error
        } finally {
            releaseSlot(reader: false)
        }
    }

    private func writeWireFrame(opcode: WebSocketOpcode, finalFragment: Bool,
        payload: Array<Byte>, options: IOOptions): Unit {
        let masked = isClientRole(role)
        let mask = if (masked) {
            try {
                let value = crypto.getOrThrow().randomBytes(WEBSOCKET_MASK_BYTES)
                if (value.size != WEBSOCKET_MASK_BYTES) {
                    throw WebSocketException(WebSocketErrorCode.CryptoFailure,
                        "WebSocket crypto provider returned the wrong mask length")
                }
                value
            } catch (error: WebSocketException) {
                throw error
            } catch (error: Exception) {
                throw WebSocketException(WebSocketErrorCode.CryptoFailure,
                    "WebSocket client mask generation failed", cause: Some(error))
            }
        } else {
            Array<Byte>()
        }
        writeBytes(encodeHeader(opcode, finalFragment, payload.size, mask), options)
        if (!masked) {
            writeBytes(payload, options)
            return
        }
        var offset: Int64 = 0
        while (offset < payload.size) {
            let count = min(limits.ioBufferBytes, payload.size - offset)
            let staging = Array<Byte>(count, repeat: 0u8)
            for (index in 0..count) {
                staging[index] = payload[offset + index] ^ mask[(offset + index) % WEBSOCKET_MASK_BYTES]
            }
            writeBytes(staging, options)
            offset += count
        }
    }

    private func writeBytes(bytes: Array<Byte>, options: IOOptions): Unit {
        var done: Int64 = 0
        let view = ByteView(bytes)
        while (done < view.size) {
            checkStopped(options)
            let piece = view.slice(done, view.size - done)
            let written = try {
                writer.write(piece, options: options)
            } catch (error: IOException) {
                throw transportFailure(error, options)
            }
            if (written <= 0 || written > piece.size) {
                throw WebSocketException(WebSocketErrorCode.TransportFailure,
                    "WebSocket transport returned invalid write progress")
            }
            done += written
        }
    }

    private func readWireFrame(options: IOOptions): WebSocketFrame {
        let first = Array<Byte>(2, repeat: 0u8)
        readExact(first, options)
        if ((first[0] & 0x70u8) != 0u8) {
            throw protocolViolation("WebSocket extensions were not negotiated but RSV is set")
        }
        let finalFragment = (first[0] & 0x80u8) != 0u8
        let opcode = opcodeFromWire(first[0] & 0x0fu8)
        let masked = (first[1] & 0x80u8) != 0u8
        if (masked != isServerRole(role)) {
            throw protocolViolation("WebSocket frame masking does not match the endpoint role")
        }
        let indicator = Int64(first[1] & 0x7fu8)
        let length = readLength(indicator, options)
        if (length > limits.maximumFrameBytes) {
            throw WebSocketException(WebSocketErrorCode.MessageTooLarge,
                "WebSocket frame exceeds the configured byte limit", closeCode: Some(1009u16))
        }
        if (isControlOpcode(opcode) && (!finalFragment || length > WEBSOCKET_CONTROL_BYTES)) {
            throw protocolViolation("WebSocket control frames must be final and at most 125 bytes")
        }
        return readFramePayload(opcode, finalFragment, masked, length, options)
    }

    private func readFramePayload(opcode: WebSocketOpcode, finalFragment: Bool, masked: Bool,
        length: Int64, options: IOOptions): WebSocketFrame {
        let mask = if (masked) {
            let value = Array<Byte>(WEBSOCKET_MASK_BYTES, repeat: 0u8)
            readExact(value, options)
            value
        } else {
            Array<Byte>()
        }
        let payload = Array<Byte>(length, repeat: 0u8)
        readExact(payload, options)
        if (masked) {
            for (index in 0..payload.size) {
                payload[index] = payload[index] ^ mask[index % WEBSOCKET_MASK_BYTES]
            }
        }
        WebSocketFrame.fromWire(opcode, payload, finalFragment)
    }

    private func readLength(indicator: Int64, options: IOOptions): Int64 {
        if (indicator <= WEBSOCKET_CONTROL_BYTES) { return indicator }
        if (indicator == 126) {
            let bytes = Array<Byte>(2, repeat: 0u8)
            readExact(bytes, options)
            let value = Int64(getU16BE(ByteView(bytes), 0))
            if (value < 126) { throw protocolViolation("WebSocket frame length is not canonical") }
            return value
        }
        let bytes = Array<Byte>(8, repeat: 0u8)
        readExact(bytes, options)
        if ((bytes[0] & 0x80u8) != 0u8) {
            throw protocolViolation("WebSocket frame length exceeds 63 bits")
        }
        let value = getU64BE(ByteView(bytes), 0)
        if (value < 65536u64) {
            throw protocolViolation("WebSocket frame length is not canonical")
        }
        if (value > UInt64(limits.maximumFrameBytes)) {
            throw WebSocketException(WebSocketErrorCode.MessageTooLarge,
                "WebSocket frame exceeds the configured byte limit", closeCode: Some(1009u16))
        }
        Int64(value)
    }

    private func readExact(bytes: Array<Byte>, options: IOOptions): Unit {
        var done: Int64 = 0
        while (done < bytes.size) {
            checkStopped(options)
            let target = if (done == 0) { bytes } else { sliceOf(bytes, done) }
            let count = try {
                reader.read(target, options: options)
            } catch (error: IOException) {
                throw transportFailure(error, options)
            }
            if (count < 0 || count > target.size) {
                throw WebSocketException(WebSocketErrorCode.TransportFailure,
                    "WebSocket transport returned invalid read progress")
            }
            if (count == 0) {
                throw WebSocketException(WebSocketErrorCode.TransportFailure,
                    "WebSocket transport ended before a close frame")
            }
            if (done != 0) {
                for (index in 0..count) { bytes[done + index] = target[index] }
            }
            done += count
        }
    }

    /* ---- termination ---- */

    private func terminateProtocol(code: UInt16, options: IOOptions): Unit {
        let deadline = bounded(options)
        try {
            sendCloseIfNeeded(encodeClose(code, ""), deadline)
            completeGracefully(deadline)
        } catch (_: Exception) {
            failClosed()
        }
    }

    /* The terminal admission flag is not evidence that the duplex retired. */
    private func joinPeerClose(options: IOOptions): Bool {
        let initial = synchronized(gate) { peerClose }
        let result = if (let WsPeerClose.Retiring(owner) <- initial) {
            if (owner.id == Thread.currentThread.id) { throw webSocketClosed() }
            options.withStopNotifications(clockValue, { => synchronized(gate) { changed.notifyAll() } }, { =>
                synchronized(gate) {
                    while (let WsPeerClose.Retiring(_) <- peerClose) {
                        checkStopped(options)
                        changed.wait()
                    }
                    peerClose
                }
            })
        } else { initial }
        if (let WsPeerClose.Finished(failure) <- result) {
            if (let Some(raise) <- failure) { raise() }
            return true
        }
        false
    }

    private func finishPeerClose(failure: Option<() -> Unit>): Unit {
        synchronized(gate) {
            peerClose = WsPeerClose.Finished(failure)
            changed.notifyAll()
        }
    }

    private func completeGracefully(options: IOOptions, peer!: Bool = false): Unit {
        if (!claimTerminal(peer: peer)) { throw webSocketClosed() }
        try {
            duplex.resource.close(options: options)
        } catch (cause: Exception) {
            let failure: Exception = if (peer) { wrapOperationFailure(cause) } else { cause }
            try { duplex.resource.abort() } finally {
                if (peer) { finishPeerClose(Some({ => throw failure })) }
                throw failure
            }
        } catch (failure: Error) {
            try { duplex.resource.abort() } finally {
                if (peer) { finishPeerClose(Some({ => throw failure })) }
                throw failure
            }
        }
        if (peer) { finishPeerClose(None) }
    }

    private func claimTerminal(peer!: Bool = false): Bool {
        synchronized(gate) {
            if (terminal) { return false }
            terminal = true
            if (peer) { peerClose = WsPeerClose.Retiring(Thread.currentThread) }
            changed.notifyAll()
            true
        }
    }

    private func failClosed(): Unit {
        if (claimTerminal()) { duplex.resource.abort() }
    }

    private func bounded(options: IOOptions): IOOptions {
        options.withEarlierDeadline(clockValue.now() + limits.closeTimeout)
    }

    private func checkStopped(options: IOOptions): Unit {
        if (httpStopKind(options, clockValue) != 0) {
            throw WebSocketException(WebSocketErrorCode.ContextStopped,
                "WebSocket operation options are cancelled or expired")
        }
    }

    private func transportFailure(error: IOException, options: IOOptions): WebSocketException {
        if (synchronized(gate) { terminal }) { return webSocketClosed(cause: Some(error)) }
        if ((error.kind == IOErrorKind.Cancelled || error.kind == IOErrorKind.TimedOut) &&
            httpStopKind(options, clockValue) != 0) {
            return WebSocketException(WebSocketErrorCode.ContextStopped,
                "WebSocket operation context stopped during transport I/O", cause: Some(error))
        }
        WebSocketException(WebSocketErrorCode.TransportFailure,
            "WebSocket transport operation failed", cause: Some(error))
    }

    private func wrapOperationFailure(error: Exception): WebSocketException {
        WebSocketException(WebSocketErrorCode.TransportFailure,
            "WebSocket operation failed", cause: Some(error))
    }
}

/* ---- handshake ---- */

/**
 * 调用方可指定的握手目标、子协议提议和额外字段。
 */
public class WebSocketHandshakeRequest {
    /**
     * 记录建立握手的 HTTP 或 HTTPS 源站。
     * @return 建立握手的 HTTP 或 HTTPS 源站。
     */
    public let origin: HttpOrigin
    internal let authority: String
    internal let offeredProtocols: Array<String>
    /**
     * 读取按提议顺序排列的子协议数组副本。
     * @return 按提议顺序排列的子协议数组副本。
     */
    public prop protocols: Array<String> { get() { offeredProtocols.clone() } }
    /**
     * 记录不含协议托管项的附加请求字段。
     * @return 不含协议托管项的附加请求字段。
     */
    public let headers: HttpHeaders

    /**
     * 按 HTTP 源站的 authority 构造握手并复制子协议列表。
     * @param origin 用于握手的目标。
     * @param protocols 最多 32 个互异的 1 至 256 字节令牌，默认空。
     * @param headers 不得指定 Host、Connection、Upgrade、长度、传输编码或 Sec-WebSocket 系列字段，默认空。
     * @throws IllegalArgumentException 子协议重复、超限、无效或字段由握手管理。
     */
    public init(origin: HttpOrigin, protocols!: Array<String> = Array<String>(),
        headers!: HttpHeaders = HttpHeaders()) {
        this(origin, origin.authority, protocols, headers)
    }

    /**
     * 保留 WebSocket URL 的规范化 authority 与显式端口，复制子协议列表。
     * @param url 已解析的 WebSocket 地址。
     * @param protocols 最多 32 个互异的 1 至 256 字节令牌，默认空。
     * @param headers 非握手托管的附加字段，默认空。
     * @throws IllegalArgumentException 子协议重复、超限、无效或提供了托管字段。
     */
    public init(url: WebSocketUrl, protocols!: Array<String> = Array<String>(),
        headers!: HttpHeaders = HttpHeaders()) {
        this(url.origin, url.authority, protocols, headers)
    }

    private init(origin: HttpOrigin, authority: String, protocols: Array<String>, headers: HttpHeaders) {
        if (protocols.size > 32) { throw IllegalArgumentException("too many WebSocket subprotocols") }
        let offered = protocols.clone()
        for (index in 0..offered.size) {
            validateWebSocketSubProtocol(offered[index])
            for (previous in 0..index) {
                if (offered[previous] == offered[index]) {
                    throw IllegalArgumentException("duplicate WebSocket subprotocol")
                }
            }
        }
        for (entry in headers.entries) {
            let name = entry.name.toAsciiLower()
            if (name == "connection" || name == "upgrade" || name == "host" ||
                name == "content-length" || name == "transfer-encoding" ||
                name.startsWith("sec-websocket-")) {
                throw IllegalArgumentException("WebSocket handshake header is managed by the client")
            }
        }
        this.origin = origin
        this.authority = authority
        this.offeredProtocols = offered
        this.headers = headers
    }
}

/**
 * 按 URL 和代理规则建立传输并完成客户端握手。
 * @param route 提供明文或安全装配的 HTTP 路由。
 * @param url 绝对 WebSocket 地址。
 * @param crypto 提供握手随机数、摘要及帧掩码的服务。
 * @param protocols 按优先顺序提议的子协议，默认空。
 * @param headers 附加请求字段，默认为空。
 * @param limits 会话限制，默认 WebSocketLimits()。
 * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
 * @return 握手成功后由调用方关闭的会话。
 * @throws IllegalArgumentException 子协议或附加字段非法。
 * @throws HttpAssemblyException 路径不可用。
 * @throws WebSocketException 握手、密码服务或传输失败。
 * @throws IOException 装配被停止或失败。
 */
public func connectWebSocket(route: HttpRoute, url: WebSocketUrl, crypto: WebSocketCrypto,
    protocols!: Array<String> = [], headers!: HttpHeaders = HttpHeaders(),
    limits!: WebSocketLimits = WebSocketLimits(), options!: IOOptions = IOOptions()): WebSocketSession {
    let request = WebSocketHandshakeRequest(url, protocols: protocols, headers: headers)
    options.checkActive(route.clock)
    if (route.selection(url.origin) == HttpRouteSelection.Refused) { route.refuse(url.origin) }
    let forwarding = route.planProxy(url.origin)
    if (forwarding.isSome()) { options.checkActive(route.clock) }
    connectWebSocketRequest(route.assembleForRequest(url.origin, options, forwarding), request,
        crypto, limits, options, forwarding)
}

/**
 * 在提供的传输上握手。成功时会话接管传输并在读取前只交付一次预读字节；拒绝时中止传输，不向调用方保留连接。
 * @param duplex 交由握手接管的双向传输。
 * @param request 握手目标、子协议和附加字段。
 * @param crypto 提供随机掩码和握手摘要的服务。
 * @param limits 默认 WebSocketLimits()。
 * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
 * @return 升级后的客户端会话，须由调用方关闭。
 * @throws WebSocketException 升级被拒报 HandshakeFailed，密码服务或传输错误也会失败。
 */
public func connectWebSocket(duplex: HttpDuplex, request: WebSocketHandshakeRequest,
    crypto: WebSocketCrypto, limits!: WebSocketLimits = WebSocketLimits(),
    options!: IOOptions = IOOptions()): WebSocketSession {
    connectWebSocketRequest(duplex, request, crypto, limits, options, None)
}

private func connectWebSocketRequest(duplex: HttpDuplex, request: WebSocketHandshakeRequest,
    crypto: WebSocketCrypto, limits: WebSocketLimits, options: IOOptions, forwarding: ?Http1ProxyRequest): WebSocketSession {
    // Ownership transfers on entry, including local key/head construction failure.
    var committed = false
    try {
        options.checkActive(duplex.clock)
        let key = webSocketKey(crypto)
        writeAll(duplex.writer, handshakeHead(request, key, forwarding: forwarding).toArray(), options)
        let parser = Http1ResponseHeadParser(HttpMethod("GET"), limits: HttpLimits())
        var responseHead: ?Http1ResponseHead = None<Http1ResponseHead>
        var remainder = Array<Byte>()
        let scratch = Array<Byte>(8192, repeat: 0u8)
        while (responseHead.isNone()) {
            let count = duplex.reader.read(scratch, options: options)
            if (count <= 0 || count > scratch.size) {
                throw WebSocketException(WebSocketErrorCode.TransportFailure,
                    "WebSocket handshake ended before a response head")
            }
            let parsed = parser.feed(sliceBytes(scratch, count))
            if (let Some(value) <- parsed) {
                responseHead = Some(value.head)
                remainder = value.remaining
            }
        }
        let head = responseHead.getOrThrow()
        if (head.status != 101) {
            throw WebSocketException(WebSocketErrorCode.HandshakeFailed,
                "WebSocket handshake was refused with status ${head.status}")
        }
        let switched = upgradeProtocolOf(head.headers)
        if (switched.isNone() || !asciiCaseEquals(switched.getOrThrow(), "websocket")) {
            throw WebSocketException(WebSocketErrorCode.HandshakeFailed, "peer did not switch to WebSocket")
        }
        if (head.headers.getAll("sec-websocket-extensions").size != 0) {
            throw WebSocketException(WebSocketErrorCode.HandshakeFailed,
                "WebSocket extensions are unsupported")
        }
        let accepts = head.headers.getAll("sec-websocket-accept")
        if (accepts.size != 1 || accepts[0] != webSocketAcceptKey(key, crypto)) {
            throw WebSocketException(WebSocketErrorCode.HandshakeFailed,
                "WebSocket accept key does not match")
        }
        let subProtocol = selectedWebSocketProtocol(request.offeredProtocols, head.headers.getAll("sec-websocket-protocol"))
        let session = WebSocketSession(duplex, WebSocketRole.Client, Some(crypto), prefix: ByteView(remainder),
            subProtocol: subProtocol, limits: limits)
        committed = true
        session
    } finally {
        if (!committed) {
            try {
                duplex.resource.abort()
            } catch (_: Exception) {
                ()
            }
        }
    }
}

func selectedWebSocketProtocol(offered: Array<String>, selections: Array<String>): ?String {
    if (selections.isEmpty()) { return None<String> }
    if (selections.size != 1) {
        throw WebSocketException(WebSocketErrorCode.HandshakeFailed, "multiple WebSocket subprotocol selections")
    }
    for (protocol in offered) {
        if (protocol == selections[0]) { return Some(protocol) }
    }
    throw WebSocketException(WebSocketErrorCode.HandshakeFailed, "server selected an unoffered WebSocket subprotocol")
}

// Called only for a nonempty, validated offer.
func webSocketProtocolOffer(protocols: Array<String>): String {
    let result = StringBuilder()
    result.append(protocols[0])
    for (index in 1..protocols.size) { result.append(", "); result.append(protocols[index]) }
    result.toString()
}

/**
 * 服务端在一笔 HTTP/1.1 交换中作出的 WebSocket 升级决定。
 */
public enum Http1WebSocketResult {
    /**
     * 已完成 101 交接，由调用方负责关闭会话。
     */
    | Connected(WebSocketSession)
    /**
     * 已用最终 HTTP 状态拒绝，未切换协议。
     */
    | Rejected
}

/* The decision the claimed transaction made, retained for the session it opened. */
private class WebSocketClaim {
    var selected: ?String = None<String>
}

/*
 * Test-only observation point between the written `101` and session
 * construction, the one window where a failure cannot undo the switch.
 */
@When[test]
internal var webSocketAfterSwitchForTest: ?() -> Nothing = None<() -> Nothing>

@When[test]
private func observeWebSocketSwitchForTest(): Unit {
    if (let Some(raise) <- webSocketAfterSwitchForTest) { raise() }
}

@When[!test]
private func observeWebSocketSwitchForTest(): Unit { () }

/**
 * 先按身份领取当前请求，再进行摘要和协议检查；过期或外来请求不触发密码服务或响应。按大小写无关的升级令牌选择 websocket。子协议重复或格式错误、扩展格式错误回 400，版本不符回 426，合法扩展也不启用。写出 101 后构造失败则中止传输。
 * @param connection 接收请求的服务端连接。
 * @param request 已由调用方检查来源和认证的当前请求。
 * @param crypto 握手摘要提供方。
 * @param subProtocol 须从客户端提议中选择，默认不选择。
 * @param limits 会话限制，默认 WebSocketLimits()。
 * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
 * @return 持有传输的会话或已作 HTTP 拒绝的结果。
 * @throws IllegalArgumentException 选择了未提议的子协议。
 * @throws IllegalStateException 请求不是当前待应答请求。
 * @throws WebSocketException 握手处理或密码服务失败。
 * @throws IOException 写入或等待失败。
 */
public func acceptWebSocket(connection: Http1ServerConnection, request: Http1ServerRequest,
    crypto: WebSocketCrypto, subProtocol!: ?String = None<String>,
    limits!: WebSocketLimits = WebSocketLimits(),
    options!: IOOptions = IOOptions()): Http1WebSocketResult {
    let head = request.head
    let claim = WebSocketClaim()
    /*
     * `negotiateUpgrade` proves this head is still the pending request before
     * invoking the decision, so no entropy, digest or grammar check can run
     * for someone else's request.
     */
    match (connection.negotiateUpgrade(head, { =>
        let plan = planWebSocketOffer(head, crypto, subProtocol)
        match (plan) {
            case WebSocketOfferPlan.Accept(fields, selected) =>
                claim.selected = selected
                Http1HandshakeDecision.Switch(WEBSOCKET_PROTOCOL_TOKEN, fields)
            case WebSocketOfferPlan.Refuse(status, reason, headers, advertised) =>
                Http1HandshakeDecision.Refuse(status, reason, headers, advertised)
        }
    }, options: options)) {
        case Http1HandshakeResult.Refused => Http1WebSocketResult.Rejected
        case Http1HandshakeResult.Switched(upgraded) =>
            /*
             * The duplex already belongs to this call. A construction failure
             * here cannot undo the written 101, so the only correct action is
             * to retire that duplex and report the failure.
             */
            try {
                observeWebSocketSwitchForTest()
                Http1WebSocketResult.Connected(WebSocketSession(
                    HttpDuplex(upgraded.reader, upgraded.writer, upgraded),
                    WebSocketRole.Server, None, subProtocol: claim.selected, limits: limits))
            } catch (error: Exception) {
                try { upgraded.abort() } catch (_: Exception) {}
                  catch (_: Error) {}
                throw error
            } catch (error: Error) {
                try { upgraded.abort() } catch (_: Exception) {}
                  catch (_: Error) {}
                throw error
            }
    }
}

/* A decided offer: switch with these 101 fields, or refuse with an HTTP answer. */
private enum WebSocketOfferPlan {
    | Accept(String, ?String)
    | Refuse(UInt16, String, HttpHeaders, ?String)
}

/*
 * The complete offer grammar, evaluated inside the claimed transaction and
 * before any response byte. A malformed peer field is an ordinary HTTP refusal
 * (`400`, or `426` for a version this server does not speak); only a local
 * selection the client did not offer throws.
 */
private func planWebSocketOffer(head: Http1RequestHead, crypto: WebSocketCrypto,
    subProtocol: ?String): WebSocketOfferPlan {
    /*
     * RFC 6455 4.2.1 opens with "GET": `isUpgradeHead` is about the Upgrade
     * field itself and accepts any non-CONNECT method, so the method, version
     * and bodylessness are checked here rather than assumed. The method is
     * case-sensitive, so a lowercase `get` is refused.
     */
    if (head.method.value != "GET" || head.version != HttpVersion.Http11 ||
        !isWebSocketUpgradeOffer(head.headers)) {
        return WebSocketOfferPlan.Refuse(400, "Bad Request", HttpHeaders(), None<String>)
    }
    if (head.framing != Http1BodyFraming.Empty) {
        return WebSocketOfferPlan.Refuse(400, "Bad Request", HttpHeaders(), None<String>)
    }
    let versions = head.headers.getAll("sec-websocket-version")
    if (versions.size != 1 || versions[0] != "13") {
        return WebSocketOfferPlan.Refuse(426, "Upgrade Required",
            HttpHeaders.builder().add("Sec-WebSocket-Version", "13").build(),
            Some(WEBSOCKET_PROTOCOL_TOKEN))
    }
    let keys = head.headers.getAll("sec-websocket-key")
    if (keys.size != 1 || !validClientKey(keys[0])) {
        return WebSocketOfferPlan.Refuse(400, "Bad Request", HttpHeaders(), None<String>)
    }
    /* A malformed extension offer is refused; a valid one is left unselected. */
    if (!validWebSocketExtensionOffer(head.headers)) {
        return WebSocketOfferPlan.Refuse(400, "Bad Request", HttpHeaders(), None<String>)
    }
    let offer = match (offeredWebSocketProtocols(head.headers)) {
        case WebSocketProtocolOffer.Offered(values) => values
        case WebSocketProtocolOffer.Malformed =>
            return WebSocketOfferPlan.Refuse(400, "Bad Request", HttpHeaders(), None<String>)
    }
    if (let Some(name) <- subProtocol) {
        validateWebSocketSubProtocol(name)
        if (!offer.contains(name)) {
            throw IllegalArgumentException("the selected WebSocket subprotocol was not offered")
        }
    }
    /*
     * The digest runs here, under the claim and before the head is written, so
     * a failing crypto provider refuses instead of producing a broken 101.
     */
    let accept = webSocketAcceptKey(keys[0], crypto)
    var fields = "Sec-WebSocket-Accept: ${accept}\r\n"
    if (let Some(name) <- subProtocol) { fields += "Sec-WebSocket-Protocol: ${name}\r\n" }
    WebSocketOfferPlan.Accept(fields, subProtocol)
}

/*
 * True when the request offers the `websocket` protocol as a case-insensitive
 * `Upgrade` token and `Connection` lists `upgrade` (RFC 6455 §4.2.1). Every
 * nonempty member of every `Upgrade` field must satisfy the protocol grammar:
 * `websocket, bad name` is a malformed offer, not a WebSocket handshake, so it
 * is refused rather than switched on its first valid member.
 */
private func isWebSocketUpgradeOffer(headers: HttpHeaders): Bool {
    /*
     * `Connection` is a `#token` list too: every nonempty option must be a
     * token, so `Connection: Upgrade, bad name` is a malformed request rather
     * than a handshake. Empty members are the list rule's own allowance, and a
     * member match is case-insensitive (`Upgrade`/`upgrade`/`UpGrAdE`).
     */
    var hasUpgradeOption = false
    for (field in headers.getAll("connection")) {
        for (option in field.split(",")) {
            let token = option.trimAscii()
            if (token.isEmpty()) { continue }
            if (!isHttpToken(token)) { return false }
            if (asciiCaseEquals(token, "upgrade")) { hasUpgradeOption = true }
        }
    }
    if (!hasUpgradeOption) { return false }
    /* A malformed member anywhere in the offer is a refusal, not a switch. */
    let members = try {
        upgradeOffers(headers)
    } catch (_: HttpAssemblyException) {
        return false
    }
    var selected = false
    for (member in members) {
        if (asciiCaseEquals(member, WEBSOCKET_PROTOCOL_TOKEN)) { selected = true }
    }
    selected
}

/* True when every byte is an RFC 7230 token byte and the text is nonempty. */
private func isHttpToken(value: String): Bool {
    if (value.isEmpty()) { return false }
    for (byte in value.toArray()) {
        if (!isHttpTokenByte(byte)) { return false }
    }
    true
}

/* A parsed subprotocol offer: usable values, or a malformed peer field. */
private enum WebSocketProtocolOffer {
    | Offered(Array<String>)
    | Malformed
}

/* The client's comma-separated `Sec-WebSocket-Protocol` offer, validated as tokens. */
private func offeredWebSocketProtocols(headers: HttpHeaders): WebSocketProtocolOffer {
    let fields = headers.getAll("sec-websocket-protocol")
    if (fields.size == 0) { return WebSocketProtocolOffer.Offered(Array<String>()) }
    let result = ArrayList<String>()
    for (value in fields) {
        var start: Int64 = 0
        while (start <= value.size) {
            var end = start
            while (end < value.size && value[end] != 0x2C) { end++ }
            var left = start
            while (left < end && (value[left] == 0x20 || value[left] == 0x09)) { left++ }
            var right = end
            while (right > left && (value[right - 1] == 0x20 || value[right - 1] == 0x09)) { right-- }
            /* An empty element, a non-token element or a repeat is a malformed
             * offer: the client must offer distinct protocol tokens. */
            if (right == left) { return WebSocketProtocolOffer.Malformed }
            let token = value[left..right]
            if (!isWebSocketSubProtocolToken(token)) { return WebSocketProtocolOffer.Malformed }
            var repeated = false
            for (previous in result) { if (previous == token) { repeated = true } }
            if (repeated) { return WebSocketProtocolOffer.Malformed }
            result.add(token)
            if (result.size > WEBSOCKET_MAX_SUBPROTOCOLS) {
                return WebSocketProtocolOffer.Malformed
            }
            if (end == value.size) { break }
            start = end + 1
        }
    }
    WebSocketProtocolOffer.Offered(result.toArray())
}

/* Builds the GET request head for one handshake. */
internal func handshakeHead(request: WebSocketHandshakeRequest, key: String, forwarding!: ?Http1ProxyRequest = None): String {
    let builder = StringBuilder()
    let authority = request.authority
    builder.append("GET ")
    let absolute = if (let Some(proxy) <- forwarding) { proxy.absoluteForm } else { false }
    appendHttp1RequestTarget(builder, request.origin, authority, absolute)
    builder.append(" HTTP/1.1\r\nHost: ${authority}\r\n")
    builder.append("Upgrade: websocket\r\n")
    builder.append("Connection: Upgrade\r\n")
    builder.append("Sec-WebSocket-Key: ${key}\r\n")
    builder.append("Sec-WebSocket-Version: 13\r\n")
    if (request.offeredProtocols.size > 0) {
        builder.append("Sec-WebSocket-Protocol: ${webSocketProtocolOffer(request.offeredProtocols)}\r\n")
    }
    for (entry in request.headers.entries) {
        if (http1ProxyOwnedHeader(entry.name)) { continue }
        builder.append("${entry.name}: ${entry.value}\r\n")
    }
    appendHttp1ProxyAuthorization(builder, forwarding)
    builder.append("\r\n")
    builder.toString()
}

/* A fresh canonical Sec-WebSocket-Key from the injected provider. */
internal func webSocketKey(crypto: WebSocketCrypto): String {
    let raw = try {
        crypto.randomBytes(WEBSOCKET_CLIENT_KEY_BYTES)
    } catch (error: Exception) {
        throw WebSocketException(WebSocketErrorCode.CryptoFailure,
            "WebSocket handshake key generation failed", cause: Some(error))
    }
    if (raw.size != WEBSOCKET_CLIENT_KEY_BYTES) {
        throw WebSocketException(WebSocketErrorCode.CryptoFailure,
            "WebSocket crypto provider returned the wrong key length")
    }
    base64Encode(ByteView(raw))
}

/* Sec-WebSocket-Accept: base64(SHA-1(key + GUID)). */
internal func webSocketAcceptKey(key: String, crypto: WebSocketCrypto): String {
    if (!validClientKey(key)) {
        throw IllegalArgumentException("Sec-WebSocket-Key is not canonical base64 for 16 bytes")
    }
    try {
        crypto.sha1Base64("${key}${WEBSOCKET_ACCEPT_GUID}".toArray())
    } catch (error: Exception) {
        throw WebSocketException(WebSocketErrorCode.CryptoFailure,
            "WebSocket accept-key computation failed", cause: Some(error))
    }
}

/* ---- frame helpers ---- */

private func validateLocalFrame(opcode: WebSocketOpcode, payload: Array<Byte>,
    finalFragment: Bool): Unit {
    if (isControlOpcode(opcode) && (!finalFragment || payload.size > WEBSOCKET_CONTROL_BYTES)) {
        throw IllegalArgumentException("WebSocket control frames must be final and at most 125 bytes")
    }
    if (isCloseOpcode(opcode)) {
        try {
            validateWireClose(payload)
        } catch (error: WebSocketException) {
            throw IllegalArgumentException(error.message)
        }
    }
}

private func validateWireClose(payload: Array<Byte>): Unit {
    if (payload.size == 1) { throw protocolViolation("WebSocket close payload cannot contain one byte") }
    if (payload.isEmpty()) { return }
    let code = getU16BE(ByteView(payload), 0)
    if (!validCloseCode(code)) { throw protocolViolation("WebSocket close status code is invalid") }
    let reason = Array<Byte>(payload.size - 2, repeat: 0u8)
    for (index in 0..reason.size) { reason[index] = payload[index + 2] }
    let validator = WebSocketUtf8Validator()
    validator.feed(reason, finalChunk: true)
}

private func closeCodeOf(payload: Array<Byte>): ?UInt16 {
    if (payload.size < 2) { return None<UInt16> }
    Some(getU16BE(ByteView(payload), 0))
}

private func closeReplyPayload(role: WebSocketRole, received: Array<Byte>): Array<Byte> {
    if (isServerRole(role) && closeCodeOf(received) == Some(1010u16)) {
        encodeClose(1000u16, "")
    } else {
        received
    }
}

private func encodeClose(code: UInt16, reason: String): Array<Byte> {
    if (!validCloseCode(code)) { throw IllegalArgumentException("WebSocket close status code is invalid") }
    let reasonBytes = reason.toArray()
    if (reasonBytes.size > 123) {
        throw IllegalArgumentException("WebSocket close reason exceeds 123 UTF-8 bytes")
    }
    let output = Array<Byte>(reasonBytes.size + 2, repeat: 0u8)
    putU16BE(output, 0, code)
    for (index in 0..reasonBytes.size) { output[index + 2] = reasonBytes[index] }
    output
}

private func validCloseCode(code: UInt16): Bool {
    match (code) {
        case 1000u16 | 1001u16 | 1002u16 | 1003u16 | 1007u16 | 1008u16 |
            1009u16 | 1010u16 | 1011u16 | 1012u16 | 1013u16 | 1014u16 => true
        case value => value >= 3000u16 && value <= 4999u16
    }
}

internal func validateWebSocketSubProtocol(value: String): Unit {
    if (!isWebSocketSubProtocolToken(value)) {
        throw IllegalArgumentException("WebSocket subprotocol is not a bounded HTTP token")
    }
}

/* One subprotocol token: the same grammar and bound the client entry applies. */
private func isWebSocketSubProtocolToken(value: String): Bool {
    let bytes = value.toArray()
    if (bytes.isEmpty() || bytes.size > 256) { return false }
    for (byte in bytes) {
        if (!isHttpTokenByte(byte)) { return false }
    }
    true
}

/*
 * True when every `Sec-WebSocket-Extensions` offer is syntactically valid.
 *
 * No extension is negotiated, but RFC 6455 §9.1 still describes a grammar for
 * the offer, and a server that cannot parse a field has not understood the
 * handshake: `permessage-deflate; =x` must be refused rather than switched.
 * The grammar is extension-list = 1#extension,
 * extension = extension-token *( ";" extension-param ),
 * extension-param = token [ "=" (token | quoted-string) ].
 */
private func validWebSocketExtensionOffer(headers: HttpHeaders): Bool {
    let fields = headers.getAll("sec-websocket-extensions")
    if (fields.size == 0) { return true }
    /*
     * The offer is one list spread over the fields, exactly as the combined
     * `A: ,` + `A: permessage-deflate` is `, , permessage-deflate`: the member
     * count and the empty-member allowance are global, never per field.
     */
    var sawMember = false
    for (field in fields) {
        if (!validExtensionList(field)) { return false }
        if (extensionListHasMember(field)) { sawMember = true }
    }
    sawMember
}

private func validExtensionList(value: String): Bool {
    var cursor: Int64 = 0
    while (true) {
        cursor = skipExtensionOws(value, cursor)
        if (cursor == value.size) { break }
        /* The `1#extension` list rule permits empty members around a real one,
         * so a bare comma is skipped; whether the whole offer has a member is
         * decided across every field by the caller. */
        if (value[cursor] == 0x2C) { cursor++; continue }
        let name = cursor
        while (cursor < value.size && isHttpTokenByte(value[cursor])) { cursor++ }
        if (cursor == name) { return false }
        cursor = skipExtensionOws(value, cursor)
        while (cursor < value.size && value[cursor] == 0x3B) {
            cursor = skipExtensionOws(value, cursor + 1)
            let parameter = cursor
            while (cursor < value.size && isHttpTokenByte(value[cursor])) { cursor++ }
            if (cursor == parameter) { return false }
            cursor = skipExtensionOws(value, cursor)
            if (cursor < value.size && value[cursor] == 0x3D) {
                cursor = skipExtensionOws(value, cursor + 1)
                if (cursor < value.size && value[cursor] == 0x22) {
                    /* §9.1: the value is a token after unescaping, so it must
                     * be nonempty and every decoded byte must be a token byte. */
                    cursor = quotedTokenEnd(value, cursor)
                    if (cursor < 0) { return false }
                } else {
                    let token = cursor
                    while (cursor < value.size && isHttpTokenByte(value[cursor])) { cursor++ }
                    if (cursor == token) { return false }
                }
                cursor = skipExtensionOws(value, cursor)
            }
        }
        if (cursor == value.size) { break }
        if (value[cursor] != 0x2C) { return false }
        cursor++
    }
    /* Per-field validity does not require a member: the caller counts members
     * across the whole offer so `,` alone can precede a real member. */
    true
}

/* True when one field of the offer contains at least one real member. */
private func extensionListHasMember(value: String): Bool {
    var cursor: Int64 = 0
    while (cursor < value.size) {
        let byte = value[cursor]
        if (byte == 0x2C || byte == 0x20 || byte == 0x09) { cursor++; continue }
        return true
    }
    false
}

/* OWS is SP / HTAB. */
private func skipExtensionOws(value: String, start: Int64): Int64 {
    var cursor = start
    while (cursor < value.size && (value[cursor] == 0x20 || value[cursor] == 0x09)) { cursor++ }
    cursor
}

/*
 * The index just past the closing quote of the quoted-string that opens at
 * `start`, or -1 when it is unterminated, holds a byte outside qdtext /
 * quoted-pair, or does not decode to a nonempty HTTP token (RFC 6455 §9.1).
 */
private func quotedTokenEnd(value: String, start: Int64): Int64 {
    var cursor = start + 1
    var decoded = 0
    while (cursor < value.size) {
        let byte = value[cursor]
        if (byte == 0x22) { return if (decoded == 0) { -1 } else { cursor + 1 } }
        var literal = byte
        if (byte == 0x5C) {
            cursor++
            if (cursor >= value.size) { return -1 }
            literal = value[cursor]
            if (!(literal == 0x09 || literal == 0x20 || (literal >= 0x21 && literal <= 0x7E) ||
                literal >= 0x80)) { return -1 }
        } else if (!(byte == 0x09 || byte == 0x20 || byte == 0x21 ||
            (byte >= 0x23 && byte <= 0x5B) || (byte >= 0x5D && byte <= 0x7E))) {
            return -1
        }
        if (!isHttpTokenByte(literal)) { return -1 }
        decoded++
        cursor++
    }
    -1
}

/* Canonical base64 for 16 raw bytes: 24 characters, two padding bytes. */
private func validClientKey(value: String): Bool {
    value.size == 24 && value[22] == b'=' && value[23] == b'=' && isCanonicalBase64(value)
}

private func encodeHeader(opcode: WebSocketOpcode, finalFragment: Bool, payloadBytes: Int64,
    mask: Array<Byte>): Array<Byte> {
    let masked = !mask.isEmpty()
    let extended = if (payloadBytes <= 125) { 0 } else if (payloadBytes <= 65535) { 2 } else { 8 }
    let output = Array<Byte>(2 + extended + mask.size, repeat: 0u8)
    output[0] = (if (finalFragment) { 0x80u8 } else { 0u8 }) | opcodeToWire(opcode)
    output[1] = if (masked) { 0x80u8 } else { 0u8 }
    if (extended == 0) {
        output[1] = output[1] | UInt8(payloadBytes)
    } else if (extended == 2) {
        output[1] = output[1] | 126u8
        putU16BE(output, 2, UInt16(payloadBytes))
    } else {
        output[1] = output[1] | 127u8
        putU64BE(output, 2, UInt64(payloadBytes))
    }
    for (index in 0..mask.size) { output[2 + extended + index] = mask[index] }
    output
}

private func opcodeFromWire(value: Byte): WebSocketOpcode {
    match (value) {
        case 0u8 => WebSocketOpcode.Continuation
        case 1u8 => WebSocketOpcode.Text
        case 2u8 => WebSocketOpcode.Binary
        case 8u8 => WebSocketOpcode.Close
        case 9u8 => WebSocketOpcode.Ping
        case 10u8 => WebSocketOpcode.Pong
        case _ => throw protocolViolation("WebSocket opcode is reserved or unknown")
    }
}

private func opcodeToWire(value: WebSocketOpcode): Byte {
    match (value) {
        case WebSocketOpcode.Continuation => 0u8
        case WebSocketOpcode.Text => 1u8
        case WebSocketOpcode.Binary => 2u8
        case WebSocketOpcode.Close => 8u8
        case WebSocketOpcode.Ping => 9u8
        case WebSocketOpcode.Pong => 10u8
    }
}

private func isClientRole(value: WebSocketRole): Bool {
    match (value) {
        case WebSocketRole.Client => true
        case _ => false
    }
}

private func isServerRole(value: WebSocketRole): Bool {
    match (value) {
        case WebSocketRole.Server => true
        case _ => false
    }
}

private func isControlOpcode(value: WebSocketOpcode): Bool {
    match (value) {
        case WebSocketOpcode.Close | WebSocketOpcode.Ping | WebSocketOpcode.Pong => true
        case _ => false
    }
}

private func isCloseOpcode(value: WebSocketOpcode): Bool {
    match (value) {
        case WebSocketOpcode.Close => true
        case _ => false
    }
}

private func isPingOpcode(value: WebSocketOpcode): Bool {
    match (value) {
        case WebSocketOpcode.Ping => true
        case _ => false
    }
}

private func isTextOpcode(value: WebSocketOpcode): Bool {
    match (value) {
        case WebSocketOpcode.Text => true
        case _ => false
    }
}

private func protocolViolation(message: String): WebSocketException {
    WebSocketException(WebSocketErrorCode.ProtocolViolation, message, closeCode: Some(1002u16))
}

private func protocolClose(error: WebSocketException): ?UInt16 {
    match (error.code) {
        case WebSocketErrorCode.ProtocolViolation | WebSocketErrorCode.MessageTooLarge |
            WebSocketErrorCode.InvalidPayload => error.closeCode
        case _ => None<UInt16>
    }
}

private func webSocketClosed(cause!: ?Exception = None): WebSocketException {
    WebSocketException(WebSocketErrorCode.Closed, "WebSocket connection is closed", cause: cause)
}

/* Incremental UTF-8 validator shared by text payloads and close reasons. */
private class WebSocketUtf8Validator {
    private var remaining: Int64 = 0
    private var lower: Byte = Utf8ContinuationLower
    private var upper: Byte = Utf8ContinuationUpper

    func reset(): Unit {
        remaining = 0
        lower = Utf8ContinuationLower
        upper = Utf8ContinuationUpper
    }

    func snapshot(): (Int64, Byte, Byte) { (remaining, lower, upper) }

    func restore(state: (Int64, Byte, Byte)): Unit {
        let (nextRemaining, nextLower, nextUpper) = state
        remaining = nextRemaining
        lower = nextLower
        upper = nextUpper
    }

    func feed(bytes: Array<Byte>, finalChunk!: Bool): Unit {
        for (byte in bytes) {
            if (remaining == 0) {
                if (byte <= 0x7fu8) {
                    continue
                }
                let shape = utf8LeadShape(byte)
                if (shape.width == 0) { invalidUtf8() }
                begin(shape.width - 1, shape.lower, shape.upper)
            } else {
                if (byte < lower || byte > upper) { invalidUtf8() }
                remaining--
                lower = Utf8ContinuationLower
                upper = Utf8ContinuationUpper
            }
        }
        if (finalChunk && remaining != 0) { invalidUtf8() }
    }

    private func begin(count: Int64, firstLower: Byte, firstUpper: Byte): Unit {
        remaining = count
        lower = firstLower
        upper = firstUpper
    }
}

private func invalidUtf8(): Nothing {
    throw WebSocketException(WebSocketErrorCode.InvalidPayload,
        "WebSocket text is not valid UTF-8", closeCode: Some(1007u16))
}

private func sliceBytes(bytes: Array<Byte>, count: Int64): Array<Byte> {
    let result = Array<Byte>(count, repeat: 0u8)
    for (index in 0..count) { result[index] = bytes[index] }
    result
}

private func sliceOf(bytes: Array<Byte>, from: Int64): Array<Byte> {
    let result = Array<Byte>(bytes.size - from, repeat: 0u8)
    for (index in from..bytes.size) { result[index - from] = bytes[index] }
    result
}

private func writeAll(writer: DirectWriter, bytes: Array<Byte>, options: IOOptions): Unit {
    let view = ByteView(bytes)
    var done: Int64 = 0
    while (done < view.size) {
        let piece = view.slice(done, view.size - done)
        let written = writer.write(piece, options: options)
        if (written <= 0 || written > piece.size) {
            throw WebSocketException(WebSocketErrorCode.TransportFailure,
                "WebSocket transport returned invalid write progress")
        }
        done += written
    }
}
