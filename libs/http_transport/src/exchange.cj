package http_transport

import oros.bytes.ByteView
import oros.concurrent.{CancellationSource, spawnScoped}
import oros.encoding.base64Encode
import oros.http.*
import oros.http.secure.HttpsAssembly
import oros.io.{IOErrorKind, IOOptions}
import oros.io.IOException as OrosIOException
import oros.net.NetworkTimeoutPolicy
import oros.tls.*
import oros.url.parse as parseUrl
import oros_awslc.openAwsLcProvider
import oros_linux.LinuxStreamEngine
import oros_linux.net.LinuxNetworkEngine
import oros_linux.net.resolver.LinuxSystemResolver
import std.fs.{exists, Path}
import std.io.InputStream
import std.net.IPAddress
import std.sync.Mutex

private class BasicProxyAuth <: HttpProxyAuthorizationProvider {
    private let header: String
    init(value: String) { header = "Basic " + base64Encode(ByteView(value)) }
    public func authorization(_: HttpProxyEndpoint, _: HttpOrigin): ?String { Some(header) }
}

// Only an explicitly selected proxy is used. Never resolve the target locally on this path.
private func proxyConfig(text: String): ?HttpProxyConfig {
    if (text.isEmpty()) { return None }
    let proxy = parseUrl(text)
    if (proxy.scheme != Some("http") || proxy.host.isNone() || proxy.port == Some(0) ||
        (proxy.path != "" && proxy.path != "/") || proxy.query.isSome() || proxy.fragment.isSome()) {
        throw IllegalArgumentException("Invalid HTTP proxy")
    }
    let host = proxy.host.getOrThrow()
    let port = UInt16(proxy.port ?? 80)
    let endpoint = match (IPAddress.tryParse(if (host.startsWith("[")) { host[1..host.size-1] } else { host })) {
        case Some(address) => HttpProxyEndpoint.address(address, port)
        case None => HttpProxyEndpoint.hostname(host, port)
    }
    let auth: ?HttpProxyAuthorizationProvider = match (proxy.userInfo) {
        case Some(value) => Some(BasicProxyAuth(value))
        case None => None
    }
    Some(HttpProxyConfig(endpoint, authorizationProvider: auth))
}

private func systemRoots(): TlsSystemTrustSource {
    if (let Some(source) <- TlsSystemTrustSource.fromEnvironment()) { return source }
    for (path in ["/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt", "/etc/ssl/cert.pem"]) {
        if (exists(Path(path))) { return TlsSystemTrustSource.caBundle(path) }
    }
    throw IllegalStateException("TLS system trust store unavailable")
}

// A response is borrowed until close. Cancellation signals the current operation before
// waiting for its owner; the engines are never retired under an outstanding read.
public class OrosExchange <: InputStream {
    private let url: String
    private let request: Http1ClientRequest
    private let proxy: ?HttpProxyConfig
    private let timeoutMillis: Int64
    private let wireLimit: Int64
    private var remaining: Int64
    private let stop = CancellationSource()
    private let operation = Mutex()
    private var started = false
    private var closed = false
    private var options = IOOptions()
    private var streams: ?LinuxStreamEngine = None
    private var network: ?LinuxNetworkEngine = None
    private var resolver: ?LinuxSystemResolver = None
    private var provider: ?TlsProvider = None
    private var client: ?HttpClient = None
    private var response: ?Http1Response = None

    public init(url: String, method: String, headers: HttpHeaders, body: ?ByteView,
        timeoutMillis!: Int64 = 0, proxyUrl!: String = "", maxBodyBytes!: Int64 = 67108864,
        connectMillis!: Int64 = 0, writeMillis!: Int64 = 0) {
        if (timeoutMillis < 0 || maxBodyBytes < 0 || connectMillis < 0 || writeMillis < 0) {
            throw IllegalArgumentException("Negative HTTP limit")
        }
        this.url = url
        this.timeoutMillis = timeoutMillis
        // Oros preflights both directions against one limit. The caller's
        // response allowance must neither reject nor grow with the upload.
        this.wireLimit = max(maxBodyBytes, body.map { bytes => bytes.size } ?? 0)
        this.remaining = maxBodyBytes
        this.proxy = proxyConfig(proxyUrl)
        let connect = if (connectMillis > 0) { Some(Duration.millisecond * connectMillis) } else { None<Duration> }
        let write = if (writeMillis > 0) { Some(Duration.millisecond * writeMillis) } else { None<Duration> }
        let limits = NetworkTimeoutPolicy(dns: connect, tcpConnect: connect, proxyConnect: connect,
            tlsHandshake: connect, requestWrite: write)
        this.request = Http1ClientRequest(HttpMethod(method), limits, headers: headers,
            body: body.map { bytes => Http1MessageBody.bytes(bytes) })
    }

