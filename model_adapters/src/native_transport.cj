package model_adapters

import agent_domain as domain
import oros.bytes.ByteBuffer as ResponseBuffer
import oros.bytes.ByteView
import http_transport.OrosExchange
import oros.http.{HttpOrigin, HttpHeaders, HttpAssemblyException}
import oros.io.{readStreamToEnd, IOErrorKind}
import oros.io.IOException as OrosIOException
import oros.tls.{TlsException, TlsContextException}
import std.collection.*
import std.io.*
import std.sync.*
import std.time.*

private let NATIVE_PROVIDER_BODY_LIMIT: Int64 = 67108864

private class ActiveNativeRequest {
    let requestId: String
    let credentialLock = Mutex()
    var resolving = true
    var client: ?OrosExchange = None
    var cancelled: Bool = false

    init(requestId: String) { this.requestId = requestId }
}

// Register before sending. Cancelling a request retires only its Oros exchange.
public class NativeProviderTransport <: ProviderTransport {
    private let active = ArrayList<ActiveNativeRequest>()
    private let activeLock = Mutex()
    private let credentials: ProviderCredentialResolver

    public init(credentials!: ProviderCredentialResolver = EnvironmentFileCredentialResolver()) {
        this.credentials = credentials
    }

    public func post(
        provider: ProviderSpec,
        payload: String,
        streaming: Bool,
        requestId: String,
        chunks: (String) -> Unit
    ): domain.Result<String> {
        match (provider.networkPolicy.mode) {
            case domain.NetworkPolicyMode.Denied =>
                return domain.Result.Err(domain.networkAddressDeniedError(
                    provider.baseUrl,
                    reason: "provider network access is denied by the frozen request policy"
                ))
            case domain.NetworkPolicyMode.Mediated =>
                return domain.Result.Err(domain.networkGatewayUnavailableError())
            case domain.NetworkPolicyMode.HostNetwork => ()
        }
        let endpoint = provider.endpoint()
        if (nativeProviderOrigin(endpoint, allowInsecureHttp: provider.allowInsecureHttp).isNone()) {
            return domain.Result.Err(domain.AgentError(
                domain.AgentErrorKind.Configuration,
                "model.insecure_provider_url",
                "provider base URL must use HTTPS or loopback HTTP; " +
                    "set allow_insecure_http: true to opt in to remote HTTP",
                fields: [domain.ErrorField("provider_id", provider.id)]
            ))
        }
        let entry = ActiveNativeRequest(requestId)
        match (registerNative(entry)) {
            case domain.Result.Err(error) => return domain.Result.Err(error)
            case domain.Result.Ok(_) => ()
        }
        try {
            postRegistered(entry, provider, endpoint, payload, streaming, chunks)
        } finally {
            // Finish any concurrent resolver cancellation before making the ID reusable.
            try {
                entry.credentialLock.lock()
                try {
                    entry.resolving = false
                    credentials.complete(requestId)
                } finally { entry.credentialLock.unlock() }
            } finally { finishNative(requestId) }
        }
    }

