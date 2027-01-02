package oros.http.secure

import oros.http.{Http1ConnectionOwnership, Http1ServerConnection, Http2Connection, Http2ServerConfiguration,
    HttpDuplex, HttpServerGeneration, HttpServerGenerationState}
import oros.io.{IOErrorKind, IOException, IOOptions}
import oros.net.{NetworkBudget, NetworkStage, NetworkTimeoutPolicy}
import oros.tls.{TlsConnectRetirement, TlsErrorCode, TlsException, TlsProvider, TlsServerContext, TlsSession}

/**
 * 一次认证握手后交付的服务端协议连接。
 */
public enum HttpTlsServerConnection {
    /**
     * 携带由调用方接管的已认证 HTTP/1.1 服务端连接。
     */
    | Http11(Http1ServerConnection)
    /**
     * 携带由调用方接管且尚须启动的已认证 HTTP/2 服务端连接。
     */
    | Http2(Http2Connection)
}

/**
 * 入口即接管已接受的传输，即使配置或握手失败也负责清理。上下文和实际 ALPN 均须为 h2。
 *
 * @param provider 借用的 TLS 提供方。
 * @param context 决定客户端证书验证和 ALPN 的服务端上下文。
 * @param wire 入口即转交所有权的已接受双工传输。
 * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
 * @param timeouts 网络分阶段超时策略，默认 NetworkTimeoutPolicy()。
 * @param configuration HTTP/2 服务端配置，默认 Http2ServerConfiguration()。
 * @return 未启动的 HTTP/2 服务端连接。
 * @throws TlsException 握手、身份验证或协议选择失败。
 * @throws IOException 传输失败、操作取消或超过期限。
 * @throws IllegalArgumentException 上下文的协议列表不符合入口要求。
 */
public func acceptHttp2Tls(provider: TlsProvider, context: TlsServerContext, wire: HttpDuplex,
    options!: IOOptions = IOOptions(), timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(),
    configuration!: Http2ServerConfiguration = Http2ServerConfiguration()): Http2Connection {
    let (_, stage) = serverHandshakeBudget(context, wire, options, timeouts, strictH2: true)
    let session = TlsSession.accept(provider, context, wire.reader, wire.writer, wire.resource, options: stage)
    try {
        let protocol = verifiedHandshake(session, None).negotiatedAlpn
        if (protocol != Some("h2")) { throw TlsException(TlsErrorCode.NoSharedAlpn, "TLS peer did not negotiate h2") }
        stage.checkActive(session.clock)
        options.checkActive(session.clock)
        Http2Connection.server(secureDuplex(session), configuration: configuration)
    } catch (failure: Exception) { discardSession(session); throw failure }
      catch (failure: Error) { discardSession(session); throw failure }
}

/**
 * 接管传输并按一次握手分派。空 ALPN 列表选传统 HTTP/1.1，非空列表必须协商命中；认证失败不回退。
 *
 * @param provider 借用的 TLS 提供方。
 * @param context 决定客户端证书验证和 ALPN 的服务端上下文。
 * @param wire 入口即转交所有权的已接受双工传输。
 * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
 * @param timeouts 网络分阶段超时策略，默认 NetworkTimeoutPolicy()。
 * @param configuration HTTP/2 服务端配置，默认 Http2ServerConfiguration()。
 * @return 拥有传输的 HTTP/1.1 或未启动的 HTTP/2 连接。
 * @throws TlsException 握手、身份验证或协议选择失败。
 * @throws IOException 传输失败、操作取消或超过期限。
 * @throws IllegalArgumentException 上下文的协议列表不符合入口要求。
 */
public func acceptHttpTls(provider: TlsProvider, context: TlsServerContext, wire: HttpDuplex,
    options!: IOOptions = IOOptions(), timeouts!: NetworkTimeoutPolicy = NetworkTimeoutPolicy(),
    configuration!: Http2ServerConfiguration = Http2ServerConfiguration()): HttpTlsServerConnection {
    let (offered, stage) = serverHandshakeBudget(context, wire, options, timeouts, strictH2: false)
    let session = TlsSession.accept(provider, context, wire.reader, wire.writer, wire.resource, options: stage)
    dispatchServer(session, offered, stage, configuration)
}

