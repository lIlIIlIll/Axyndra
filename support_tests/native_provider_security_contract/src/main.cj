package native_provider_security_contract

import agent_domain as domain
import agent_product.*
import model_adapters.*
import mcp4cj.*
import std.collection.*
import std.env.*
import std.fs.*
import std.sync.*
import std.time.*

let TEST_API_KEY = "native-provider-secret-echo-20260810"
let TEST_API_KEY_ENV = "AXYNDRA_NATIVE_PROVIDER_SECURITY_KEY"

main(): Int64 {
    let arguments = getCommandLine()
    expect(
        match (getVariable(TEST_API_KEY_ENV)) {
            case Some(value) => value == TEST_API_KEY
            case None => false
        },
        "security contract receives its scoped fixture credential"
    )
    if (arguments.size == 5 && arguments[1] == "--trusted-tls") {
        let transport = NativeProviderTransport()
        let trustedPort = arguments[2]
        let sniLog = arguments[3]
        let requestLog = arguments[4]
        expectTrustedTlsLocalhostAndSni(transport, "https://localhost:" + trustedPort, sniLog)
        expectTlsHostnameMismatchRejected(transport, "https://127.0.0.1:" + trustedPort)
        expectTrustedTlsTimeout(transport, "https://localhost:" + trustedPort)
        expectRedirectNotFollowedNoRetry(transport, "https://localhost:" + trustedPort, requestLog)
        println(
            "native provider trusted TLS contract passed: localhost CA trust, SNI observed, " +
            "IP SAN mismatch rejected, timeout enforced, redirect not followed without second request"
        )
        return 0
    }
    if (arguments.size != 3) {
        println("usage: native_provider_security_contract <loopback-port> <invalid-tls-port> | --trusted-tls <port> <sni-log> <request-log>")
        return 2
    }
    let loopbackBase = "http://127.0.0.1:" + arguments[1]
    expectProductProfileUrlPolicy(loopbackBase)

    let transport = NativeProviderTransport()
    expectLoopbackUsable(transport, loopbackBase)
    expectEchoedErrorRedacted(transport, loopbackBase)
    expectStreamErrorRedacted(transport, loopbackBase)
    expectExceptionRedacted(transport, loopbackBase)
    expectPartialStreamTimeout(transport, loopbackBase)
    expectPartialStreamTimeout(transport, loopbackBase, caseName: "partial-active-timeout")
    expectPartialReadFailure(transport, loopbackBase)
    expectMcpTlsVerification("https://127.0.0.1:" + arguments[2])
    expectPublicCancellationLifecycle(transport, loopbackBase)
    expectNativeRemoteHttpRejected(transport)
    expectInvalidCertificateRejected(transport, "https://127.0.0.1:" + arguments[2])

    println(
        "native provider security contract passed: loopback HTTP, remote HTTP denial without opt-in, " +
        "explicit opt-in, invalid-certificate TLS failure, error/stream/exception credential redaction"
    )
    0
}

class StreamSignal {
    private let lock = Mutex()
    private var active = false
    func mark(): Unit { lock.lock(); try { active = true } finally { lock.unlock() } }
    func observed(): Bool { lock.lock(); try { active } finally { lock.unlock() } }
}