    public func send(): Http1ResponseHead {
        operation.lock()
        try {
            if (started || closed) { throw IllegalStateException("HTTP exchange already used") }
            started = true
            spawnScoped { open() }.await()
        } finally { operation.unlock() }
    }

    private func open(): Http1ResponseHead {
        let target = HttpOrigin.parse(url)
        let stream = LinuxStreamEngine()
        streams = Some(stream)
        let initial = IOOptions(token: stop.token)
        options = if (timeoutMillis == 0) { initial } else {
            initial.withTimeout(Duration.millisecond * timeoutMillis, stream.clock)
        }
        options.checkActive(stream.clock)
        let net = LinuxNetworkEngine(streams: stream)
        network = Some(net)
        let clear = HttpCleartextAssembly(net, request.timeouts)
        var secure: ?HttpConnectionAssembly = None
        if (target.isSecure) {
            let engine = openAwsLcProvider()
            provider = Some(engine)
            let trust = TlsTrustPolicy.systemSnapshot(systemRoots())
            let caps = TlsCapabilities.fromManifest(engine.manifest(), systemTrustAvailable: true)
            let context = TlsClientContext.builder(caps).trust(trust).build()
            secure = Some(HttpsAssembly(engine, context, net, timeouts: request.timeouts))
        }
        var route = HttpRoute(clear, secure: secure, proxy: proxy)
        let needsDns = match (proxy) {
            case Some(value) => value.endpoint.hostName.isSome()
            case None => IPAddress.tryParse(target.endpointHost).isNone()
        }
        if (needsDns) {
            let dns = LinuxSystemResolver(clock: net.clock)
            resolver = Some(dns)
            route = route.withResolver(dns, side: if (proxy.isSome()) { HttpDnsRoute.Proxy } else { HttpDnsRoute.Origin })
        }
        let http = HttpClient(route, limits: HttpLimits(maxBodyBytes: wireLimit))
        client = Some(http)
        let result = http.request(url, request, options: options)
        response = Some(result)
        result.head
    }

    public func read(buffer: Array<Byte>): Int64 {
        operation.lock()
        try {
            if (closed || response.isNone()) { throw IllegalStateException("HTTP response unavailable") }
            let body = response.getOrThrow()
            let target = if (buffer.size <= remaining) { buffer } else { buffer[..remaining + 1] }
            let count = spawnScoped { body.read(target, options: options) }.await()
            if (count > remaining) {
                stop.cancel()
                throw OrosIOException(IOErrorKind.LimitExceeded, "HTTP response exceeds its byte limit")
            }
            remaining -= count
            count
        } finally { operation.unlock() }
    }

    public func close(): Unit {
        stop.cancel()
        operation.lock()
        try {
            if (closed) { return }
            closed = true
            spawnScoped { retire() }.await()
        } finally { operation.unlock() }
    }

    private func retire(): Unit {
        try {
            // One request owns this socket. Never pool it or wait for a second
            // TLS record after HTTP framing has already established EOF.
            try { if (let Some(body) <- response) { body.abort() } }
            finally { if (let Some(http) <- client) { http.close() } }
        } finally {
            try {
                try { if (let Some(dns) <- resolver) { dns.shutdown() } }
                finally { if (let Some(net) <- network) { net.shutdown() } }
            } finally {
                try { if (let Some(stream) <- streams) { stream.shutdown() } }
                finally { if (let Some(engine) <- provider) { engine.close() } }
            }
        }
    }
}