struct HttpServerTlsAttempt {
    let generation: HttpServerGeneration
    let receipt: TlsConnectRetirement
    init(generation: HttpServerGeneration, receipt: TlsConnectRetirement) {
        this.generation = generation
        this.receipt = receipt
    }
}

func prepareHttpServerContext(provider: TlsProvider, context: TlsServerContext): TlsServerContext {
    validateServerProtocols(context.alpnProtocols())
    context.prepareReplacement(provider)
}

func requireServerGeneration(permit: HttpServerGeneration): Unit {
    if (permit.state() == HttpServerGenerationState.Revoked) { throw IOException(IOErrorKind.Closed, 0) }
}

func acceptManagedHttpTls(provider: TlsProvider, context: TlsServerContext, wire: HttpDuplex, options: IOOptions,
    configuration: Http2ServerConfiguration, attempt: HttpServerTlsAttempt): HttpTlsServerConnection {
    let offered = context.alpnProtocols()
    let session = TlsSession.accept(provider, context, wire.reader, wire.writer, wire.resource, options: options,
        retirement: Some(attempt.receipt))
    dispatchServer(session, offered, options, configuration, managed: Some(attempt))
}

private func dispatchServer(session: TlsSession, offered: Array<String>, options: IOOptions,
    configuration: Http2ServerConfiguration, managed!: ?HttpServerTlsAttempt = None): HttpTlsServerConnection {
    try {
        let negotiated = verifiedHandshake(session, None).negotiatedAlpn
        let permitted = if (let Some(protocol) <- negotiated) { offered.contains(protocol) } else { offered.isEmpty() }
        if (!permitted) { throw TlsException(TlsErrorCode.NoSharedAlpn, "TLS peer did not negotiate an enabled HTTP protocol") }
        options.checkActive(session.clock)
        let generation = managed.map { attempt => attempt.generation }
        if (let Some(permit) <- generation && permit.state() == HttpServerGenerationState.Revoked) {
            throw IOException(IOErrorKind.Closed, 0)
        }
        let secure = secureDuplex(session, retirement: managed.map { attempt => attempt.receipt })
        match (selectedHttpProtocol(negotiated)) {
            case HttpTlsProtocol.Http11 => HttpTlsServerConnection.Http11(Http1ServerConnection(secure,
                ownership: Http1ConnectionOwnership.Owned, generation: generation))
            case HttpTlsProtocol.Http2 => HttpTlsServerConnection.Http2(Http2Connection.server(secure,
                configuration: configuration, generation: generation))
        }
    } catch (failure: Exception) { discardSession(session); throw failure }
      catch (failure: Error) { discardSession(session); throw failure }
}

private func validateServerProtocols(offered: Array<String>): Unit {
    for (protocol in offered) {
        if (protocol != "h2" && protocol != "http/1.1") {
            throw IllegalArgumentException("TLS server advertises an unsupported HTTP protocol")
        }
    }
}

private func serverHandshakeBudget(context: TlsServerContext, wire: HttpDuplex, options: IOOptions,
    timeouts: NetworkTimeoutPolicy, strictH2!: Bool): (Array<String>, IOOptions) {
    try {
        let offered = context.alpnProtocols()
        if (strictH2 && (offered.size != 1 || offered[0] != "h2")) {
            throw IllegalArgumentException("HTTP/2 server requires ALPN h2")
        }
        validateServerProtocols(offered)
        let stage = NetworkBudget(wire.clock, options: options, policy: timeouts).forStage(NetworkStage.TlsHandshake).options
        stage.checkActive(wire.clock)
        (offered, stage)
    } catch (failure: Exception) { discard(wire.resource); throw failure }
      catch (failure: Error) { discard(wire.resource); throw failure }
}