func expectPublicCancellationLifecycle(
    transport: NativeProviderTransport,
    baseUrl: String
): Unit {
    let signal = StreamSignal()
    let requestId = "native-security-stalled-cancel"
    let stalled = spawn { transport.post(
        provider("stalled-cancel", baseUrl, timeoutMillis: 0),
        "{\"case\":\"stalled-cancel\"}", true, requestId,
        {_ => signal.mark()}) }
    let activeDeadline = MonoTime.now() + Duration.millisecond * 1000
    while (!signal.observed() && MonoTime.now() < activeDeadline) {
        sleep(Duration.millisecond)
    }
    expect(signal.observed(), "stalled SSE becomes observably active")
    let cancelStarted = MonoTime.now()
    expect(transport.cancel(requestId).isOk(), "public stalled-SSE cancel succeeds")
    expect((MonoTime.now() - cancelStarted).toMilliseconds() < 750,
        "public cancellation returns below the 750ms loopback threshold")
    expect(transport.cancel(requestId).isOk(), "repeated public cancel is idempotent")
    let finishDeadline = MonoTime.now() + Duration.millisecond * 1000
    while (stalled.tryGet().isNone() && MonoTime.now() < finishDeadline) {
        sleep(Duration.millisecond)
    }
    expect(stalled.tryGet().isSome(),
        "cancelled provider execution terminates and releases its active entry below 1000ms")
    expect(match (stalled.get()) {
        case domain.Result.Err(error) => match (error.kind) {
            case domain.AgentErrorKind.Cancelled => true
            case _ => false
        }
        case domain.Result.Ok(_) => false
    }, "cancelled stalled SSE returns the public Cancelled result")
    expect(transport.post(provider("reuse-after-finish", baseUrl),
        "{\"case\":\"success\"}", false, requestId, {_ => ()}).isOk(),
        "requestId reuse is valid after finishNative releases the record")

    let beforeAttachId = "native-security-cancel-before-attach"
    let beforeAttach = spawn { transport.post(
        provider("cancel-before-attach", baseUrl, timeoutMillis: 0),
        "{\"case\":\"delayed-headers\"}", false, beforeAttachId, {_ => ()}) }
    sleep(Duration.millisecond * 20)
    let beforeAttachStarted = MonoTime.now()
    expect(transport.cancel(beforeAttachId).isOk(), "cancel before response attach succeeds")
    expect((MonoTime.now() - beforeAttachStarted).toMilliseconds() < 750,
        "cancel-before-attach does not wait under activeLock")
    let beforeAttachDeadline = MonoTime.now() + Duration.millisecond * 1000
    while (beforeAttach.tryGet().isNone() && MonoTime.now() < beforeAttachDeadline) {
        sleep(Duration.millisecond)
    }
    expect(beforeAttach.tryGet().isSome(), "cancel-before-attach execution terminates below 1000ms")
    let _ = beforeAttach.get()

    let independentSignal = StreamSignal()
    let independentId = "native-security-independent-stall"
    let independent = spawn { transport.post(
        provider("independent-stall", baseUrl, timeoutMillis: 0),
        "{\"case\":\"stalled-cancel\"}", true, independentId,
        {_ => independentSignal.mark()}) }
    let independentDeadline = MonoTime.now() + Duration.millisecond * 1000
    while (!independentSignal.observed() && MonoTime.now() < independentDeadline) {
        sleep(Duration.millisecond)
    }
    expect(independentSignal.observed(), "independent stalled request becomes active")
    expect(transport.post(provider("independent-success", baseUrl),
        "{\"case\":\"success\"}", false,
        "native-security-independent-success", {_ => ()}).isOk(),
        "one active stalled request does not block an independent request")
    expect(transport.cancel(independentId).isOk(), "independent stalled request cancels")
    let independentFinish = MonoTime.now() + Duration.millisecond * 1000
    while (independent.tryGet().isNone() && MonoTime.now() < independentFinish) {
        sleep(Duration.millisecond)
    }
    expect(independent.tryGet().isSome(), "independent cancellation releases only its request")
    let _ = independent.get()
}

func expectPartialStreamTimeout(
    transport: NativeProviderTransport,
    baseUrl: String,
    caseName!: String = "partial-timeout"
): Unit {
    let delivered = AtomicInt64(0)
    match (transport.post(
        provider(caseName, baseUrl, timeoutMillis: 100),
        "{\"case\":\"" + caseName + "\"}",
        true,
        "native-security-partial-timeout",
        {_ => let _ = delivered.fetchAdd(1)}
    )) {
        case domain.Result.Err(error) => match (error.kind) {
            case domain.AgentErrorKind.Timeout => expect(
                error.code == "model.timeout" &&
                    error.field("provider_id") == Some(caseName) && delivered.load() > 0 &&
                    !error.retryable && !error.fallbackAllowed && error.field("partial_stream") == Some("true"),
                "a partial SSE body that outlives the request limit remains a timeout"
            )
            case _ => throw IllegalStateException(
                "partial SSE timeout was misclassified as " + error.code
            )
        }
        case domain.Result.Ok(_) => throw IllegalStateException(
            "partial SSE timeout unexpectedly returned a response body"
        )
    }
}