    private func postRegistered(entry: ActiveNativeRequest, provider: ProviderSpec, endpoint: String,
        payload: String, streaming: Bool, chunks: (String) -> Unit): domain.Result<String> {
        let requestId = entry.requestId
        let apiKey = match (credentials.resolve(provider, requestId)) {
            case domain.Result.Ok(value) => value
            case domain.Result.Err(error) => return domain.Result.Err(error)
        }
        entry.credentialLock.lock()
        try { entry.resolving = false } finally { entry.credentialLock.unlock() }
        if (apiKey.contains("\n") || apiKey.contains("\r")) {
            return domain.Result.Err(domain.AgentError(
                domain.AgentErrorKind.Configuration,
                "model.invalid_api_key",
                "provider API key contains unsafe header characters",
                fields: [domain.ErrorField("environment", provider.apiKeyEnv)]
            ))
        }
        let client = try {
            let fields = HttpHeaders.builder()
            for (header in effectiveProviderHeaders(provider, streaming)) { fields.add(header.name, header.value) }
            match (provider.protocol) {
                case ProviderProtocol.Messages => fields.add("x-api-key", apiKey)
                case ProviderProtocol.Responses | ProviderProtocol.Completions => fields.add("authorization", "Bearer " + apiKey)
            }
            OrosExchange(endpoint, "POST", fields.build(), Some(ByteView(payload)),
                timeoutMillis: provider.timeoutMillis, maxBodyBytes: NATIVE_PROVIDER_BODY_LIMIT)
        } catch (_: Exception) {
            return domain.Result.Err(domain.AgentError(domain.AgentErrorKind.Configuration,
                "model.invalid_provider_request", "invalid provider request headers or limits"))
        }
        activeLock.lock()
        try { entry.client = Some(client) } finally { activeLock.unlock() }
        let startedAt = MonoTime.now()
        let emitted = AtomicBool(false)
        try {
            if (nativeCancelled(requestId)) { return cancelledNative(requestId) }
            let response = client.send()
            if (nativeCancelled(requestId)) {
                return cancelledNative(requestId)
            }
            let bytes = readNativeBody(client, streaming, { chunk =>
                // Mark before invoking user callbacks: a throwing callback may
                // have delivered partial output that must not be retried.
                emitted.store(true)
                chunks(redactNativeProviderText(chunk, apiKey))
            })
            if (nativeCancelled(requestId)) {
                return cancelledNative(requestId)
            }
            let body = redactNativeProviderText(
                String.fromUtf8(bytes),
                apiKey
            )
            let elapsedMillis = (MonoTime.now() - startedAt).toMilliseconds()
            // The deadline includes projection and callbacks, not just socket I/O.
            if (provider.timeoutMillis > 0 && elapsedMillis >= provider.timeoutMillis) {
                return domain.Result.Err(domain.AgentError(
                    domain.AgentErrorKind.Timeout,
                    "model.timeout",
                    "provider response timed out before a terminal event",
                    retryable: !emitted.load(),
                    fallbackAllowed: !emitted.load(),
                    fields: [
                        domain.ErrorField("provider_id", provider.id),
                        domain.ErrorField("elapsed_ms", elapsedMillis.toString()),
                            domain.ErrorField("partial_stream", emitted.load().toString())
                    ]
                ))
            }
            let status = Int64(response.status)
            if (status < 200 || status >= 300) {
                let retryAfter = match (response.headers.getFirst("retry-after")) {
                    case Some(value) => extractRetryAfterHeader("retry-after: " + value + "\n")
                    case None => 0
                }
                return domain.Result.Err(providerFailure(
                    22,
                    status,
                    body.trimAscii(),
                    provider.id,
                    retryAfterMillis: retryAfter
                ))
            }
            domain.Result.Ok(body)
        } catch (error: Exception) {
            if (nativeCancelled(requestId)) {
                cancelledNative(requestId)
            } else {
                let elapsedMillis = (MonoTime.now() - startedAt).toMilliseconds()
                let expired = match (error as OrosIOException) {
                    case Some(io) => io.kind == IOErrorKind.TimedOut
                    case None => false
                }
                let message = if (error is TlsException || error is TlsContextException) {
                    "TLS certificate verification or handshake failed"
                } else { redactNativeProviderText(error.message, apiKey) }
                if (expired || (provider.timeoutMillis > 0 && elapsedMillis >= provider.timeoutMillis)) {
                    domain.Result.Err(domain.AgentError(
                        domain.AgentErrorKind.Timeout,
                        "model.timeout",
                        message,
                        retryable: !emitted.load(),
                        fallbackAllowed: !emitted.load(),
                        fields: [
                            domain.ErrorField("provider_id", provider.id),
                            domain.ErrorField("elapsed_ms", elapsedMillis.toString()),
                            domain.ErrorField("partial_stream", emitted.load().toString())
                        ]
                    ))
                } else {
                    domain.Result.Err(domain.AgentError(
                        domain.AgentErrorKind.Transport,
                        if (streaming && emitted.load()) {
                            "model.streaming_interrupted"
                        } else {
                            "model.transport_internal"
                        },
                        message,
                        retryable: !emitted.load(),
                        fallbackAllowed: !emitted.load(),
                        fields: [
                            domain.ErrorField("provider_id", provider.id),
                            domain.ErrorField("partial_stream", emitted.load().toString())
                        ]
                    ))
                }
            }
        } finally {
            client.close()
        }
    }