func expectInvalidCertificateRejected(
    transport: NativeProviderTransport,
    baseUrl: String
): Unit {
    match (transport.post(
        provider("invalid-certificate", baseUrl),
        "{}",
        false,
        "native-security-invalid-certificate",
        {_ => ()}
    )) {
        case domain.Result.Err(error) => expectInvalidCertificateError(error)
        case domain.Result.Ok(_) => throw IllegalStateException(
            "NativeProviderTransport accepted an invalid server certificate"
        )
    }
}

func expectInvalidCertificateError(error: domain.AgentError): Unit {
    let diagnostic = error.message.toAsciiLower()
    expect(
        error.code == "model.transport_internal" &&
            !diagnostic.contains("tls must be configured") &&
            (diagnostic.contains("certificate") || diagnostic.contains("verify") ||
                diagnostic.contains("tls")),
        "invalid server certificate is an explicit TLS transport error"
    )
}

func expectProductProfileUrlPolicy(loopbackBase: String): Unit {
    let accepted = ProviderProfile(
        "loopback",
        "fixture",
        "responses",
        loopbackBase,
        TEST_API_KEY_ENV
    )
    expect(
        accepted.baseUrl == loopbackBase,
        "ProviderProfile permits loopback HTTP"
    )
    var rejected = false
    try {
        let _ = ProviderProfile(
            "remote-plaintext",
            "fixture",
            "responses",
            "http://198.51.100.20",
            TEST_API_KEY_ENV
        )
    } catch (error: IllegalArgumentException) {
        rejected = error.message.contains("HTTPS or loopback HTTP") &&
            !error.message.contains(TEST_API_KEY)
    }
    expect(rejected, "ProviderProfile rejects credentialed remote HTTP")
    let optedIn = ProviderProfile(
        "remote-plaintext-opt-in",
        "fixture",
        "responses",
        "http://198.51.100.20",
        TEST_API_KEY_ENV,
        allowInsecureHttp: true
    )
    expect(
        optedIn.allowInsecureHttp,
        "ProviderProfile permits remote HTTP only with explicit opt-in"
    )
}

func expectLoopbackUsable(
    transport: NativeProviderTransport,
    baseUrl: String
): Unit {
    match (transport.post(
        provider("loopback-ok", baseUrl),
        "{\"case\":\"success\"}",
        false,
        "native-security-loopback",
        {_ => ()}
    )) {
        case domain.Result.Ok(body) => expect(
            body.contains("\"ok\":true"),
            "NativeProviderTransport can call loopback HTTP"
        )
        case domain.Result.Err(error) => throw IllegalStateException(
            "loopback HTTP failed: " + error.code + ": " + error.message
        )
    }
}

func expectEchoedErrorRedacted(
    transport: NativeProviderTransport,
    baseUrl: String
): Unit {
    expectRedactedError(
        transport.post(
            provider("echo-error", baseUrl),
            "{\"case\":\"echo-error\"}",
            false,
            "native-security-echo-error",
            {_ => ()}
        ),
        "model.provider_error",
        "non-2xx provider body redacts an echoed API key"
    )
}

func expectStreamErrorRedacted(
    transport: NativeProviderTransport,
    baseUrl: String
): Unit {
    let chunks = ArrayList<String>()
    let result = transport.post(
        provider("stream-error", baseUrl),
        "{\"case\":\"stream-error\"}",
        true,
        "native-security-stream-error",
        {chunk => chunks.add(chunk)}
    )
    expectRedactedError(
        result,
        "model.provider_error",
        "streaming non-2xx provider body redacts an echoed API key"
    )
    expect(
        chunks.size > 0 && allRedacted(chunks.toArray()),
        "stream chunks are redacted before reaching the caller"
    )
}

func expectExceptionRedacted(
    transport: NativeProviderTransport,
    baseUrl: String
): Unit {
    match (transport.post(
        provider("callback-error", baseUrl),
        "{\"case\":\"callback-error\"}",
        true,
        "native-security-callback-error",
        {_ => throw IllegalStateException("callback failed: " + TEST_API_KEY)}
    )) {
        case domain.Result.Err(error) => expect(
            error.code == "model.streaming_interrupted" &&
                !error.retryable && !error.fallbackAllowed &&
                error.field("partial_stream") == Some("true") &&
                error.message.contains("[REDACTED]") &&
                !error.message.contains(TEST_API_KEY),
            "a callback failure after visible output is redacted and non-retryable"
        )
        case domain.Result.Ok(_) => throw IllegalStateException(
            "callback failure unexpectedly returned a response body"
        )
    }
}

func expectNativeRemoteHttpRejected(transport: NativeProviderTransport): Unit {
    match (transport.post(
        provider("remote-plaintext", "http://198.51.100.20"),
        "{}",
        false,
        "native-security-remote-http",
        {_ => ()}
    )) {
        case domain.Result.Err(error) => expect(
            error.code == "model.insecure_provider_url" &&
                !error.message.contains(TEST_API_KEY),
            "NativeProviderTransport rejects remote HTTP before sending credentials"
        )
        case domain.Result.Ok(_) => throw IllegalStateException(
            "NativeProviderTransport unexpectedly accepted remote HTTP"
        )
    }
}

func provider(
    id: String,
    baseUrl: String,
    timeoutMillis!: Int64 = 5000
): ProviderSpec {
    ProviderSpec(
        id,
        ProviderProtocol.Responses,
        "fixture-model",
        baseUrl,
        TEST_API_KEY_ENV,
        timeoutMillis: timeoutMillis
    )
}

func expectRedactedError(
    result: domain.Result<String>,
    code: String,
    label: String
): Unit {
    match (result) {
        case domain.Result.Err(error) => expect(
            error.code == code &&
                error.message.contains("[REDACTED]") &&
                !error.message.contains(TEST_API_KEY),
            label
        )
        case domain.Result.Ok(_) => throw IllegalStateException(
            label + ": request unexpectedly succeeded"
        )
    }
}

func allRedacted(values: Array<String>): Bool {
    for (value in values where value.contains(TEST_API_KEY)) { return false }
    for (value in values where value.contains("[REDACTED]")) { return true }
    false
}

func expect(condition: Bool, label: String): Unit {
    if (!condition) { throw IllegalStateException(label) }
}

func expectPartialReadFailure(transport: NativeProviderTransport, baseUrl: String): Unit {
    let delivered = AtomicInt64(0)
    match (transport.post(provider("partial-read-error", baseUrl),
        "{\"case\":\"partial-read-error\"}", true, "partial-read-error", {_ => let _ = delivered.fetchAdd(1)})) {
        case domain.Result.Err(error) => expect(delivered.load() > 0 && !error.retryable && !error.fallbackAllowed &&
            error.field("partial_stream") == Some("true"),
            "partial stream evidence survives a malformed chunk read exception")
        case _ => throw IllegalStateException("malformed chunk unexpectedly succeeded")
    }
}

func expectMcpTlsVerification(baseUrl: String): Unit {
    let transport = match (openStreamableHttpMcpTransport(McpStreamableHttpClientConfig(baseUrl + "/mcp"))) {
        case McpResult.Ok(value) => value
        case McpResult.Err(error) => throw IllegalStateException(error.message)
    }
    let client = McpClient(transport, McpRequestMeta())
    try {
        match (client.discover()) {
            case McpResult.Err(error) =>
                expect(error.code == "mcp.http_tls_verification_failed" &&
                    !error.message.contains("TLS must be configured") &&
                    (error.message.contains("certificate") || error.message.contains("Certificate")),
                    "MCP HTTPS initializes TLS and rejects the local untrusted certificate")
            case _ => throw IllegalStateException("MCP accepted an untrusted TLS certificate")
        }
    } finally { let _ = client.close() }
}