    public func cancel(requestId: String): domain.Result<Unit> {
        var selected: ?ActiveNativeRequest = None
        var client: ?OrosExchange = None
        activeLock.lock()
        try {
            for (item in active where item.requestId == requestId) {
                if (item.cancelled) { return domain.Result.Ok(()) }
                item.cancelled = true
                selected = Some(item)
                client = item.client
                break
            }
        } finally { activeLock.unlock() }
        if (let Some(exchange) <- client) {
            exchange.close()
        } else if (let Some(entry) <- selected) {
            entry.credentialLock.lock()
            try {
                if (entry.resolving) { return credentials.cancel(requestId) }
            } finally { entry.credentialLock.unlock() }
        }
        domain.Result.Ok(())
    }

    private func registerNative(entry: ActiveNativeRequest): domain.Result<Unit> {
        let requestId = entry.requestId
        activeLock.lock()
        try {
            for (item in active where item.requestId == requestId) {
                return domain.Result.Err(domain.AgentError(
                    domain.AgentErrorKind.InvalidInput,
                    "model.duplicate_request_id",
                    "a provider request with this request id is already active",
                    fields: [domain.ErrorField("request_id", requestId)]
                ))
            }
            active.add(entry)
            domain.Result.Ok(())
        } finally {
            activeLock.unlock()
        }
    }

    private func nativeCancelled(requestId: String): Bool {
        activeLock.lock()
        try {
            for (item in active where item.requestId == requestId) {
                return item.cancelled
            }
            false
        } finally {
            activeLock.unlock()
        }
    }

    private func finishNative(requestId: String): Unit {
        activeLock.lock()
        try {
            for (index in 0..active.size) {
                if (active[index].requestId == requestId) {
                    active.remove(at: index)
                    return
                }
            }
        } finally {
            activeLock.unlock()
        }
    }
}

func nativeProviderOrigin(value: String, allowInsecureHttp!: Bool = false): ?HttpOrigin {
    // Do not widen the accepted schemes or the explicit loopback allowlist.
    if (!value.startsWith("https://") && !value.startsWith("http://")) { return None }
    let origin = try { HttpOrigin.parse(value) } catch (_: HttpAssemblyException) { return None }
    if (origin.isSecure || allowInsecureHttp || ["localhost", "127.0.0.1", "[::1]"].contains(origin.host)) {
        return Some(origin)
    }
    None
}

private func redactNativeProviderText(value: String, apiKey: String): String {
    if (apiKey == "") { value } else { value.replace(apiKey, "[REDACTED]") }
}

func readNativeBody(stream: InputStream, streaming: Bool, chunks: (String) -> Unit): Array<Byte> {
    if (!streaming) {
        try {
            return readStreamToEnd(stream, maxBytes: NATIVE_PROVIDER_BODY_LIMIT)
        } catch (error: OrosIOException) {
            if (error.kind != IOErrorKind.LimitExceeded) { throw error }
            throw IllegalStateException("provider response exceeds 64 MiB")
        }
    }

    // llm4cj owns SSE semantics. Keep the exact bytes for replay, without a second growing line buffer.
    let output = ResponseBuffer()
    let buffer = Array<Byte>(8192, repeat: 0)
    var lineStart: Int64 = 0
    while (true) {
        let remaining = NATIVE_PROVIDER_BODY_LIMIT - output.length
        let count = stream.read(buffer[..min(buffer.size, remaining + 1)])
        if (count == 0) { break }
        if (count > remaining) { throw IllegalStateException("provider response exceeds 64 MiB") }
        let start = output.length
        output.append(ByteView(buffer).slice(0, count))
        for (index in 0..count where buffer[index] == b'\n') {
            let end = start + index + 1
            chunks(String.fromUtf8(output.view(start: lineStart, length: end - lineStart).toArray()))
            lineStart = end
        }
    }
    let bytes = output.takeArray()
    if (lineStart < bytes.size) { chunks(String.fromUtf8(bytes[lineStart..])) }
    bytes
}

private func cancelledNative<T>(requestId: String): domain.Result<T> {
    domain.Result.Err(domain.AgentError(
        domain.AgentErrorKind.Cancelled,
        "model.cancelled",
        "model request was cancelled",
        fields: [domain.ErrorField("request_id", requestId)]
    ))
}