func readNonEmptyLines(path: String): Array<String> {
    let text = String.fromUtf8(File.readFrom(Path(path)))
    let lines = ArrayList<String>()
    for (line in text.split("\n")) {
        let trimmed = line.trimAscii()
        if (trimmed != "") { lines.add(trimmed) }
    }
    lines.toArray()
}

func expectTrustedTlsLocalhostAndSni(
    transport: NativeProviderTransport,
    baseUrl: String,
    sniLog: String
): Unit {
    match (transport.post(
        provider("trusted-tls-localhost", baseUrl),
        "{\"case\":\"success\"}",
        false,
        "native-security-trusted-tls-localhost",
        {_ => ()}
    )) {
        case domain.Result.Ok(body) => expect(
            body.contains("\"ok\":true"),
            "NativeProviderTransport trusts localhost with scoped SSL_CERT_FILE CA"
        )
        case domain.Result.Err(error) => throw IllegalStateException(
            "trusted TLS localhost failed: " + error.code + ": " + error.message
        )
    }
    let sniEntries = readNonEmptyLines(sniLog)
    var sawLocalhost = false
    for (entry in sniEntries where entry == "localhost") { sawLocalhost = true }
    expect(sawLocalhost, "TLS server observed SNI 'localhost' for trusted localhost request")
}

func expectTlsHostnameMismatchRejected(
    transport: NativeProviderTransport,
    ipBaseUrl: String
): Unit {
    match (transport.post(
        provider("tls-ip-mismatch", ipBaseUrl),
        "{\"case\":\"success\"}",
        false,
        "native-security-tls-ip-mismatch",
        {_ => ()}
    )) {
        case domain.Result.Err(error) => expectInvalidCertificateError(error)
        case domain.Result.Ok(_) => throw IllegalStateException(
            "NativeProviderTransport accepted DNS:localhost certificate for IP 127.0.0.1"
        )
    }
}

func expectTrustedTlsTimeout(
    transport: NativeProviderTransport,
    baseUrl: String
): Unit {
    match (transport.post(
        provider("trusted-tls-timeout", baseUrl, timeoutMillis: 250),
        "{\"case\":\"delayed-headers\"}",
        false,
        "native-security-trusted-tls-timeout",
        {_ => ()}
    )) {
        case domain.Result.Err(error) => match (error.kind) {
            case domain.AgentErrorKind.Timeout => expect(
                error.code == "model.timeout" && error.retryable && error.fallbackAllowed &&
                    error.field("partial_stream") == Some("false"),
                "before first output, TLS timeout preserves the provider retry decision"
            )
            case _ => throw IllegalStateException(
                "trusted TLS timeout was misclassified as " + error.code
            )
        }
        case domain.Result.Ok(_) => throw IllegalStateException(
            "trusted TLS delayed-headers unexpectedly succeeded"
        )
    }
}

func expectRedirectNotFollowedNoRetry(
    transport: NativeProviderTransport,
    baseUrl: String,
    requestLog: String
): Unit {
    let before = readNonEmptyLines(requestLog).size
    match (transport.post(
        provider("trusted-tls-redirect", baseUrl),
        "{\"case\":\"redirect-no-follow\"}",
        false,
        "native-security-trusted-tls-redirect",
        {_ => ()}
    )) {
        case domain.Result.Ok(body) => throw IllegalStateException(
            "redirect unexpectedly succeeded with body: " + body
        )
        case domain.Result.Err(error) =>
            expect(!error.retryable && !error.fallbackAllowed,
                "302 redirect response is non-retryable")
    }
    let after = readNonEmptyLines(requestLog)
    expect(after.size == before + 1,
        "redirect request was sent exactly once with no follow-up or retry")
    expect(!after[after.size - 1].contains("/redirect-target"),
        "server did not receive a request to /redirect-target")
}
