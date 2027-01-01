package model_adapters

import agent_domain as domain
import agent_ports as ports
import oros.json.*
import json_support.*
import llm4cj.*
import process4cj.*
import std.collection.*
import std.convert.*
import std.env.*
import std.fs.*
import std.io.*
import std.process.*
import std.sync.*
import std.time.*

public enum ProviderProtocol {
    Messages | Responses | Completions
}

public enum ProviderDialect {
    AnthropicMessages
    | DeepSeekMessages
    | DeepSeekResponses
    | OpenAiResponses
    | OpenAiChat
    | DeepSeekChat
    | GenericMessages
    | GenericChat
}

// Non-secret HTTP metadata owned by the provider runtime. Authentication is
// resolved separately and cannot be supplied through configurable headers.
public class ProviderHeader {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        let normalized = name.trimAscii().toAsciiLower()
        if (!validProviderHeaderName(normalized) || value.contains("\r") ||
            value.contains("\n") || value.contains("\"") || value.contains("\\") ||
            restrictedProviderHeader(normalized)) {
            throw IllegalArgumentException("provider default header is invalid or reserved")
        }
        this.name = normalized
        this.value = value.trimAscii()
    }
}

public class ProviderSpec {
    public let id: String
    public let provider: String
    public let protocol: ProviderProtocol
    public let model: String
    public let baseUrl: String
    public let apiKeyEnv: String
    public let allowInsecureHttp: Bool
    public let credentialFile: String
    public let timeoutMillis: Int64
    public let messagesFastMode: Bool
    public let dialect: ProviderDialect
    public let endpointMaxOutputTokens: ?Int64
    public let capabilities: domain.ModelCapabilities
    public let profileHeaders: Array<ProviderHeader>
    public let modelHeaders: Array<ProviderHeader>
    public let networkPolicy: domain.NetworkPolicy

    public init(
        id: String,
        protocol: ProviderProtocol,
        model: String,
        baseUrl: String,
        apiKeyEnv: String,
        allowInsecureHttp!: Bool = false,
        credentialFile!: String = "",
        timeoutMillis!: Int64 = 120000,
        provider!: String = "",
        messagesFastMode!: Bool = false,
        dialect!: ?ProviderDialect = None,
        endpointMaxOutputTokens!: ?Int64 = None,
        capabilities!: domain.ModelCapabilities = defaultProviderCapabilities(),
        profileHeaders!: Array<ProviderHeader> = [],
        modelHeaders!: Array<ProviderHeader> = [],
        networkPolicy!: ?domain.NetworkPolicy = None
    ) {
        if (id.trimAscii() == "") {
            throw IllegalArgumentException("provider id must not be empty")
        }
        if (model.trimAscii() == "") {
            throw IllegalArgumentException("provider model must not be empty")
        }
        if (baseUrl.trimAscii() == "") {
            throw IllegalArgumentException("provider base URL must not be empty")
        }
        if (apiKeyEnv.trimAscii() == "") {
            throw IllegalArgumentException("provider API key environment name must not be empty")
        }
        if (timeoutMillis < 0) {
            throw IllegalArgumentException("provider timeout must not be negative")
        }
        if (match (endpointMaxOutputTokens) {
            case Some(value) => value < 1
            case None => false
        }) {
            throw IllegalArgumentException("provider endpoint output limit must be positive")
        }
        this.id = id
        this.provider = if (provider.trimAscii() == "") { id } else { provider.trimAscii() }
        this.protocol = protocol
        this.model = model
        this.baseUrl = baseUrl.trimAscii().removeSuffix("/")
        this.allowInsecureHttp = allowInsecureHttp
        this.apiKeyEnv = apiKeyEnv
        this.credentialFile = credentialFile
        this.timeoutMillis = timeoutMillis
        this.messagesFastMode = messagesFastMode
        let normalizedDialect = match (dialect) {
            case Some(value) => value
            case None => match (protocol) {
                case ProviderProtocol.Messages => ProviderDialect.AnthropicMessages
                case ProviderProtocol.Responses => ProviderDialect.OpenAiResponses
                case ProviderProtocol.Completions => ProviderDialect.OpenAiChat
            }
        }
        if (!providerDialectMatchesProtocol(normalizedDialect, protocol)) {
            throw IllegalArgumentException("provider dialect is incompatible with its protocol")
        }
        this.dialect = normalizedDialect
        this.endpointMaxOutputTokens = endpointMaxOutputTokens
        this.capabilities = capabilities
        this.profileHeaders = profileHeaders
        this.modelHeaders = modelHeaders
        this.networkPolicy = match (networkPolicy) {
            case Some(value) => value
            case None => domain.NetworkPolicy(domain.NetworkPolicyMode.HostNetwork)
        }
    }

    public func endpoint(): String {
        match (protocol) {
            case ProviderProtocol.Messages => baseUrl + "/v1/messages"
            case ProviderProtocol.Responses => baseUrl + "/v1/responses"
            case ProviderProtocol.Completions => baseUrl + "/v1/chat/completions"
        }
    }
}

func providerDialectMatchesProtocol(
    dialect: ProviderDialect,
    protocol: ProviderProtocol
): Bool {
    match ((dialect, protocol)) {
        case (ProviderDialect.AnthropicMessages, ProviderProtocol.Messages) |
            (ProviderDialect.DeepSeekMessages, ProviderProtocol.Messages) |
            (ProviderDialect.GenericMessages, ProviderProtocol.Messages) |
            (ProviderDialect.DeepSeekResponses, ProviderProtocol.Responses) |
            (ProviderDialect.OpenAiResponses, ProviderProtocol.Responses) |
            (ProviderDialect.OpenAiChat, ProviderProtocol.Completions) |
            (ProviderDialect.DeepSeekChat, ProviderProtocol.Completions) |
            (ProviderDialect.GenericChat, ProviderProtocol.Completions) => true
        case _ => false
    }
}

func validProviderHeaderName(value: String): Bool {
    if (value == "") { return false }
    for (character in value.toRuneArray()) {
        if (!((character >= r'a' && character <= r'z') ||
            (character >= r'0' && character <= r'9') || character == r'-')) {
            return false
        }
    }
    true
}

func restrictedProviderHeader(value: String): Bool {
    value == "authorization" || value == "proxy-authorization" ||
        value == "x-api-key" || value == "cookie" || value == "set-cookie" ||
        value == "host" || value == "content-length"
}

func addOrReplaceProviderHeader(
    headers: ArrayList<ProviderHeader>,
    value: ProviderHeader
): Unit {
    for (index in 0..headers.size) {
        if (headers[index].name == value.name) {
            headers.remove(at: index)
            break
        }
    }
    headers.add(value)
}

func addOrMergeProviderHeader(
    headers: ArrayList<ProviderHeader>,
    value: ProviderHeader
): Unit {
    for (index in 0..headers.size) {
        if (headers[index].name == value.name) {
            // The wire encoder can already have supplied this protocol token.
            for (token in headers[index].value.split(",")) {
                if (token.trimAscii() == value.value) { return }
            }
            let merged = ProviderHeader(value.name, headers[index].value + "," + value.value)
            headers.remove(at: index)
            headers.add(merged)
            return
        }
    }
    headers.add(value)
}

// Precedence is profile < model < adapter request headers. Auth is appended
// by the transport after this merge and is never configurable.
public func effectiveProviderHeaders(
    provider: ProviderSpec,
    streaming: Bool
): Array<ProviderHeader> {
    let headers = ArrayList<ProviderHeader>()
    for (value in provider.profileHeaders) { addOrReplaceProviderHeader(headers, value) }
    for (value in provider.modelHeaders) { addOrReplaceProviderHeader(headers, value) }
    addOrReplaceProviderHeader(headers, ProviderHeader("content-type", "application/json"))
    addOrReplaceProviderHeader(headers, ProviderHeader(
        "accept", if (streaming) { "text/event-stream" } else { "application/json" }
    ))
    match (provider.protocol) {
        case ProviderProtocol.Messages =>
            addOrReplaceProviderHeader(headers, ProviderHeader("anthropic-version", "2023-06-01"))
            for (header in providerBetaHeaders(provider)) {
                match (header.indexOf(":")) {
                    case Some(separator) => if (separator > 0) {
                        addOrMergeProviderHeader(headers, ProviderHeader(
                            header[..separator], header[separator + 1..]
                        ))
                    }
                    case None => ()
                }
            }
        case _ => ()
    }
    headers.toArray()
}

public interface ProviderTransport {
    // Opt-in for transports that deliver the entire successful SSE response
    // through chunks and deliberately do not retain a second captured body.
    // Existing ports keep their replay behavior by default.
    func usesIncrementalStreamReply(): Bool { false }

    func post(
        provider: ProviderSpec,
        payload: String,
        streaming: Bool,
        requestId: String,
        chunks: (String) -> Unit
    ): domain.Result<String>

    func cancel(requestId: String): domain.Result<Unit> {
        let _ = requestId
        domain.Result.Ok(())
    }
}

// Credential resolution is separately cancellable so a request can be
// stopped before an HTTP client or subprocess exists.
public interface ProviderCredentialResolver {
    func resolve(provider: ProviderSpec, requestId: String): domain.Result<String>
    func cancel(requestId: String): domain.Result<Unit> {
        let _ = requestId
        domain.Result.Ok(())
    }
    func complete(requestId: String): Unit { let _ = requestId }
}

public class EnvironmentFileCredentialResolver <: ProviderCredentialResolver {
    private let cancelled = ArrayList<String>()
    private let lock = Mutex()

    public func resolve(provider: ProviderSpec, requestId: String): domain.Result<String> {
        if (credentialResolutionCancelled(requestId)) {
            return cancelledCredentialResolution(requestId)
        }
        defaultProviderCredential(provider)
    }

    public func cancel(requestId: String): domain.Result<Unit> {
        lock.lock()
        try {
            if (!cancelled.contains(requestId)) { cancelled.add(requestId) }
            domain.Result.Ok(())
        } finally { lock.unlock() }
    }

    public func complete(requestId: String): Unit {
        lock.lock()
        try {
            for (index in 0..cancelled.size) {
                if (cancelled[index] == requestId) {
                    cancelled.remove(at: index)
                    break
                }
            }
        } finally { lock.unlock() }
    }

    private func credentialResolutionCancelled(requestId: String): Bool {
        lock.lock()
        try { cancelled.contains(requestId) } finally { lock.unlock() }
    }
}

func cancelledCredentialResolution(requestId: String): domain.Result<String> {
    domain.Result.Err(domain.AgentError(
        domain.AgentErrorKind.Cancelled,
        "model.cancelled",
        "model request was cancelled during credential resolution",
        fields: [domain.ErrorField("request_id", requestId)]
    ))
}

// Production transport. Credentials are written to a mode-0600 curl config
// file and never appear in the child-process argument list.
public class CurlProviderTransport <: ProviderTransport {
    private let active = ArrayList<ActiveCurl>()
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
        try {
            let apiKey = match (credentials.resolve(provider, requestId)) {
                case domain.Result.Ok(value) => value
                case domain.Result.Err(error) => return domain.Result.Err(error)
            }
            if (apiKey.contains("\n") || apiKey.contains("\r") || apiKey.contains("\"")) {
                return domain.Result.Err(
                    domain.AgentError(
                        domain.AgentErrorKind.Configuration,
                        "model.invalid_api_key",
                        "provider API key contains unsafe header characters",
                        fields: [
                            domain.ErrorField(
                                "environment",
                                provider.apiKeyEnv
                            )
                        ]
                    )
                )
            }
            if (!exists(Path("target"))) {
                Directory.create("target", recursive: true)
            }
            let root = Directory.createTemp("target").toString()
            let requestPath = root + "/request.json"
            let configPath = root + "/curl.conf"
            let responseHeaderPath = root + "/response.headers"
            File.writeTo(requestPath, payload.toArray())
            File.writeTo(
                configPath,
                curlConfig(provider, apiKey, streaming).toArray()
            )
            let (chmodCode, _, _) = executeWithOutput(
                "chmod",
                ["600", configPath]
            )
            if (chmodCode != 0) {
                removeFile(configPath)
                return domain.Result.Err(
                    domain.AgentError(
                        domain.AgentErrorKind.PermissionDenied,
                        "model.credential_file_permissions",
                        "cannot protect temporary provider credential file"
                    )
                )
            }
            try {
                let arguments = ArrayList<String>()
                arguments.add("--silent")
                arguments.add("--show-error")
                arguments.add("--fail-with-body")
                appendCurlResponseCaptureArguments(arguments, responseHeaderPath)
                if (provider.timeoutMillis > 0) {
                    arguments.add("--max-time")
                    arguments.add(curlSeconds(provider.timeoutMillis))
                }
                arguments.add("--config")
                arguments.add(configPath)
                arguments.add("--data-binary")
                arguments.add("@" + requestPath)
                if (streaming) {
                    arguments.add("--no-buffer")
                }
                arguments.add(provider.endpoint())
                // Both streaming and captured requests must expose the same
                // cancellable SubProcess handle. The old executeWithOutput
                // path made non-streaming approval reviews impossible to stop.
                let (code, out, err) = executeStreaming(
                    arguments.toArray(),
                    if (streaming) { chunks } else { {_ => ()} },
                    {process => register(requestId, process)}
                )
                if (finish(requestId)) {
                    return domain.Result.Err(
                        domain.AgentError(
                            domain.AgentErrorKind.Cancelled,
                            "model.cancelled",
                            "model request was cancelled",
                            fields: [
                                domain.ErrorField(
                                    "request_id",
                                    requestId
                                )
                            ]
                        )
                    )
                }
                let body = String.fromUtf8(out)
                let responseHeaders = if (exists(Path(responseHeaderPath))) {
                    try {
                        String.fromUtf8(File.readFrom(responseHeaderPath))
                    } catch (_: Exception) {
                        ""
                    }
                } else {
                    ""
                }
                let processHttp = extractHttpStatus(String.fromUtf8(err))
                let http = HttpDiagnostic(
                    processHttp.status,
                    processHttp.diagnostic,
                    retryAfterMillis: max(processHttp.retryAfterMillis, extractRetryAfterHeader(responseHeaders))
                )
                if (code != 0) {
                    let diagnostic = (body + http.diagnostic).trimAscii()
                    return domain.Result.Err(
                        providerFailure(
                            code,
                            http.status,
                            diagnostic,
                            provider.id,
                            retryAfterMillis: http.retryAfterMillis
                        )
                    )
                }
                domain.Result.Ok(body)
            } finally {
                let _ = finish(requestId)
                let _ = removeIfExists(root, recursive: true)
            }
        } catch (error: Exception) {
            domain.Result.Err(
                domain.AgentError(
                    domain.AgentErrorKind.Transport,
                    "model.transport_internal",
                    error.message,
                    retryable: true,
                    fallbackAllowed: true
                )
            )
        } finally { credentials.complete(requestId) }
    }

    public func cancel(requestId: String): domain.Result<Unit> {
        let credentialCancellation = credentials.cancel(requestId)
        activeLock.lock()
        try {
            for (item in active where item.requestId == requestId) {
                item.cancelled = true
                try {
                    item.process.terminate(force: true)
                } catch (_: Exception) {}
                return domain.Result.Ok(())
            }
            credentialCancellation
        } finally {
            activeLock.unlock()
        }
    }

    private func register(requestId: String, process: SubProcess): Unit {
        activeLock.lock()
        try {
            active.add(ActiveCurl(requestId, process))
        } finally {
            activeLock.unlock()
        }
    }

    private func finish(requestId: String): Bool {
        activeLock.lock()
        try {
            for (index in 0..active.size) {
                if (active[index].requestId == requestId) {
                    let cancelled = active[index].cancelled
                    active.remove(at: index)
                    return cancelled
                }
            }
            false
        } finally {
            activeLock.unlock()
        }
    }
}

func appendCurlResponseCaptureArguments(arguments: ArrayList<String>, responseHeaderPath: String): Unit {
    arguments.add("--write-out")
    arguments.add("%{stderr}__AXYNDRA_HTTP_STATUS__:%{http_code}\\n")
    arguments.add("--dump-header")
    // Keep protocol headers out of stdout. Non-streaming model replies are
    // decoded directly as JSON; writing headers to stdout made successful
    // replies begin with `HTTP/...` and fail at JSON byte zero.
    arguments.add(responseHeaderPath)
}

func providerFailure(
    processCode: Int64,
    httpStatus: Int64,
    diagnostic: String,
    providerId: String,
    retryAfterMillis!: Int64 = 0
): domain.AgentError {
    let normalized = diagnostic.toAsciiLower()
    let message = if (diagnostic == "") {
        "provider transport failed"
    } else {
        diagnostic
    }
    let fields = if (retryAfterMillis > 0) {
        [
            domain.ErrorField("provider_id", providerId),
            domain.ErrorField(
                domain.RETRY_AFTER_MILLIS_FIELD,
                retryAfterMillis.toString()
            )
        ]
    } else {
        [domain.ErrorField("provider_id", providerId)]
    }
    if (httpStatus == 401 || httpStatus == 403) {
        return domain.AgentError(
            domain.AgentErrorKind.Authentication,
            "model.authentication",
            message,
            fields: fields
        )
    }
    if (httpStatus == 408 || httpStatus == 504 || processCode == 28) {
        return domain.AgentError(
            domain.AgentErrorKind.Timeout,
            "model.timeout",
            message,
            retryable: true,
            fallbackAllowed: true,
            fields: fields
        )
    }
    if (httpStatus == 429) {
        return domain.AgentError(
            domain.AgentErrorKind.RateLimited,
            "model.rate_limited",
            message,
            retryable: true,
            fallbackAllowed: true,
            fields: fields
        )
    }
    if (httpStatus >= 500 && httpStatus <= 599) {
        return domain.AgentError(
            domain.AgentErrorKind.Provider,
            "model.provider_error",
            message,
            retryable: true,
            fallbackAllowed: true,
            fields: fields
        )
    }
    if (processCode == 22) {
        if (normalized.contains("context_length") || normalized.contains("context window") || normalized.contains(
            "maximum context")) {
            return domain.AgentError(
                domain.AgentErrorKind.BudgetExceeded,
                "model.context_exceeded",
                message,
                fields: fields
            )
        }
        if (normalized.contains("rate_limit") || normalized.contains("too many requests")) {
            return domain.AgentError(
                domain.AgentErrorKind.RateLimited,
                "model.rate_limited",
                message,
                retryable: true,
                fallbackAllowed: true,
                fields: fields
            )
        }
        if (normalized.contains("authentication") || normalized.contains("invalid_api_key") || normalized.contains(
            "unauthorized")) {
            return domain.AgentError(
                domain.AgentErrorKind.Authentication,
                "model.authentication",
                message,
                fields: fields
            )
        }
        return domain.AgentError(
            domain.AgentErrorKind.Provider,
            "model.provider_error",
            message,
            retryable: true,
            fallbackAllowed: true,
            fields: fields
        )
    }
    domain.AgentError(
        domain.AgentErrorKind.Transport,
        "model.transport",
        message,
        retryable: true,
        fallbackAllowed: true,
        fields: fields
    )
}

class HttpDiagnostic {
    let status: Int64
    let diagnostic: String
    let retryAfterMillis: Int64

    init(status: Int64, diagnostic: String, retryAfterMillis!: Int64 = 0) {
        this.status = status
        this.diagnostic = diagnostic
        this.retryAfterMillis = retryAfterMillis
    }
}

func extractHttpStatus(stderr: String): HttpDiagnostic {
    let marker = "__AXYNDRA_HTTP_STATUS__:"
    var status: Int64 = 0
    var diagnostic = ""
    var retryAfter: Int64 = 0
    for (line in stderr.split("\n")) {
        let trimmed = line.trimAscii()
        if (trimmed.startsWith(marker)) {
            let authored = trimmed[marker.size..].trimAscii()
            try {
                status = Int64.parse(authored)
            } catch (_: Exception) {
                status = 0
            }
        } else if (trimmed.toAsciiLower().startsWith("retry-after:")) {
            let value = trimmed[12..].trimAscii()
            retryAfter = parseRetryAfter(value)
        } else if (trimmed != "") {
            if (diagnostic != "") {
                diagnostic += "\n"
            }
            diagnostic += line
        }
    }
    HttpDiagnostic(status, diagnostic, retryAfterMillis: retryAfter)
}

// Retry backoff parameters matching OMP's provider retry policy:
// 0.5s * 2^n exponential backoff, capped at 8s, with up to 25% jitter.
const BASE_RETRY_DELAY_MILLIS: Int64 = 500
const MAX_RETRY_DELAY_MILLIS: Int64 = 8000
const MAX_RETRY_ATTEMPTS: Int64 = 64

func extractRetryAfterHeader(headers: String): Int64 {
    clampRetryDelay(extractRetryAfterMillis(headers, currentEpochMillis()))
}

func parseRetryAfter(value: String): Int64 {
    clampRetryDelay(parseRetryAfterMillis(value, currentEpochMillis()))
}

func currentEpochMillis(): Int64 {
    DateTime.nowUTC().toUnixTimeStamp().toMilliseconds()
}

func clampRetryDelay(value: ?Int64): Int64 {
    match (value) {
        case Some(found) => if (found > MAX_RETRY_DELAY_MILLIS) {
            MAX_RETRY_DELAY_MILLIS
        } else {
            found
        }
        case None => 0
    }
}

func curlSeconds(milliseconds: Int64): String {
    let seconds = milliseconds / 1000
    let remainder = milliseconds % 1000
    var fraction = remainder.toString()
    while (fraction.size < 3) {
        fraction = "0" + fraction
    }
    seconds.toString() + "." + fraction
}

class ActiveCurl {
    let requestId: String
    let process: SubProcess
    var cancelled: Bool = false

    init(requestId: String, process: SubProcess) {
        this.requestId = requestId
        this.process = process
    }
}

func executeStreaming(
    arguments: Array<String>,
    chunks: (String) -> Unit,
    started: (SubProcess) -> Unit
): (Int64, Array<Byte>, Array<Byte>) {
    let process = launch(
        "curl",
        arguments,
        stdOut: ProcessRedirect.Pipe,
        stdErr: ProcessRedirect.Pipe
    )
    started(process)
    let budget = BoundedOutputBudget(67108864)
    let errorFuture = spawn { readBounded(process.stdErrPipe, budget) }
    let output = ArrayList<Byte>()
    let line = ArrayList<Byte>()
    let buffer = Array<Byte>(8192, repeat: 0)
    while (true) {
        let count = process.stdOutPipe.read(buffer)
        if (count <= 0) {
            break
        }
        let accepted = budget.claim(count)
        for (index in 0..accepted) {
            let byte = buffer[index]
            output.add(byte)
            line.add(byte)
            if (byte == b'\n') {
                chunks(String.fromUtf8(line.toArray()))
                line.clear()
            }
        }
        if (accepted < count) {
            try { process.terminate(force: true) } catch (_: Exception) {}
            break
        }
    }
    if (!line.isEmpty()) {
        chunks(String.fromUtf8(line.toArray()))
    }
    let code = process.wait()
    let errors = errorFuture.get()
    if (budget.wasTruncated()) { throw IllegalStateException("provider response exceeds 64 MiB") }
    (code, output.toArray(), errors)
}

func providerProtocolName(protocol: ProviderProtocol): String {
    match (protocol) {
        case ProviderProtocol.Messages => "messages"
        case ProviderProtocol.Responses => "responses"
        case ProviderProtocol.Completions => "chat_completions"
    }
}

// The vendor stream uses compound locations (choice/tool/content/output).
// Project them to unique bounded Domain block ids for this request. A Tool
// start is block-begin evidence even when the codec omits its redundant
// ContentBlockStarted event. Duplicate explicit begins and unmatched ends
// still fail; neither terminal evidence nor Tool completion is invented.
class ProviderProjectedBlock {
    let index: Int64
    let kind: String
    var explicitBegin: Bool
    var completed = false
    init(index: Int64, kind: String, explicitBegin: Bool) {
        this.index = index; this.kind = kind; this.explicitBegin = explicitBegin
    }
}

class ProviderStreamBlocks {
    private let entries = HashMap<String, ProviderProjectedBlock>()
    private let order = ArrayList<String>()
    private let used = HashSet<Int64>()

    func begin(identity: LlmWireEventIdentity, kind: String, explicitBegin: Bool,
        events: domain.ModelEventSink): Unit {
        let key = streamIdentityKey(identity)
        match (entries.get(key)) {
            case Some(block) =>
                if (block.completed || block.kind != kind || (explicitBegin && block.explicitBegin)) { invalid() }
                if (explicitBegin) { block.explicitBegin = true }
                return
            case None => ()
        }
        if (entries.size >= 4096) { invalid() }
        var index = streamIdentityIndex(identity)
        if (index < 0 || index > 4095) { invalid() }
        if (used.contains(index)) {
            index = 0
            while (used.contains(index) && index <= 4095) { index++ }
            if (index > 4095) { invalid() }
        }
        used.add(index); entries[key] = ProviderProjectedBlock(index, kind, explicitBegin)
        order.add(key)
        events(domain.ModelEvent.ProviderProgress(domain.ProviderStreamEvent.ContentBlockStarted(index, kind)))
    }

    func end(identity: LlmWireEventIdentity, kind: String, events: domain.ModelEventSink): Unit {
        let block = match (entries.get(streamIdentityKey(identity))) {
            case Some(value) => value; case None => invalid(); throw IllegalStateException("unreachable")
        }
        if (block.completed || block.kind != kind) { invalid() }
        block.completed = true
        events(domain.ModelEvent.ProviderProgress(domain.ProviderStreamEvent.ContentBlockCompleted(block.index, kind)))
    }

    // Chat ends its whole choice rather than each Tool block. Close only
    // already observed starts backed by complete arguments in the codec's
    // validated terminal reply, before emitting that terminal. Incomplete
    // calls fail with observed usage and cannot produce a canonical Decision.
    func completeTools(reply: LlmWireReply, calls: ?HashMap<String, String>, events: domain.ModelEventSink): Unit {
        for (key in order) {
            let block = entries.get(key).getOrThrow()
            if (block.completed) { continue }
            let callId: ?String = match (calls) {
                case Some(values) => values.get(key)
                case None => None
            }
            var complete = false
            for (value in reply.blocks) {
                if (let LlmWireOutputBlock.ToolCall(call) <- value) {
                    if (callId == Some(call.callId)) {
                        match (call.arguments) { case LlmWireToolArguments.Complete(_) => complete = true; case _ => () }
                    }
                }
            }
            if (block.kind != "tool_call" || !complete || callId.isNone()) {
                throw LlmWireError(LlmWireErrorKind.InvalidWire, "model.stream_tool_terminal_incomplete",
                    "provider terminal does not complete an observed Tool", usage: Some(reply.usage))
            }
            block.completed = true
            events(domain.ModelEvent.ProviderProgress(domain.ProviderStreamEvent.ContentBlockCompleted(block.index, block.kind)))
            events(domain.ModelEvent.ToolCallCompleted(callId.getOrThrow()))
        }
    }

    private func invalid(): Unit {
        throw LlmWireError(LlmWireErrorKind.InvalidWire, "model.stream_block_order", "provider block event order is invalid")
    }
}

func emitLlmWireEvent(
    event: LlmWireEvent,
    protocol: ProviderProtocol,
    events: domain.ModelEventSink,
    blocks: ProviderStreamBlocks,
    toolCallIds!: ?HashMap<String, String> = None
): Unit {
    match (event) {
        case LlmWireEvent.StreamStarted(_, _) => events(domain.ModelEvent.ProviderProgress(
            domain.ProviderStreamEvent.StreamStarted(terminalEventKind(protocol))
        ))
        case LlmWireEvent.ContentBlockStarted(kind, identity) =>
            blocks.begin(identity, streamBlockKindName(kind), true, events)
        case LlmWireEvent.TextDelta(text, _) => events(domain.ModelEvent.TextDelta(text))
        case LlmWireEvent.ReasoningDelta(text, _) => events(domain.ModelEvent.ReasoningDelta(text))
        case LlmWireEvent.RefusalDelta(text, _) => events(domain.ModelEvent.TextDelta(text))
        case LlmWireEvent.CitationAdded(_, _) => ()
        case LlmWireEvent.RefusalObserved(_) => ()
        case LlmWireEvent.ToolCallStarted(identity) =>
            blocks.begin(identity.location, "tool_call", false, events)
            match (toolCallIds) {
                case Some(values) => values[streamIdentityKey(identity.location)] = identity.callId
                case None => ()
            }
            events(domain.ModelEvent.ToolCallStarted(identity.callId, identity.name))
        case LlmWireEvent.ToolArgumentsDelta(text, identity) =>
            events(domain.ModelEvent.ToolArgumentsDelta(identity.callId, text))
        case LlmWireEvent.ContentBlockCompleted(kind, identity) =>
            blocks.end(identity, streamBlockKindName(kind), events)
            if (let LlmWireStreamBlockKind.ToolCall <- kind) {
                match (toolCallIds) {
                    case Some(values) => match (values.get(streamIdentityKey(identity))) {
                        case Some(callId) => events(domain.ModelEvent.ToolCallCompleted(callId))
                        case None => ()
                    }
                    case None => ()
                }
            }
        case LlmWireEvent.UsageUpdated(usage) =>
            let input = providerInputUsageTotal(protocol, usage)
            let output = optionalUsageValue(usage.outputTokens)
            events(domain.ModelEvent.ProviderProgress(
                domain.ProviderStreamEvent.UsageDelta(input, output)
            ))
        case LlmWireEvent.ChoiceCompleted(_, _) => ()
        case LlmWireEvent.TerminalObserved(terminal) => match (terminal) {
            case LlmWireTerminal.Completed(reply) =>
                blocks.completeTools(reply, toolCallIds, events)
                let input = providerInputUsageTotal(protocol, reply.usage)
                let output = optionalUsageValue(reply.usage.outputTokens)
                events(domain.ModelEvent.UsageUpdated(input, output))
                events(domain.ModelEvent.ProviderProgress(
                    domain.ProviderStreamEvent.UsageCompleted(input, output)
                ))
                events(domain.ModelEvent.ProviderProgress(
                    domain.ProviderStreamEvent.MessageTerminalObserved(
                        domain.TerminalEvidence(
                            providerProtocolName(protocol),
                            terminalEventKind(protocol),
                            rawStopReason: reply.rawStopReason,
                            messageTerminalObserved: true,
                            adapterVersion: "llm4cj-wire-v2"
                        )
                    )
                ))
            case LlmWireTerminal.ProviderFailed(failure) => events(domain.ModelEvent.ProviderProgress(
                domain.ProviderStreamEvent.ProviderError(failure.message)
            ))
            case LlmWireTerminal.Cancelled(_) => ()
        }
        case LlmWireEvent.ProviderFailure(failure) => events(domain.ModelEvent.ProviderProgress(
            domain.ProviderStreamEvent.ProviderError(failure.message)
        ))
    }
}

func streamIdentityKey(value: LlmWireEventIdentity): String {
    optionalIdentityIndex(value.blockIndex) + ":" +
        optionalIdentityIndex(value.choiceIndex) + ":" +
        optionalIdentityIndex(value.toolCallIndex) + ":" +
        optionalIdentityIndex(value.outputIndex) + ":" +
        optionalIdentityIndex(value.contentIndex) + ":" +
        optionalIdentityIndex(value.summaryIndex)
}

func optionalIdentityIndex(value: ?Int64): String {
    match (value) { case Some(index) => index.toString(); case None => "" }
}

func streamIdentityIndex(value: LlmWireEventIdentity): Int64 {
    match (value.blockIndex) {
        case Some(index) => index
        case None => match (value.outputIndex) {
            case Some(index) => index
            case None => 0
        }
    }
}

func streamBlockKindName(value: LlmWireStreamBlockKind): String {
    match (value) {
        case LlmWireStreamBlockKind.Text => "text"
        case LlmWireStreamBlockKind.Reasoning => "reasoning"
        case LlmWireStreamBlockKind.Refusal => "refusal"
        case LlmWireStreamBlockKind.ToolCall => "tool_call"
    }
}

func terminalEventKind(protocol: ProviderProtocol): String {
    match (protocol) {
        case ProviderProtocol.Messages => "message_stop"
        case ProviderProtocol.Responses => "response.completed"
        case ProviderProtocol.Completions => "finish_reason"
    }
}

// A request owns one incremental decoder for the whole SSE byte stream.
// Callback errors stay local. Existing transports normalize by captured-body
// replay; opt-in transports reuse this exact decoder terminal/error, including
// partial usage, through the same decodeProviderReply normalization.
class ProviderStreamProjection {
    private let decoder: LlmWireStreamDecoder
    private let protocol: ProviderProtocol
    private let events: domain.ModelEventSink
    private let toolCallIds = HashMap<String, String>()
    private let blocks = ProviderStreamBlocks()
    private var failed: Bool = false
    private var failure: ?LlmWireError = None
    private var terminal: ?LlmWireTerminal = None
    private var finished = false

    init(codec: LlmWireCodec, protocol: ProviderProtocol, events: domain.ModelEventSink) {
        this.decoder = codec.newStreamDecoder()
        this.protocol = protocol
        this.events = events
    }

    func push(chunk: String): Unit {
        if (failed) { return }
        try {
            match (decoder.push(chunk)) {
                case LlmWireResult.Ok(update) => emit(update)
                case LlmWireResult.Err(error) => failed = true; failure = Some(error)
            }
        } catch (error: LlmWireError) {
            failed = true; failure = Some(error)
        } catch (_: Exception) {
            failed = true
        }
    }

    func finish(): Unit {
        if (finished) { return }
        finished = true
        if (failed) { return }
        try {
            match (decoder.finish()) {
                case LlmWireResult.Ok(update) => emit(update)
                case LlmWireResult.Err(error) => failed = true; failure = Some(error)
            }
        } catch (error: LlmWireError) {
            failed = true; failure = Some(error)
        } catch (_: Exception) {
            failed = true
        }
    }

    func completedReply(): LlmWireReply {
        finish()
        match (failure) { case Some(error) => throw error; case None => () }
        if (failed) { throw LlmWireError(LlmWireErrorKind.InvalidWire,
            "model.stream_callback_failed", "provider stream callback failed") }
        match (terminal) {
            case Some(value) => completedWireReply(value)
            case None => throw LlmWireError(LlmWireErrorKind.InvalidWire,
                "llm.stream_terminal_missing", "provider stream ended without a terminal response")
        }
    }

    private func emit(update: LlmWireStreamUpdate): Unit {
        match (update.terminal) { case Some(value) => terminal = Some(value); case None => () }
        for (event in update.events) {
            emitLlmWireEvent(event, protocol, events, blocks, toolCallIds: Some(toolCallIds))
        }
    }
}

public class ProviderModelPort <: ports.ModelPort {
    private let provider: ProviderSpec
    private let transport: ProviderTransport

    public init(provider: ProviderSpec, transport: ProviderTransport) {
        this.provider = provider
        this.transport = transport
    }

    public func transcriptSnapshot(request: domain.ModelRequest): ?String {
        try {
            let wire = toLlmWireRequest(request, provider.dialect, provider.id)
            match (wire.transcript.snapshot()) {
                case LlmWireResult.Ok(value) => Some(value)
                case LlmWireResult.Err(_) => None
            }
        } catch (_: Exception) {
            None
        }
    }

    public func validateTranscriptSnapshot(snapshot: String): Bool {
        match (LlmWireTranscript.restore(snapshot)) {
            case LlmWireResult.Ok(_) => true
            case LlmWireResult.Err(_) => false
        }
    }

    public func execute(
        request: domain.ModelRequest,
        events: domain.ModelEventSink
    ): domain.Result<domain.ModelReply> {
        let messagesProtocol = match (provider.protocol) {
            case ProviderProtocol.Messages => true
            case _ => false
        }
        let messagesFast = messagesProtocol &&
            provider.provider.toAsciiLower() == "anthropic" &&
            request.serviceTier == "priority"
        if (messagesProtocol &&
            request.serviceTier != "" && !messagesFast) {
            return domain.Result.Err(domain.AgentError(
                domain.AgentErrorKind.InvalidInput,
                "model.service_tier_unsupported",
                "Messages fast mode requires the explicit Anthropic priority tier",
                fields: [
                    domain.ErrorField("provider_id", provider.id),
                    domain.ErrorField("service_tier", request.serviceTier)
                ]
            ))
        }
        let normalized = domain.ModelRequest(
            if (request.model.trimAscii() == "") {
                provider.model
            } else {
                request.model
            },
            request.messages,
            system: request.system,
            tools: request.tools,
            thinking: request.thinking,
            maxOutputTokens: request.maxOutputTokens,
            wireMaxOutputTokens: request.wireMaxOutputTokens,
            streaming: request.streaming,
            parallelToolCalls: request.parallelToolCalls,
            requestId: request.requestId,
            serviceTier: request.serviceTier,
            cachePolicy: request.cachePolicy,
            toolChoice: request.toolChoice,
            structuredOutput: request.structuredOutput,
            cacheKey: request.cacheKey,
            transportHardTimeoutMillis: request.transportHardTimeoutMillis,
            resolvedPolicy: request.resolvedPolicy
        )
        match (provider.capabilities.validate(normalized)) {
            case domain.Result.Ok(_) => ()
            case domain.Result.Err(error) => return domain.Result.Err(error)
        }
        match (validateModelRequestContent(normalized)) {
            case domain.Result.Ok(_) => ()
            case domain.Result.Err(error) => return domain.Result.Err(error)
        }
        let codec = codecForDialect(
            provider.dialect,
            normalized.model,
            provider.provider,
            llmWireCapabilities(
                provider.capabilities,
                request: Some(normalized),
                dialect: Some(provider.dialect)
            )
        )
        let encoded = try {
            materializeProviderRequest(
                codec,
                normalized,
                messagesFast,
                provider.id,
                dialect: provider.dialect
            )
        } catch (error: Exception) {
            return domain.Result.Err(domain.AgentError(
                domain.AgentErrorKind.InvalidInput,
                "model.request_materialization_failed",
                error.message,
                retryable: false,
                fallbackAllowed: false,
                fields: [domain.ErrorField("provider_id", provider.id)]
            ))
        }
        // A streaming Core request with no attempt hard deadline is governed
        // by Core's idle watchdog and Run wall budget. Non-streaming/direct
        // callers retain the configured provider timeout.
        let transportTimeout = if (request.streaming && request.resolvedPolicy.isSome() &&
            request.transportHardTimeoutMillis == 0) {
            0
        } else {
            max(provider.timeoutMillis, request.transportHardTimeoutMillis)
        }
        let requestHeaders = ArrayList<ProviderHeader>()
        for (header in provider.modelHeaders) { addOrReplaceProviderHeader(requestHeaders, header) }
        for (header in encoded.headers) { addOrReplaceProviderHeader(requestHeaders, header) }
        let wireProvider = ProviderSpec(
            provider.id,
            provider.protocol,
            provider.model,
            provider.baseUrl,
            provider.apiKeyEnv,
            credentialFile: provider.credentialFile,
            timeoutMillis: transportTimeout,
            provider: provider.provider,
            messagesFastMode: messagesFast,
            dialect: Some(provider.dialect),
            endpointMaxOutputTokens: provider.endpointMaxOutputTokens,
            capabilities: provider.capabilities,
            profileHeaders: provider.profileHeaders,
            allowInsecureHttp: provider.allowInsecureHttp,
            modelHeaders: requestHeaders.toArray(),
            networkPolicy: Some(provider.networkPolicy)
        )
        let projection: ?ProviderStreamProjection = if (request.streaming) {
            Some(ProviderStreamProjection(codec, provider.protocol, events))
        } else {
            None
        }
        let streamEvents = if (request.streaming) {
            {
                chunk: String => match (projection) {
                    case Some(value) => value.push(chunk)
                    case None => ()
                }
            }
        } else {
            {_: String => ()}
        }
        match (transport.post(
            wireProvider,
            encoded.body,
            request.streaming,
            request.requestId,
            streamEvents
        )) {
            case domain.Result.Err(error) => domain.Result.Err(
                normalizeProviderAttemptFailure(error)
            )
            case domain.Result.Ok(body) =>
                if (request.streaming) {
                    match (projection) {
                        case Some(value) => value.finish()
                        case None => ()
                    }
                    try { events(domain.ModelEvent.ProviderProgress(
                        domain.ProviderStreamEvent.StreamTransportClosed
                    )) } catch (_: Exception) {}
                }
                let reply = decodeProviderReply(
                    provider,
                    body,
                    request.streaming,
                    if (request.streaming) {
                        {_ => ()}
                    } else {
                        events
                    },
                    request.structuredOutput,
                    streamProjection: if (request.streaming && transport.usesIncrementalStreamReply()) { projection } else { None }
                )
                if (request.streaming && reply.isOk()) {
                    events(domain.ModelEvent.Completed)
                }
                reply
        }
    }

    public func cancel(requestId: String): domain.Result<Unit> {
        transport.cancel(requestId)
    }
}

func normalizeProviderAttemptFailure(error: domain.AgentError): domain.AgentError {
    if (error.attemptFailure.isSome()) { return error }
    let kind: ?domain.AttemptFailureKind = match (error.kind) {
        case domain.AgentErrorKind.Timeout => Some(
            domain.AttemptFailureKind.ProviderTransportError
        )
        case domain.AgentErrorKind.Transport => Some(
            domain.AttemptFailureKind.ProviderTransportError
        )
        case domain.AgentErrorKind.Protocol => Some(
            domain.AttemptFailureKind.ProviderProtocolError
        )
        case domain.AgentErrorKind.Cancelled => Some(
            domain.AttemptFailureKind.UserCancelled
        )
        case _ => None
    }
    match (kind) {
        case None => error
        case Some(value) => domain.AgentError(
            error.kind, error.code, error.message,
            retryable: error.retryable,
            fallbackAllowed: error.fallbackAllowed,
            fields: error.fields,
            attemptFailure: Some(domain.AttemptFailure(value))
        )
    }
}

public func defaultProviderCapabilities(): domain.ModelCapabilities {
    domain.ModelCapabilities(
        toolCalling: true,
        parallelToolCalling: true,
        reasoning: true,
        vision: false,
        // ProviderSpec cannot infer these model/endpoint-specific features.
        // Product and SDK composition roots must opt in with real catalog
        // metadata rather than treating protocol compatibility as capability.
        structuredOutput: false,
        promptCache: false,
        contextWindowTokens: 1000000,
        maxOutputTokens: 200000
    )
}

public class LifecycleModelPort <: ports.ModelPort {
    private let primary: ports.ModelPort
    private let fallback: ports.ModelPort
    private let maxAttempts: Int64

    public init(
        primary: ports.ModelPort,
        fallback: ports.ModelPort,
        maxAttempts!: Int64 = 3
    ) {
        if (maxAttempts < 1) {
            throw IllegalArgumentException("model max attempts must be positive")
        }
        this.primary = primary
        this.fallback = fallback
        this.maxAttempts = maxAttempts
    }

    public func execute(
        request: domain.ModelRequest,
        events: domain.ModelEventSink
    ): domain.Result<domain.ModelReply> {
        let primaryResult = executeWithRetry(primary, request, events)
        match (primaryResult) {
            case domain.Result.Ok(reply) => domain.Result.Ok(reply)
            case domain.Result.Err(error) =>
                if (error.fallbackAllowed) {
                    executeWithRetry(fallback, request, events)
                } else {
                    domain.Result.Err(error)
                }
        }
    }

    private func executeWithRetry(
        port: ports.ModelPort,
        request: domain.ModelRequest,
        events: domain.ModelEventSink
    ): domain.Result<domain.ModelReply> {
        var attempt: Int64 = 1
        while (attempt <= maxAttempts) {
            let result = port.execute(request, events)
            match (result) {
                case domain.Result.Ok(reply) => return domain.Result.Ok(reply)
                case domain.Result.Err(error) =>
                    if (!error.retryable || attempt == maxAttempts) {
                        return domain.Result.Err(error)
                    }
            }
            attempt += 1
        }
        domain.Result.Err(
            domain.AgentError(
                domain.AgentErrorKind.Internal,
                "model.retry_exhausted",
                "model retry loop exhausted without a result"
            )
        )
    }
}

public class RetryControl {
    private let lock = Mutex()
    private var enabled = true
    private let aborted = ArrayList<String>()

    public init(enabled!: Bool = true) {
        this.enabled = enabled
    }

    public func setEnabled(value: Bool): Unit {
        lock.lock()
        try {
            enabled = value
        } finally {
            lock.unlock()
        }
    }

    public func isEnabled(): Bool {
        lock.lock()
        try {
            enabled
        } finally {
            lock.unlock()
        }
    }

    public func begin(requestId: String): Unit {
        lock.lock()
        try {
            removeRequest(aborted, requestId)
        } finally {
            lock.unlock()
        }
    }

    public func abort(requestId: String): Unit {
        lock.lock()
        try {
            if (!containsRequest(aborted, requestId)) {
                aborted.add(requestId)
            }
        } finally {
            lock.unlock()
        }
    }

    public func shouldRetry(requestId: String): Bool {
        lock.lock()
        try {
            enabled && !containsRequest(aborted, requestId)
        } finally {
            lock.unlock()
        }
    }

    public func finish(requestId: String): Unit {
        lock.lock()
        try {
            removeRequest(aborted, requestId)
        } finally {
            lock.unlock()
        }
    }

    private func containsRequest(
        values: ArrayList<String>,
        requestId: String
    ): Bool {
        for (value in values where value == requestId) {
            return true
        }
        false
    }

    private func removeRequest(
        values: ArrayList<String>,
        requestId: String
    ): Unit {
        for (index in 0..values.size) {
            if (values[index] == requestId) {
                values.remove(at: index)
                return
            }
        }
    }
}

func retryAfterMillis(error: domain.AgentError): Int64 {
    match (domain.retryAfterMillisField(error)) {
        case Some(value) =>
            let parsed = try {
                Int64.parse(value)
            } catch (_: Exception) {
                0
            }
            min(max(0, parsed), MAX_RETRY_DELAY_MILLIS)
        case None => 0
    }
}

public interface RetryJitterSource {
    // Return an offset in milliseconds. Implementations must keep the offset
    // within the caller's configured jitter window.
    func offsetMillis(backoffMillis: Int64): Int64
}

public class SecureRetryJitterSource <: RetryJitterSource {
    private let lock = Mutex()
    private let randomBytes = Array<Byte>(8, repeat: 0)

    public init() {}

    public func offsetMillis(backoffMillis: Int64): Int64 {
        if (backoffMillis <= 0) { return 0 }
        let quarter = backoffMillis / 4
        let span = quarter * 2 + 1
        lock.lock()
        try {
            fillSecureRandom(randomBytes)
            var value: UInt64 = 0
            for (byte in randomBytes) {
                value = (value << 8) | UInt64(UInt8(byte))
            }
            Int64(value % UInt64(span)) - quarter
        } finally { lock.unlock() }
    }
}

public interface RetryDelaySleeper {
    func sleepMillis(delayMillis: Int64): Unit
}

public class SystemRetryDelaySleeper <: RetryDelaySleeper {
    public init() {}

    public func sleepMillis(delayMillis: Int64): Unit {
        if (delayMillis > 0) {
            sleep(Duration.millisecond * delayMillis)
        }
    }
}

public class RetryingModelPort <: ports.ModelPort {
    private let inner: ports.ModelPort
    private let control: RetryControl
    private let maxAttempts: Int64
    private let jitter: RetryJitterSource
    private let sleeper: RetryDelaySleeper

    public init(
        inner: ports.ModelPort,
        control: RetryControl,
        maxAttempts!: Int64 = 3,
        jitter!: RetryJitterSource = SecureRetryJitterSource(),
        sleeper!: RetryDelaySleeper = SystemRetryDelaySleeper()
    ) {
        if (maxAttempts < 1 || maxAttempts > MAX_RETRY_ATTEMPTS) {
            throw IllegalArgumentException(
                "model max attempts must be between 1 and " +
                    MAX_RETRY_ATTEMPTS.toString()
            )
        }
        this.inner = inner
        this.control = control
        this.maxAttempts = maxAttempts
        this.jitter = jitter
        this.sleeper = sleeper
    }

    public func execute(
        request: domain.ModelRequest,
        events: domain.ModelEventSink
    ): domain.Result<domain.ModelReply> {
        control.begin(request.requestId)
        try {
            var attempt: Int64 = 1
            while (attempt <= maxAttempts) {
                let result = inner.execute(request, events)
                match (result) {
                    case domain.Result.Ok(reply) => return domain.Result.Ok(reply)
                    case domain.Result.Err(error) =>
                        if (!error.retryable || attempt == maxAttempts || !control.shouldRetry(request.requestId)) {
                            return domain.Result.Err(error)
                        }
                        // Exponential backoff with up to 25% jitter, honoring
                        // a server-suggested retry-after hint when present.
                        let serverDelay = retryAfterMillis(error)
                        let backoffMillis = exponentialBackoffMillis(attempt)
                        let jitteredBackoff = min(
                            MAX_RETRY_DELAY_MILLIS,
                            max(
                                0,
                                backoffMillis + jitter.offsetMillis(backoffMillis)
                            )
                        )
                        let delay = min(
                            MAX_RETRY_DELAY_MILLIS,
                            max(serverDelay, jitteredBackoff)
                        )
                        sleeper.sleepMillis(delay)
                        if (!control.shouldRetry(request.requestId)) {
                            return domain.Result.Err(error)
                        }
                }
                attempt += 1
            }
            domain.Result.Err(
                domain.AgentError(
                    domain.AgentErrorKind.Internal,
                    "model.retry_exhausted",
                    "model retry loop exhausted without a result"
                )
            )
        } finally {
            control.finish(request.requestId)
        }
    }

    public func cancel(requestId: String): domain.Result<Unit> {
        control.abort(requestId)
        inner.cancel(requestId)
    }
}

func exponentialBackoffMillis(attempt: Int64): Int64 {
    var delay = BASE_RETRY_DELAY_MILLIS
    var remaining = max(0, attempt - 1)
    while (remaining > 0 && delay < MAX_RETRY_DELAY_MILLIS) {
        if (delay > MAX_RETRY_DELAY_MILLIS / 2) {
            return MAX_RETRY_DELAY_MILLIS
        }
        delay *= 2
        remaining -= 1
    }
    min(delay, MAX_RETRY_DELAY_MILLIS)
}

public func providerModelPort(
    provider: ProviderSpec,
    transport!: ProviderTransport = NativeProviderTransport()
): ports.ModelPort {
    ProviderModelPort(provider, transport)
}

func toLlmWireReasoningEffort(level: domain.ThinkingLevel): LlmWireReasoningEffort {
    match (level) {
        case domain.ThinkingLevel.Off => LlmWireReasoningEffort.ProviderDefault
        case domain.ThinkingLevel.Minimal => LlmWireReasoningEffort.Minimal
        case domain.ThinkingLevel.Low => LlmWireReasoningEffort.Low
        case domain.ThinkingLevel.Medium => LlmWireReasoningEffort.Medium
        case domain.ThinkingLevel.High => LlmWireReasoningEffort.High
        case domain.ThinkingLevel.XHigh => LlmWireReasoningEffort.XHigh
        case domain.ThinkingLevel.Max => LlmWireReasoningEffort.Max
    }
}

class WireThinkingSelection {
    let mode: LlmWireThinkingMode
    let effort: LlmWireReasoningEffort
    init(mode: LlmWireThinkingMode, effort!: LlmWireReasoningEffort = LlmWireReasoningEffort.ProviderDefault) {
        this.mode = mode
        this.effort = effort
    }
}

func disabledThinkingSelection(dialect: ProviderDialect): WireThinkingSelection {
    match (dialect) {
        // OpenAI Responses represents the absence of reasoning controls by
        // omitting both fields; it has no explicit disabled mode.
        case ProviderDialect.OpenAiResponses | ProviderDialect.GenericChat =>
            WireThinkingSelection(LlmWireThinkingMode.ProviderDefault)
        case _ => WireThinkingSelection(LlmWireThinkingMode.Disabled)
    }
}

func effortThinkingSelection(
    level: domain.ThinkingLevel,
    dialect: ProviderDialect
): WireThinkingSelection {
    let effort = toLlmWireReasoningEffort(level)
    match (dialect) {
        case ProviderDialect.AnthropicMessages | ProviderDialect.GenericMessages =>
            WireThinkingSelection(LlmWireThinkingMode.Adaptive, effort: effort)
        case ProviderDialect.OpenAiResponses =>
            WireThinkingSelection(LlmWireThinkingMode.ProviderDefault, effort: effort)
        case ProviderDialect.DeepSeekResponses =>
            WireThinkingSelection(LlmWireThinkingMode.Enabled, effort: effort)
        case _ => WireThinkingSelection(LlmWireThinkingMode.Enabled, effort: effort)
    }
}

func legacyThinkingBudget(request: domain.ModelRequest): Int64 {
    let desired = domain.defaultThinkingBudget(request.thinking)
    if (desired < request.wireMaxOutputTokens) {
        return desired
    }
    if (request.wireMaxOutputTokens <= 1024) {
        throw IllegalArgumentException(
            "Anthropic thinking requires maxOutputTokens greater than 1024"
        )
    }
    request.wireMaxOutputTokens - 1
}

func toLlmWireThinking(
    request: domain.ModelRequest,
    dialect: ProviderDialect
): WireThinkingSelection {
    match (request.resolvedPolicy) {
        case Some(policy) =>
            if (let domain.ThinkingLevel.Off <- policy.thinking.effective) {
                return disabledThinkingSelection(dialect)
            }
            match (policy.thinking.mode) {
                case domain.ThinkingControlMode.NoThinking => disabledThinkingSelection(dialect)
                case domain.ThinkingControlMode.Toggle => WireThinkingSelection(LlmWireThinkingMode.Enabled)
                case domain.ThinkingControlMode.Effort => effortThinkingSelection(policy.thinking.effective, dialect)
                case domain.ThinkingControlMode.Budget => match (policy.thinking.budgetTokens) {
                    case Some(value) => WireThinkingSelection(LlmWireThinkingMode.Budget(value))
                    case None => throw IllegalArgumentException("resolved budget thinking has no token budget")
                }
                case domain.ThinkingControlMode.Adaptive => WireThinkingSelection(
                    LlmWireThinkingMode.Adaptive,
                    effort: match (policy.thinking.adaptiveEffort) {
                        case Some(value) => toLlmWireReasoningEffort(value)
                        case None => LlmWireReasoningEffort.ProviderDefault
                    }
                )
            }
        case None =>
            if (let domain.ThinkingLevel.Off <- request.thinking) {
                disabledThinkingSelection(dialect)
            } else {
                match (dialect) {
                    case ProviderDialect.AnthropicMessages | ProviderDialect.GenericMessages =>
                        WireThinkingSelection(LlmWireThinkingMode.Budget(legacyThinkingBudget(request)))
                    case _ => effortThinkingSelection(request.thinking, dialect)
                }
            }
    }
}

func parseLlmWireJson(source: String): LlmWireJson {
    match (LlmWireJson.parse(source)) {
        case LlmWireResult.Ok(value) => value
        case LlmWireResult.Err(error) => throw error
    }
}

func agentValueLlmJson(value: domain.AgentValue): LlmWireJson {
    parseLlmWireJson(domain.encodeAgentValue(value))
}

func legacyReplayDialectId(dialect: ProviderDialect): String {
    match (dialect) {
        case ProviderDialect.AnthropicMessages | ProviderDialect.GenericMessages =>
            "anthropic.messages.v1"
        case ProviderDialect.DeepSeekMessages => "deepseek.messages.v1"
        case ProviderDialect.DeepSeekResponses => "deepseek.responses.v1"
        case ProviderDialect.OpenAiResponses => "openai.responses.v1"
        case ProviderDialect.OpenAiChat | ProviderDialect.GenericChat => "openai.chat.v1"
        case ProviderDialect.DeepSeekChat => "deepseek.chat.v1"
    }
}

func legacyReplayProtocol(dialect: ProviderDialect): String {
    match (dialect) {
        case ProviderDialect.AnthropicMessages | ProviderDialect.DeepSeekMessages |
            ProviderDialect.GenericMessages => "messages"
        case ProviderDialect.OpenAiResponses | ProviderDialect.DeepSeekResponses => "responses"
        case ProviderDialect.OpenAiChat | ProviderDialect.DeepSeekChat |
            ProviderDialect.GenericChat => "chat_completions"
    }
}

func restoreNativeReplay(
    state: domain.OpaqueProviderState,
    dialect: ProviderDialect
): LlmWireNativeReplayBlock {
    try {
        LlmWireNativeReplayBlock.restore(state.payload)
    } catch (error: Exception) {
        let legacyPayload = parseUnifiedJson(state.payload)
        if (resemblesNativeReplayEnvelope(legacyPayload)) { throw error }
        let protocol = state.protocol.toAsciiLower()
        if (protocol != legacyReplayProtocol(dialect)) {
            throw IllegalArgumentException(
                "legacy native replay protocol does not match configured provider dialect"
            )
        }
        LlmWireNativeReplayBlock.restore(jsonObject([
            JsonObjectEntry("protocol", jsonString(protocol)),
            JsonObjectEntry("dialect_id", jsonString(legacyReplayDialectId(dialect))),
            JsonObjectEntry("native_type", jsonString(state.itemId)),
            JsonObjectEntry("schema_version", jsonNumber("1")),
            JsonObjectEntry("scope", jsonString("assistant_turn")),
            JsonObjectEntry("assistant_turn_index", jsonNumber("0")),
            JsonObjectEntry("block_order", jsonNumber("0")),
            JsonObjectEntry("complete", jsonBool(true)),
            JsonObjectEntry("payload", legacyPayload)
        ]).stringify())
    }
}

func resemblesNativeReplayEnvelope(value: JsonNode): Bool {
    if (value.unifiedKind != UnifiedJsonKind.Object) { return false }
    for (name in ["protocol", "dialect_id", "native_type", "schema_version", "scope",
        "assistant_turn_index", "block_order", "complete", "payload"]) {
        if (value.field(name).isSome()) { return true }
    }
    false
}

func nativeReplayMatches(
    state: domain.OpaqueProviderState,
    dialect: ProviderDialect,
    providerId: String,
    model!: String = ""
): Bool {
    if ((providerId != "" && state.providerId != providerId) ||
        state.protocol.toAsciiLower() != legacyReplayProtocol(dialect)) {
        return false
    }
    if (!resemblesNativeReplayEnvelope(parseUnifiedJson(state.payload))) { return true }
    let replay = restoreNativeReplay(state, dialect)
    if (replay.dialectId != legacyReplayDialectId(dialect)) { return false }
    match (replay.modelConstraint) {
        case Some(value) => if (model != "" && value != model) { return false }
        case None => ()
    }
    true
}

func toLlmWireBlock(
    block: domain.ModelBlock,
    dialect: ProviderDialect,
    providerId: String,
    model!: String = ""
): LlmWireBlock {
    match (block.kind) {
        case domain.ModelBlockKind.Reasoning | domain.ModelBlockKind.Unknown =>
            match (block.opaqueState) {
                case Some(value) => if (nativeReplayMatches(value, dialect, providerId, model: model)) {
                    return LlmWireBlock.NativeReplay(restoreNativeReplay(value, dialect))
                }
                case None => ()
            }
        case _ => ()
    }
    match (block.kind) {
        case domain.ModelBlockKind.Text => LlmWireBlock.Text(LlmWireTextBlock(block.text))
        case domain.ModelBlockKind.Image => match (block.image) {
            case Some(value) => LlmWireBlock.Image(LlmWireImageBlock(
                match (value.sourceKind) {
                    case domain.ModelImageSourceKind.Url => LlmWireImageSourceKind.Url
                    case domain.ModelImageSourceKind.Base64 => LlmWireImageSourceKind.Base64
                },
                value.data,
                mediaType: value.mediaType,
                detail: match (value.detail) {
                    case domain.ModelImageDetail.Auto => LlmWireImageDetail.Auto
                    case domain.ModelImageDetail.Low => LlmWireImageDetail.Low
                    case domain.ModelImageDetail.High => LlmWireImageDetail.High
                }
            ))
            case None => throw IllegalArgumentException("image model block is missing image content")
        }
        case domain.ModelBlockKind.Reasoning =>
            throw IllegalArgumentException("display-only reasoning cannot be projected safely by llm4cj v0.2")
        case domain.ModelBlockKind.ToolCall => LlmWireBlock.ToolCall(LlmWireToolCallBlock(
            block.callId,
            block.name,
            LlmWireToolArguments.Complete(agentValueLlmJson(block.arguments))
        ))
        case domain.ModelBlockKind.ToolResult => LlmWireBlock.ToolResult(LlmWireToolResultBlock(
            block.callId,
            [LlmWireToolResultContent.Text(LlmWireTextBlock(
                if (block.text == "") { domain.encodeAgentValue(block.arguments) } else { block.text }
            ))],
            isError: block.isError
        ))
        case domain.ModelBlockKind.Refusal =>
            LlmWireBlock.Refusal(LlmWireRefusalBlock(block.text))
        case domain.ModelBlockKind.Error | domain.ModelBlockKind.Unknown =>
            throw IllegalArgumentException("model block cannot be represented safely by llm4cj v0.2")
    }
}


func toLlmWireServiceTier(value: String, dialect: ProviderDialect): LlmWireServiceTier {
    if (match (dialect) {
        case ProviderDialect.AnthropicMessages | ProviderDialect.GenericMessages => true
        case _ => false
    }) {
        return match (value.toAsciiLower()) {
            case "" => LlmWireServiceTier.ProviderDefault
            case "auto" => LlmWireServiceTier.Auto
            case "standard" | "standard_only" => LlmWireServiceTier.StandardOnly
            case "priority" => LlmWireServiceTier.ProviderDefault
            case _ => throw IllegalArgumentException(
                "service tier is unsupported by the configured provider dialect"
            )
        }
    }
    match (value.toAsciiLower()) {
        case "" => LlmWireServiceTier.ProviderDefault
        case "auto" => LlmWireServiceTier.Auto
        case "default" => LlmWireServiceTier.Default
        case "flex" => LlmWireServiceTier.Flex
        case "priority" => LlmWireServiceTier.Priority
        case "fast" => LlmWireServiceTier.Fast
        case "ultrafast" => LlmWireServiceTier.Ultrafast
        case _ => throw IllegalArgumentException("service tier is unsupported by the configured provider dialect")
    }
}

func consumePendingToolCall(
    pending: ArrayList<String>,
    active: ArrayList<Bool>,
    callId: String
): ?Bool {
    if (callId == "") { return None }
    for (index in 0..pending.size) {
        if (pending[index] == callId) {
            let wasActive = active[index]
            pending.remove(at: index)
            active.remove(at: index)
            return Some(wasActive)
        }
    }
    None
}

func retiredToolCallHistoryBlock(block: domain.ModelBlock): LlmWireBlock {
    LlmWireBlock.Text(LlmWireTextBlock(
        "[Historical call to unavailable tool " + block.name +
            "; call_id=" + block.callId + " ]\nArguments: " +
            domain.encodeAgentValue(block.arguments)
    ))
}

func retiredToolResultHistoryBlock(block: domain.ModelBlock): LlmWireBlock {
    let content = if (block.text == "") { domain.encodeAgentValue(block.arguments) } else { block.text }
    LlmWireBlock.Text(LlmWireTextBlock(
        "[Historical result from unavailable tool; call_id=" + block.callId +
            "; error=" + block.isError.toString() + " ]\n" + content
    ))
}

func toLlmWireRequest(
    request: domain.ModelRequest,
    dialect: ProviderDialect,
    providerId: String
): LlmWireRequest {
    let messages = ArrayList<LlmWireMessage>()
    let activeToolNames = ArrayList<String>()
    for (tool in request.tools) { activeToolNames.add(tool.name) }
    let pendingToolCalls = ArrayList<String>()
    let pendingToolCallActivity = ArrayList<Bool>()
    for (message in request.messages) {
        let blocks = ArrayList<LlmWireBlock>()
        for (block in message.blocks) {
            if (let domain.ModelBlockKind.ToolResult <- block.kind) {
                match (consumePendingToolCall(
                    pendingToolCalls, pendingToolCallActivity, block.callId
                )) {
                    case Some(true) => ()
                    case Some(false) =>
                        blocks.add(retiredToolResultHistoryBlock(block))
                        continue
                    case None => continue
                }
            }
            if (let domain.ModelBlockKind.ToolCall <- block.kind) {
                let active = activeToolNames.contains(block.name)
                if (block.callId != "") {
                    pendingToolCalls.add(block.callId)
                    pendingToolCallActivity.add(active)
                }
                if (!active) {
                    blocks.add(retiredToolCallHistoryBlock(block))
                    continue
                }
            }
            if (let domain.ModelBlockKind.Reasoning <- block.kind) {
                let replayable = match (block.opaqueState) {
                    case Some(state) => nativeReplayMatches(
                        state, dialect, providerId, model: request.model
                    )
                    case None => false
                }
                // Display-only reasoning is not a sendable transcript block.
                // Preserve only provider-native state that passes llm4cj replay admission.
                if (!replayable) { continue }
            }
            match (block.kind) {
                case domain.ModelBlockKind.ToolCall =>
                    match (block.opaqueState) {
                        case Some(state) => if (nativeReplayMatches(
                            state, dialect, providerId, model: request.model
                        )) {
                            blocks.add(LlmWireBlock.NativeReplay(restoreNativeReplay(state, dialect)))
                        }
                        case None => ()
                    }
                    blocks.add(toLlmWireBlock(block, dialect, providerId, model: request.model))
                case domain.ModelBlockKind.Unknown => match (block.opaqueState) {
                    case Some(state) => if (nativeReplayMatches(
                        state, dialect, providerId, model: request.model
                    )) {
                        blocks.add(toLlmWireBlock(block, dialect, providerId, model: request.model))
                    }
                    case None => blocks.add(toLlmWireBlock(block, dialect, providerId, model: request.model))
                }
                case _ => blocks.add(toLlmWireBlock(block, dialect, providerId, model: request.model))
            }
        }
        if (!blocks.isEmpty()) {
            messages.add(LlmWireMessage(
                match (message.role) {
                    case domain.ModelRole.User => LlmWireRole.User
                    case domain.ModelRole.Assistant => LlmWireRole.Assistant
                },
                blocks.toArray()
            ))
        }
    }
    let declarations = ArrayList<LlmWireToolDeclaration>()
    for (tool in request.tools) {
        declarations.add(LlmWireToolDeclaration(
            LlmWireTool(tool.name, "1", tool.description, agentValueLlmJson(tool.inputSchema))
        ))
    }
    let structured = match (request.structuredOutput) {
        case Some(value) => match (dialect) {
            case ProviderDialect.AnthropicMessages | ProviderDialect.GenericMessages =>
                LlmWireStructuredOutput.JsonSchemaDocument(agentValueLlmJson(value.schema))
            case _ => LlmWireStructuredOutput.JsonSchema(LlmWireJsonSchema(
                value.name,
                agentValueLlmJson(value.schema),
                description: value.description,
                strict: value.strict
            ))
        }
        case None => LlmWireStructuredOutput.ProviderDefault
    }
    let thinking = toLlmWireThinking(request, dialect)
    let instructions = if (request.system.trimAscii() == "") {
        Array<LlmWireInstruction>()
    } else {
        [LlmWireInstruction(LlmWireInstructionRole.System, request.system)]
    }
    let items = ArrayList<LlmWireInputItem>()
    for (message in messages) {
        items.add(LlmWireInputItem.Message(message))
    }
    let transcript = LlmWireTranscript(
        LlmWireInitialContext(
            instructions: instructions,
            tools: declarations.toArray()
        ),
        items: items.toArray()
    )
    LlmWireRequest(
        request.model,
        transcript,
        thinkingMode: thinking.mode,
        reasoningEffort: thinking.effort,
        maxOutputTokens: request.wireMaxOutputTokens,
        parallelToolCalls: if (request.tools.isEmpty() || match (
            (dialect, request.parallelToolCalls)
        ) {
            case (ProviderDialect.DeepSeekMessages, false) |
                (ProviderDialect.DeepSeekChat, _) |
                (ProviderDialect.DeepSeekResponses, _) => true
            case _ => false
        }) {
            None
        } else {
            Some(request.parallelToolCalls)
        },
        serviceTier: toLlmWireServiceTier(request.serviceTier, dialect),
        generationSpeed: match ((dialect, request.serviceTier.toAsciiLower())) {
            case (ProviderDialect.AnthropicMessages, "priority") |
                (ProviderDialect.GenericMessages, "priority") => LlmWireGenerationSpeed.Fast
            case _ => LlmWireGenerationSpeed.ProviderDefault
        },
        promptCache: match (request.cachePolicy) {
            case domain.ModelCachePolicy.Default => LlmWirePromptCache.ProviderDefault
            case domain.ModelCachePolicy.StablePrefix =>
                LlmWirePromptCache.Automatic(LlmWirePromptCacheLifetime.ProviderDefault)
        },
        promptCacheRoutingKey: match (dialect) {
            case ProviderDialect.OpenAiResponses | ProviderDialect.OpenAiChat |
                ProviderDialect.GenericChat => if (request.cacheKey == "") {
                    None
                } else {
                    Some(request.cacheKey)
                }
            case _ => None
        },
        toolChoice: toLlmWireToolChoice(request, dialect, thinking),
        structuredOutput: structured
    )
}

func toLlmWireToolChoice(
    request: domain.ModelRequest,
    dialect: ProviderDialect,
    thinking: WireThinkingSelection
): LlmWireToolChoice {
    match ((dialect, thinking.mode)) {
        // DeepSeek Chat thinking always uses provider-default tool selection.
        // The native contract rejects even an explicit "auto"; omitting it
        // preserves the agent-loop default when tools are present.
        case (ProviderDialect.DeepSeekChat, LlmWireThinkingMode.Enabled) =>
            match (request.toolChoice) {
                case domain.ModelToolChoice.Auto => LlmWireToolChoice.ProviderDefault
                case domain.ModelToolChoice.NoTools => if (request.tools.isEmpty()) {
                    LlmWireToolChoice.ProviderDefault
                } else {
                    LlmWireToolChoice.NoTools
                }
                case domain.ModelToolChoice.Required => LlmWireToolChoice.Required
            }
        case _ => match (request.toolChoice) {
            case domain.ModelToolChoice.Auto => if (request.tools.isEmpty()) {
                LlmWireToolChoice.ProviderDefault
            } else {
                LlmWireToolChoice.Auto
            }
            case domain.ModelToolChoice.NoTools => LlmWireToolChoice.NoTools
            case domain.ModelToolChoice.Required => LlmWireToolChoice.Required
        }
    }
}


func toLlmWireThinkingCapabilities(value: domain.ThinkingCapabilities): LlmWireThinkingCapabilities {
    let modes = match (value.mode) {
        case domain.ThinkingControlMode.NoThinking => [LlmWireThinkingMode.Disabled]
        case domain.ThinkingControlMode.Toggle =>
            [LlmWireThinkingMode.Disabled, LlmWireThinkingMode.Enabled]
        case domain.ThinkingControlMode.Effort =>
            [LlmWireThinkingMode.Disabled, LlmWireThinkingMode.Enabled,
                LlmWireThinkingMode.Budget(1024), LlmWireThinkingMode.Adaptive]
        case domain.ThinkingControlMode.Budget =>
            [LlmWireThinkingMode.Disabled, LlmWireThinkingMode.Budget(1024)]
        case domain.ThinkingControlMode.Adaptive =>
            [LlmWireThinkingMode.Disabled, LlmWireThinkingMode.Adaptive]
    }
    let efforts = ArrayList<LlmWireReasoningEffort>()
    if (match (value.mode) {
        case domain.ThinkingControlMode.Effort | domain.ThinkingControlMode.Adaptive => true
        case _ => false
    }) {
        for (level in value.supportedLevels) {
            let effort = toLlmWireReasoningEffort(level)
            if (effort != LlmWireReasoningEffort.ProviderDefault) { efforts.add(effort) }
        }
    }
    LlmWireThinkingCapabilities(modes: modes, efforts: efforts.toArray())
}

func llmWireCapabilities(
    value: domain.ModelCapabilities,
    request!: ?domain.ModelRequest = None,
    dialect!: ?ProviderDialect = None
): LlmWireCapabilities {
    let modalities = if (value.vision) {
        [LlmWireInputModality.Text, LlmWireInputModality.Image]
    } else {
        [LlmWireInputModality.Text]
    }
    let structuredModes = if (value.structuredOutput) {
        [LlmWireStructuredOutputMode.Text, LlmWireStructuredOutputMode.JsonObject,
            LlmWireStructuredOutputMode.JsonSchema]
    } else {
        Array<LlmWireStructuredOutputMode>()
    }
    let tiers = ArrayList<LlmWireServiceTier>()
    let speeds = ArrayList<LlmWireGenerationSpeed>()
    match ((request, dialect)) {
        case (Some(wireRequest), Some(wireDialect)) =>
            let tier = toLlmWireServiceTier(wireRequest.serviceTier, wireDialect)
            if (tier != LlmWireServiceTier.ProviderDefault) { tiers.add(tier) }
            match ((wireDialect, wireRequest.serviceTier.toAsciiLower())) {
                case (ProviderDialect.AnthropicMessages, "priority") |
                    (ProviderDialect.GenericMessages, "priority") => speeds.add(LlmWireGenerationSpeed.Fast)
                case _ => ()
            }
        case _ => ()
    }
    LlmWireCapabilities(
        input: LlmWireInputCapabilities(modalities: modalities),
        thinking: toLlmWireThinkingCapabilities(value.thinking),
        tools: LlmWireToolCapabilities(
            enabled: value.toolCalling,
            parallelCalls: value.parallelToolCalling
        ),
        output: LlmWireOutputCapabilities(
            structuredModes: structuredModes,
            serviceTiers: tiers.toArray(),
            generationSpeeds: speeds.toArray()
        ),
        cache: LlmWireCacheCapabilities(lifetimes: if (value.promptCache) {
            [LlmWirePromptCacheLifetime.ProviderDefault]
        } else { [] })
    )
}

func transcriptCapabilitiesForDialect(dialect: ProviderDialect): LlmWireTranscriptCapabilities {
    let endpointProfileId = match (dialect) {
        case ProviderDialect.AnthropicMessages | ProviderDialect.GenericMessages => "anthropic.messages.v1"
        case ProviderDialect.DeepSeekMessages => "deepseek.messages.v1"
        case ProviderDialect.DeepSeekResponses => "deepseek.responses.v1"
        case ProviderDialect.OpenAiResponses => "openai.responses.v1"
        case ProviderDialect.OpenAiChat | ProviderDialect.GenericChat => "openai.chat.v1"
        case ProviderDialect.DeepSeekChat => "deepseek.chat.v1"
    }
    LlmWireTranscriptCapabilities(endpointProfileId, "1")
}

func codecForDialect(
    dialect: ProviderDialect,
    model: String,
    provider: String,
    capabilities: LlmWireCapabilities
): LlmWireCodec {
    let transcriptCapabilities = transcriptCapabilitiesForDialect(dialect)
    match (dialect) {
        case ProviderDialect.AnthropicMessages | ProviderDialect.GenericMessages =>
            anthropicMessagesCodec(anthropicMessagesModelProfile(
                model,
                transcriptCapabilities: transcriptCapabilities,
                capabilities: capabilities
            ), provider: provider)
        case ProviderDialect.DeepSeekMessages =>
            deepSeekMessagesCodec(deepSeekMessagesModelProfile(
                model,
                transcriptCapabilities: transcriptCapabilities,
                capabilities: capabilities
            ), provider: provider)
        case ProviderDialect.DeepSeekResponses =>
            deepSeekResponsesCodec(deepSeekResponsesModelProfile(
                model,
                transcriptCapabilities: transcriptCapabilities,
                capabilities: capabilities
            ), provider: provider)
        case ProviderDialect.OpenAiResponses =>
            openAiResponsesCodec(openAiResponsesModelProfile(
                model,
                transcriptCapabilities: transcriptCapabilities,
                capabilities: capabilities
            ), provider: provider)
        case ProviderDialect.OpenAiChat | ProviderDialect.GenericChat =>
            openAiChatCodec(openAiChatModelProfile(
                model,
                transcriptCapabilities: transcriptCapabilities,
                capabilities: capabilities
            ), provider: provider)
        case ProviderDialect.DeepSeekChat =>
            deepSeekChatCodec(deepSeekChatModelProfile(
                model,
                transcriptCapabilities: transcriptCapabilities,
                capabilities: capabilities
            ), provider: provider)
    }
}

class ProviderRequirementResolver <: LlmWireRequirementResolver {
    private let fastMode: Bool
    init(fastMode: Bool) { this.fastMode = fastMode }
    public func resolve(requirement: LlmWireFeatureRequirement): LlmWireRequirementState {
        match (requirement.featureId) {
            case "anthropic.fast_mode" => if (fastMode) {
                LlmWireRequirementState.Satisfied
            } else {
                LlmWireRequirementState.Unsatisfied("Anthropic fast mode is not enabled for this provider")
            }
            case _ => requirement.state
        }
    }
}

class EncodedProviderRequest {
    let body: String
    let headers: Array<ProviderHeader>
    let codec: LlmWireCodec
    init(body: String, headers: Array<ProviderHeader>, codec: LlmWireCodec) {
        this.body = body
        this.headers = headers
        this.codec = codec
    }
}

func materializeProviderRequest(
    codec: LlmWireCodec,
    request: domain.ModelRequest,
    fastMode: Bool,
    providerId: String,
    dialect!: ?ProviderDialect = None
): EncodedProviderRequest {
    let selectedDialect = match (dialect) {
        case Some(value) => value
        case None => match (codec.dialect.compatibilityId) {
            case "anthropic.messages.v1" => ProviderDialect.AnthropicMessages
            case "deepseek.messages.v1" => ProviderDialect.DeepSeekMessages
            case "openai.responses.v1" => ProviderDialect.OpenAiResponses
            case "deepseek.responses.v1" => ProviderDialect.DeepSeekResponses
            case "deepseek.chat.v1" => ProviderDialect.DeepSeekChat
            case _ => ProviderDialect.OpenAiChat
        }
    }
    let materialized = match (codec.encodeRequest(
        toLlmWireRequest(request, selectedDialect, providerId),
        streaming: request.streaming
    ).materialize(resolver: Some(ProviderRequirementResolver(fastMode)))) {
        case LlmWireResult.Ok(value) => value
        case LlmWireResult.Err(error) => throw error
    }
    let headers = ArrayList<ProviderHeader>()
    for (header in materialized.headers) {
        headers.add(ProviderHeader(header.name, header.value))
    }
    EncodedProviderRequest(
        normalizeMaterializedBody(String.fromUtf8(materialized.body), selectedDialect),
        headers.toArray(),
        codec
    )
}

func normalizeMaterializedBody(body: String, dialect: ProviderDialect): String {
    let genericChat = match (dialect) {
        case ProviderDialect.GenericChat => true
        case _ => false
    }
    let deepSeekMessages = match (dialect) {
        case ProviderDialect.DeepSeekMessages => true
        case _ => false
    }
    if (!genericChat && !deepSeekMessages) {
        return body
    }
    let root = parseUnifiedJson(body)
    if (root.unifiedKind != UnifiedJsonKind.Object) { return body }
    let fields = ArrayList<JsonObjectEntry>()
    var genericMaxTokens: ?JsonNode = None
    var hasMaxTokens = false
    for (field in root.fields) {
        if (genericChat && field.name == "max_completion_tokens") {
            genericMaxTokens = Some(field.value)
        } else if (deepSeekMessages && field.name == "parallel_tool_calls") {
            ()
        } else {
            if (field.name == "max_tokens") { hasMaxTokens = true }
            fields.add(field)
        }
    }
    if (genericChat && !hasMaxTokens) {
        match (genericMaxTokens) {
            case Some(value) => fields.add(JsonObjectEntry("max_tokens", value))
            case None => ()
        }
    }
    jsonObject(fields.toArray()).stringify()
}

func encodeStandaloneRequest(request: domain.ModelRequest, dialect: ProviderDialect): String {
    var hasImage = false
    var usesTools = !request.tools.isEmpty()
    for (message in request.messages) {
        for (block in message.blocks) {
            if (let domain.ModelBlockKind.Image <- block.kind) { hasImage = true }
            match (block.kind) {
                case domain.ModelBlockKind.ToolCall | domain.ModelBlockKind.ToolResult => usesTools = true
                case _ => ()
            }
        }
    }
    let capabilities = domain.ModelCapabilities(
        toolCalling: usesTools,
        parallelToolCalling: !request.tools.isEmpty(),
        // Standalone encoder helpers must be able to represent an explicit
        // disabled-thinking request as well as enabled levels.
        reasoning: true,
        vision: hasImage,
        structuredOutput: request.structuredOutput.isSome(),
        promptCache: match (request.cachePolicy) {
            case domain.ModelCachePolicy.StablePrefix => true
            case domain.ModelCachePolicy.Default => false
        },
        contextWindowTokens: 1000000,
        maxOutputTokens: 200000
    )
    let codec = codecForDialect(
        dialect,
        request.model,
        "standalone",
        llmWireCapabilities(capabilities, request: Some(request), dialect: Some(dialect))
    )
    materializeProviderRequest(
        codec,
        request,
        request.serviceTier.toAsciiLower() == "priority",
        "",
        dialect: dialect
    ).body
}

public func encodeMessagesRequest(request: domain.ModelRequest): String {
    encodeStandaloneRequest(request, ProviderDialect.AnthropicMessages)
}

public func encodeDeepSeekMessagesRequest(request: domain.ModelRequest): String {
    encodeStandaloneRequest(request, ProviderDialect.DeepSeekMessages)
}

public func encodeDeepSeekResponsesRequest(request: domain.ModelRequest): String {
    encodeStandaloneRequest(request, ProviderDialect.DeepSeekResponses)
}

public func encodeResponsesRequest(request: domain.ModelRequest): String {
    encodeStandaloneRequest(request, ProviderDialect.OpenAiResponses)
}

public func encodeCompletionsRequest(request: domain.ModelRequest): String {
    encodeStandaloneRequest(request, ProviderDialect.OpenAiChat)
}

public func encodeDeepSeekChatRequest(request: domain.ModelRequest): String {
    encodeStandaloneRequest(request, ProviderDialect.DeepSeekChat)
}

func decodeProviderReply(
    provider: ProviderSpec,
    body: String,
    streaming: Bool,
    events: domain.ModelEventSink,
    structuredOutput: ?domain.StructuredOutputSpec,
    streamProjection!: ?ProviderStreamProjection = None
): domain.Result<domain.ModelReply> {
    try {
        let wireReply = if (streaming) {
            match (streamProjection) { case Some(value) => value.completedReply()
                case None => decodeEventStream(body, provider, events) }
        } else {
            decodeFixedWireReply(
                body,
                provider.dialect,
                provider.id,
                model: provider.model
            )
        }
        let reply = fromLlmWireReply(
            wireReply,
            provider.id,
            provider.protocol,
            streaming
        )
        match (reply.completionDisposition) {
            case domain.CompletionDisposition.Complete |
                 domain.CompletionDisposition.ToolUse => ()
            // Output-limited is a valid provider terminal fact, not a valid
            // Decision. Preserve the normalized reply so AgentCore can apply
            // its durable child-Attempt recovery policy.
            case domain.CompletionDisposition.OutputLimited =>
                return domain.Result.Ok(reply)
            case _ => return domain.Result.Err(domain.AgentError(
                domain.AgentErrorKind.Protocol,
                "model.decision_terminal_unaccepted",
                "provider response ended without an accepted decision boundary",
                retryable: true,
                fallbackAllowed: true,
                fields: [
                    domain.ErrorField("provider_profile_id", provider.id),
                    domain.ErrorField("api_protocol", providerProtocolName(provider.protocol)),
                    domain.ErrorField("stop_reason", reply.stopReason),
                    domain.ErrorField(
                        "completion_disposition",
                        completionDispositionName(reply.completionDisposition)
                    )
                ]
            ))
        }
        if (!reply.acceptedOutput) {
            return domain.Result.Err(
                domain.AgentError(
                    domain.AgentErrorKind.Provider,
                    "model.output_rejected",
                    "model provider returned no accepted output",
                    retryable: true,
                    fallbackAllowed: true
                )
            )
        }
        attachStructuredOutput(reply, structuredOutput)
    } catch (error: LlmWireError) {
        let fields = ArrayList<domain.ErrorField>()
        fields.add(domain.ErrorField("provider_id", provider.id))
        fields.add(domain.ErrorField("llm_error_kind", llmWireErrorKindName(error.kind)))
        if (error.providerErrorCode != "") { fields.add(domain.ErrorField("provider_error_code", error.providerErrorCode)) }
        if (error.providerErrorType != "") { fields.add(domain.ErrorField("provider_error_type", error.providerErrorType)) }
        match (error.httpStatus) { case Some(value) => fields.add(domain.ErrorField("http_status", value.toString())); case None => () }
        match (error.retryAfterMillis) {
            case Some(value) => if (value > 0) {
                fields.add(domain.ErrorField(
                    domain.RETRY_AFTER_MILLIS_FIELD, value.toString()
                ))
            }
            case None => ()
        }
        // llm4cj keeps protocol diagnostics bounded and separates a terminal
        // tool-assembly defect from a transport EOF. Preserve that context
        // for recovery telemetry without copying the provider body.
        if (error.toolCallId != "") { fields.add(domain.ErrorField("tool_call_id", error.toolCallId)) }
        match (error.diagnosticJson) {
            case Some(value) => fields.add(domain.ErrorField("diagnostic_json", value))
            case None => ()
        }
        match (error.phase) {
            case Some(value) => fields.add(domain.ErrorField("llm_phase", llmTransportPhaseName(value)))
            case None => ()
        }
        if (error.dialectId != "") { fields.add(domain.ErrorField("llm_dialect_id", error.dialectId)) }
        if (error.eventType != "") { fields.add(domain.ErrorField("llm_event_type", error.eventType)) }
        if (error.blockIndex >= 0) { fields.add(domain.ErrorField("llm_block_index", error.blockIndex.toString())) }
        if (error.providerRequestId != "") { fields.add(domain.ErrorField("provider_request_id", error.providerRequestId)) }
        match (error.usage) {
            case Some(usage) =>
                if (usage.inputTokens.isSome() || usage.cacheReadTokens.isSome() ||
                    usage.cacheWriteTokens.isSome()) {
                    // Agent domain inputTokens is the canonical total. The
                    // Messages wire dialect reports cache buckets separately,
                    // so preserve the same normalization used by successful
                    // replies before crossing the error boundary.
                    fields.add(domain.ErrorField(
                        "usage_input_tokens",
                        providerInputUsageTotal(provider.protocol, usage).toString()
                    ))
                }
                match (usage.outputTokens) {
                    case Some(value) => fields.add(domain.ErrorField("usage_output_tokens", value.toString()))
                    case None => ()
                }
                match (usage.reasoningTokens) {
                    case Some(value) => fields.add(domain.ErrorField(
                        "usage_reasoning_tokens", value.toString()
                    ))
                    case None => ()
                }
                match (usage.cacheReadTokens) {
                    case Some(value) => fields.add(domain.ErrorField(
                        "usage_cache_read_tokens", value.toString()
                    ))
                    case None => ()
                }
                match (usage.cacheWriteTokens) {
                    case Some(value) => fields.add(domain.ErrorField(
                        "usage_cache_write_tokens", value.toString()
                    ))
                    case None => ()
                }
            case None => ()
        }
        // A completed provider message with an unexecutable tool argument is
        // recoverable before any canonical Decision/Operation is projected.
        // Keep the strict llm4cj error, but classify this one wire condition
        // as a bounded model-attempt retry. Do not turn malformed JSON into a
        // synthetic tool_result; schema-invalid, valid JSON remains handled
        // by tool_runtime's normal recoverable ToolResult path. Valid JSON
        // with a non-object shape is deliberately not malformed: it is
        // projected below so tool_runtime can return its normal bounded
        // tool.invalid_arguments result.
        let malformedToolArguments = error.kind == LlmWireErrorKind.InvalidWire &&
            error.code == "llm.tool_arguments_not_executable"
        // A stream that reaches transport EOF without a protocol terminal is
        // a provider-attempt failure. It must be retried as a fresh model
        // attempt, even when llm4cj retained provisional stream evidence.
        let providerTerminalMissing = error.kind == LlmWireErrorKind.InvalidWire &&
            error.code == "llm.stream_terminal_missing"
        domain.Result.Err(domain.AgentError(
            match (error.kind) {
                case LlmWireErrorKind.Cancelled => domain.AgentErrorKind.Cancelled
                case LlmWireErrorKind.Deadline => domain.AgentErrorKind.Timeout
                case LlmWireErrorKind.Http | LlmWireErrorKind.Transport => domain.AgentErrorKind.Transport
                case _ => domain.AgentErrorKind.Protocol
            },
            error.code,
            error.message,
            retryable: if (malformedToolArguments || providerTerminalMissing) {
                true
            } else { error.retryable },
            fallbackAllowed: true,
            fields: fields.toArray(),
            attemptFailure: if (malformedToolArguments) {
                Some(domain.AttemptFailure(
                    domain.AttemptFailureKind.MalformedToolArguments
                ))
            } else if (providerTerminalMissing) {
                Some(domain.AttemptFailure(
                    domain.AttemptFailureKind.ProviderTerminalMissing
                ))
            } else { None }
        ))
    } catch (error: Exception) {
        domain.Result.Err(
            domain.AgentError(
                domain.AgentErrorKind.Protocol,
                "model.invalid_response",
                error.message,
                fields: [domain.ErrorField("provider_id", provider.id)]
            )
        )
    }
}

func llmWireErrorKindName(kind: LlmWireErrorKind): String {
    match (kind) {
        case LlmWireErrorKind.InvalidWire => "invalid_wire"
        case LlmWireErrorKind.InvalidRequest => "invalid_request"
        case LlmWireErrorKind.Unsupported => "unsupported"
        case LlmWireErrorKind.InvalidState => "invalid_state"
        case LlmWireErrorKind.Http => "http"
        case LlmWireErrorKind.BodyLimit => "body_limit"
        case LlmWireErrorKind.LimitExceeded => "limit_exceeded"
        case LlmWireErrorKind.Sse => "sse"
        case LlmWireErrorKind.Cancelled => "cancelled"
        case LlmWireErrorKind.Deadline => "deadline"
        case LlmWireErrorKind.Transport => "transport"
    }
}

func llmTransportPhaseName(phase: LlmTransportPhase): String {
    match (phase) {
        case LlmTransportPhase.Encode => "encode"
        case LlmTransportPhase.Request => "request"
        case LlmTransportPhase.ResponseHeaders => "response_headers"
        case LlmTransportPhase.StreamFraming => "stream_framing"
        case LlmTransportPhase.WireDecode => "wire_decode"
        case LlmTransportPhase.SemanticAssembly => "semantic_assembly"
        case LlmTransportPhase.Transport => "transport"
    }
}

func attachStructuredOutput(
    reply: domain.ModelReply,
    spec: ?domain.StructuredOutputSpec
): domain.Result<domain.ModelReply> {
    let requested = match (spec) {
        case Some(value) => value
        case None => return domain.Result.Ok(reply)
    }
    var source = ""
    for (block in reply.blocks) {
        match (block.kind) {
            case domain.ModelBlockKind.ToolCall =>
                // A tool-use response is an intermediate Agent turn. The
                // output grammar applies again when the model answers
                // directly after receiving tool results.
                return domain.Result.Ok(reply)
            case domain.ModelBlockKind.Refusal =>
                return domain.Result.Err(domain.AgentError(
                    domain.AgentErrorKind.Provider,
                    "model.structured_output_refused",
                    if (block.text == "") {
                        "model refused to produce structured output"
                    } else {
                        block.text
                    },
                    fallbackAllowed: true
                ))
            case domain.ModelBlockKind.Text => source += block.text
            case _ => ()
        }
    }
    if (source.trimAscii() == "") {
        return domain.Result.Err(domain.AgentError(
            domain.AgentErrorKind.Protocol,
            "model.structured_output_missing",
            "model returned no structured JSON output",
            retryable: true,
            fallbackAllowed: true
        ))
    }
    let value = match (domain.decodeAgentValue(source)) {
        case domain.Result.Ok(parsed) => parsed
        case domain.Result.Err(error) => return domain.Result.Err(domain.AgentError(
            domain.AgentErrorKind.Protocol,
            "model.structured_output_invalid_json",
            error.message,
            retryable: true,
            fallbackAllowed: true
        ))
    }
    match (domain.validateAgentValueSchema(requested.schema, value)) {
        case Some(violation) => return domain.Result.Err(domain.AgentError(
            domain.AgentErrorKind.Protocol,
            "model.structured_output_schema_violation",
            violation.message,
            retryable: true,
            fallbackAllowed: true,
            fields: [
                domain.ErrorField("path", violation.path),
                domain.ErrorField("keyword", violation.keyword)
            ]
        ))
        case None => ()
    }
    domain.Result.Ok(domain.ModelReply(
        reply.blocks,
        stopReason: reply.stopReason,
        usage: Some(reply.usage),
        acceptedOutput: reply.acceptedOutput,
        providerId: reply.providerId,
        responseId: reply.responseId,
        structuredOutput: Some(value),
        terminalEvidence: reply.terminalEvidence,
        completionDisposition: reply.completionDisposition,
        decisionOutcome: reply.decisionOutcome,
        validationVersion: reply.validationVersion
    ))
}

func fromLlmWireReply(
    reply: LlmWireReply,
    providerId: String,
    protocol: ProviderProtocol,
    streaming: Bool
): domain.ModelReply {
    let blocks = ArrayList<domain.ModelBlock>()
    let outputLimited = match (completionDispositionFrom(
        protocol,
        reply.rawStopReason,
        domain.DecisionOutcome.Response
    )) {
        case domain.CompletionDisposition.OutputLimited => true
        case _ => false
    }
    for (block in reply.blocks) {
        match (block) {
            case LlmWireOutputBlock.Text(value) => blocks.add(domain.ModelBlock(
                domain.ModelBlockKind.Text,
                text: value.text
            ))
            case LlmWireOutputBlock.Reasoning(value) => blocks.add(domain.ModelBlock(
                domain.ModelBlockKind.Reasoning,
                text: value.text
            ))
            case LlmWireOutputBlock.ToolCall(value) => if (outputLimited) {
                ()
            } else { match (value.arguments) {
                case LlmWireToolArguments.Complete(json) =>
                    let arguments = match (domain.decodeAgentValue(json.stringify())) {
                        case domain.Result.Ok(parsed) => parsed
                        case domain.Result.Err(error) => throw IllegalArgumentException(error.message)
                    }
                    blocks.add(domain.ModelBlock(
                        domain.ModelBlockKind.ToolCall,
                        callId: value.callId,
                        name: value.name,
                        arguments: arguments
                    ))
                // A syntactically complete scalar/array is still valid JSON
                // data. Keep it projectable so tool_runtime can issue its
                // normal recoverable invalid-arguments result.
                case LlmWireToolArguments.InvalidShape(json) =>
                    let arguments = match (domain.decodeAgentValue(json.stringify())) {
                        case domain.Result.Ok(parsed) => parsed
                        case domain.Result.Err(error) => throw IllegalArgumentException(error.message)
                    }
                    blocks.add(domain.ModelBlock(
                        domain.ModelBlockKind.ToolCall,
                        callId: value.callId,
                        name: value.name,
                        arguments: arguments
                    ))
                // Preserve the terminal response, especially OutputLimited,
                // but never promote partial or invalid JSON into an
                // executable domain tool call. A valid scalar/array is kept
                // as data so tool_runtime owns the shape diagnostic.
                case LlmWireToolArguments.InvalidJson(_) |
                    LlmWireToolArguments.Partial(_) => throw LlmWireError(
                        LlmWireErrorKind.InvalidWire,
                        "model.output_rejected",
                        "provider returned an incomplete or invalid terminal tool call",
                        retryable: true
                    )
            } }
            case LlmWireOutputBlock.Refusal(value) => blocks.add(domain.ModelBlock(
                domain.ModelBlockKind.Refusal,
                text: value.text
            ))
            case LlmWireOutputBlock.NativeReplay(value) => blocks.add(domain.ModelBlock(
                domain.ModelBlockKind.Reasoning,
                text: match (value.displayReasoning) {
                    case Some(text) => text
                    case None => ""
                },
                opaqueState: Some(domain.OpaqueProviderState(
                    providerId,
                    providerProtocolName(protocol),
                    value.snapshot(),
                    itemId: value.nativeType,
                    replayRequired: true
                ))
            ))
        }
    }
    let outcome = decisionOutcomeFrom(blocks.toArray())
    let disposition = completionDispositionFrom(protocol, reply.rawStopReason, outcome)
    let usageEventKind = if (streaming) {
        match (protocol) {
            case ProviderProtocol.Messages => "message_stop"
            case ProviderProtocol.Responses => "response.completed"
            case ProviderProtocol.Completions => "finish_reason"
        }
    } else {
        "response_body"
    }
    // A terminal response proves completion, not provider token accounting.
    // Preserve the SDK distinction between missing counters and Some(0).
    let hasObservedUsage = reply.usage.inputTokens.isSome() ||
        reply.usage.outputTokens.isSome() || reply.usage.reasoningTokens.isSome() ||
        reply.usage.cacheReadTokens.isSome() || reply.usage.cacheWriteTokens.isSome()
    domain.ModelReply(
        blocks.toArray(),
        stopReason: reply.rawStopReason,
        usage: Some(domain.ModelUsage(
            inputTokens: providerInputUsageTotal(protocol, reply.usage),
            outputTokens: optionalUsageValue(reply.usage.outputTokens),
            reasoningTokens: optionalUsageValue(reply.usage.reasoningTokens),
            cacheReadTokens: optionalUsageValue(reply.usage.cacheReadTokens),
            cacheWriteTokens: optionalUsageValue(reply.usage.cacheWriteTokens),
            source: if (!hasObservedUsage) {
                domain.ModelUsageSource.Unknown
            } else if (streaming) {
                domain.ModelUsageSource.ProviderStreamFinal
            } else {
                domain.ModelUsageSource.ProviderFinal
            },
            evidence: if (hasObservedUsage) { Some(domain.ModelUsageEvidence(
                providerProtocolName(protocol),
                usageEventKind,
                providerResponseId: reply.responseId
            )) } else { None }
        )),
        acceptedOutput: !blocks.isEmpty() && match (disposition) {
            case domain.CompletionDisposition.OutputLimited |
                domain.CompletionDisposition.ProtocolIncomplete => false
            case _ => true
        },
        providerId: providerId,
        responseId: reply.responseId,
        terminalEvidence: Some(domain.TerminalEvidence(
            providerProtocolName(protocol),
            usageEventKind,
            rawStopReason: reply.rawStopReason,
            messageTerminalObserved: true,
            streamEofObserved: true,
            adapterVersion: "llm4cj-wire-v2"
        )),
        completionDisposition: disposition,
        decisionOutcome: outcome,
        validationVersion: 1
    )
}

func optionalUsageValue(value: ?Int64): Int64 {
    match (value) { case Some(found) => found; case None => 0 }
}

func providerInputUsageTotal(protocol: ProviderProtocol, usage: LlmWireUsage): Int64 {
    var total = optionalUsageValue(usage.inputTokens)
    if (let ProviderProtocol.Messages <- protocol) {
        for (value in [
            optionalUsageValue(usage.cacheReadTokens),
            optionalUsageValue(usage.cacheWriteTokens)
        ]) {
            total = if (value > 0 && total > Int64.Max - value) { Int64.Max } else { total + value }
        }
    }
    total
}

func decisionOutcomeFrom(blocks: Array<domain.ModelBlock>): domain.DecisionOutcome {
    var refusal = false
    for (block in blocks) {
        match (block.kind) {
            case domain.ModelBlockKind.ToolCall => return domain.DecisionOutcome.ToolCalls
            case domain.ModelBlockKind.Refusal => refusal = true
            case _ => ()
        }
    }
    if (refusal) { domain.DecisionOutcome.Refusal } else { domain.DecisionOutcome.Response }
}

func completionDispositionFrom(
    protocol: ProviderProtocol,
    raw: String,
    outcome: domain.DecisionOutcome
): domain.CompletionDisposition {
    let terminal = match (protocol) {
        case ProviderProtocol.Messages => match (raw) {
            case "end_turn" | "stop_sequence" => domain.CompletionDisposition.Complete
            case "tool_use" => domain.CompletionDisposition.ToolUse
            case "max_tokens" => domain.CompletionDisposition.OutputLimited
            case "refusal" => domain.CompletionDisposition.Complete
            case _ => domain.CompletionDisposition.Unknown
        }
        case ProviderProtocol.Responses => match (raw) {
            case "completed" => domain.CompletionDisposition.Complete
            case "incomplete" => domain.CompletionDisposition.OutputLimited
            case "failed" | "cancelled" => domain.CompletionDisposition.ProtocolIncomplete
            case _ => domain.CompletionDisposition.Unknown
        }
        case ProviderProtocol.Completions => match (raw) {
            case "stop" => domain.CompletionDisposition.Complete
            case "tool_calls" | "function_call" => domain.CompletionDisposition.ToolUse
            case "length" | "max_tokens" => domain.CompletionDisposition.OutputLimited
            case "content_filter" => domain.CompletionDisposition.Filtered
            case _ => domain.CompletionDisposition.Unknown
        }
    }
    match (terminal) {
        case domain.CompletionDisposition.Complete => match (outcome) {
            case domain.DecisionOutcome.ToolCalls => domain.CompletionDisposition.ToolUse
            case _ => terminal
        }
        case _ => terminal
    }
}

func completionDispositionName(value: domain.CompletionDisposition): String {
    match (value) {
        case domain.CompletionDisposition.Complete => "complete"
        case domain.CompletionDisposition.ToolUse => "tool_use"
        case domain.CompletionDisposition.OutputLimited => "output_limited"
        case domain.CompletionDisposition.Filtered => "filtered"
        case domain.CompletionDisposition.ProtocolIncomplete => "protocol_incomplete"
        case domain.CompletionDisposition.Unknown => "unknown"
    }
}

func decodeFixedWireReply(
    source: String,
    dialect: ProviderDialect,
    providerId: String,
    model!: String = "response-model"
): LlmWireReply {
    let codec = codecForDialect(
        dialect,
        model,
        providerId,
        llmWireCapabilities(defaultProviderCapabilities())
    )
    completedWireReply(codec.decodeResponse(source))
}

func completedWireReply(value: LlmWireResponseState): LlmWireReply {
    match (value) {
        case LlmWireResponseState.Terminal(terminal) => completedWireReply(terminal)
        case LlmWireResponseState.Pending(_) => throw LlmWireError(
            LlmWireErrorKind.InvalidWire,
            "llm.pending_response_unaccepted",
            "provider returned a non-terminal response"
        )
    }
}

func completedWireReply(value: LlmWireTerminal): LlmWireReply {
    match (value) {
        case LlmWireTerminal.Completed(reply) => reply
        case LlmWireTerminal.ProviderFailed(failure) => throw LlmWireError(
            LlmWireErrorKind.Http,
            "llm.provider_failed",
            failure.message,
            retryable: failure.retryable,
            httpStatus: failure.httpStatus,
            retryAfterMillis: failure.retryAfterMillis,
            provider: failure.provider,
            providerErrorCode: failure.providerErrorCode,
            providerErrorType: failure.providerErrorType,
            providerRequestId: failure.providerRequestId
        )
        case LlmWireTerminal.Cancelled(failure) => throw LlmWireError(
            LlmWireErrorKind.Cancelled,
            "llm.provider_cancelled",
            failure.message,
            provider: failure.provider,
            providerRequestId: failure.providerRequestId
        )
    }
}

func decodeEventStream(
    source: String,
    provider: ProviderSpec,
    events: domain.ModelEventSink
): LlmWireReply {
    let codec = codecForDialect(
        provider.dialect,
        provider.model,
        provider.provider,
        llmWireCapabilities(provider.capabilities)
    )
    let decoder = codec.newStreamDecoder()
    let toolCallIds = HashMap<String, String>()
    let blocks = ProviderStreamBlocks()
    var pushedTerminal: ?LlmWireTerminal = None
    // The transport callbacks normally deliver one SSE line at a time, but
    // this replay path receives the captured body as one String. Feed it with
    // the same line granularity so llm4cj's bounded per-push event budget is
    // independent of provider buffering and response size.
    let line = ArrayList<Byte>()
    for (byte in source.toArray()) {
        line.add(byte)
        if (byte == b'\n' || byte == b'\r') {
            match (pushStreamReplayChunk(decoder, line.toArray(), provider.protocol, events, toolCallIds, blocks)) {
                case Some(value) => pushedTerminal = Some(value)
                case None => ()
            }
            line.clear()
        }
    }
    if (!line.isEmpty()) {
        match (pushStreamReplayChunk(decoder, line.toArray(), provider.protocol, events, toolCallIds, blocks)) {
            case Some(value) => pushedTerminal = Some(value)
            case None => ()
        }
    }
    let finished = match (decoder.finish()) {
        case LlmWireResult.Ok(value) => value
        case LlmWireResult.Err(error) => throw error
    }
    for (event in finished.events) {
        emitLlmWireEvent(event, provider.protocol, events, blocks, toolCallIds: Some(toolCallIds))
    }
    let terminal = match (finished.terminal) {
        case Some(value) => value
        case None => match (pushedTerminal) {
            case Some(value) => value
            case None => throw LlmWireError(
                LlmWireErrorKind.InvalidWire,
                "llm.stream_terminal_missing",
                "provider stream ended without a terminal response"
            )
        }
    }
    completedWireReply(terminal)
}

func pushStreamReplayChunk(
    decoder: LlmWireStreamDecoder,
    chunk: Array<Byte>,
    protocol: ProviderProtocol,
    events: domain.ModelEventSink,
    toolCallIds: HashMap<String, String>,
    blocks: ProviderStreamBlocks
): ?LlmWireTerminal {
    let update = match (decoder.push(chunk)) {
        case LlmWireResult.Ok(value) => value
        case LlmWireResult.Err(error) => throw error
    }
    for (event in update.events) {
        emitLlmWireEvent(event, protocol, events, blocks, toolCallIds: Some(toolCallIds))
    }
    update.terminal
}

func validateModelRequestContent(request: domain.ModelRequest): domain.Result<Unit> {
    for (message in request.messages) {
        for (block in message.blocks) {
            match (block.kind) {
            case domain.ModelBlockKind.Image =>
                let userRole = match (message.role) {
                    case domain.ModelRole.User => true
                    case domain.ModelRole.Assistant => false
                }
                if (!userRole) {
                    return domain.Result.Err(domain.AgentError(
                        domain.AgentErrorKind.InvalidInput,
                        "model.image_role_invalid",
                        "image input is only valid in user messages"
                    ))
                }
                if (block.image.isNone()) {
                    return domain.Result.Err(domain.AgentError(
                        domain.AgentErrorKind.InvalidInput,
                        "model.image_missing",
                        "image model block is missing image content"
                    ))
                }
            case _ =>
                if (block.image.isSome()) {
                return domain.Result.Err(domain.AgentError(
                    domain.AgentErrorKind.InvalidInput,
                    "model.image_block_kind_invalid",
                    "image content requires an image model block"
                ))
                }
            }
        }
    }
    domain.Result.Ok(())
}


func curlConfig(provider: ProviderSpec, apiKey: String, streaming: Bool): String {
    var result = ""
    for (header in effectiveProviderHeaders(provider, streaming)) {
        result += "header = \"" + header.name + ": " + header.value + "\"\n"
    }
    match (provider.protocol) {
        case ProviderProtocol.Messages =>
            result += "header = \"x-api-key: " + apiKey + "\"\n"
        case ProviderProtocol.Responses => result += "header = \"authorization: Bearer " + apiKey + "\"\n"
        case ProviderProtocol.Completions => result += "header = \"authorization: Bearer " + apiKey + "\"\n"
    }
    result
}

// Expose the non-secret protocol headers as a contract boundary so transports
// other than curl, and focused adapter tests, cannot silently diverge from the
// Messages fast-mode wire contract.
public func providerBetaHeaders(provider: ProviderSpec): Array<String> {
    match (provider.protocol) {
        case ProviderProtocol.Messages => if (provider.messagesFastMode) {
            ["anthropic-beta: fast-mode-2026-02-01"]
        } else {
            []
        }
        case _ => []
    }
}

func configurationError(name: String): domain.Result<String> {
    domain.Result.Err(
        domain.AgentError(
            domain.AgentErrorKind.Configuration,
            "model.missing_api_key",
            "provider API key is missing: " + name,
            fields: [domain.ErrorField("environment", name)]
        )
    )
}

func defaultProviderCredential(provider: ProviderSpec): domain.Result<String> {
    match (getVariable(provider.apiKeyEnv)) {
        case Some(value) =>
            if (value.trimAscii() != "") {
                return domain.Result.Ok(value)
            }
        case None => ()
    }
    if (provider.credentialFile != "" && exists(Path(provider.credentialFile))) {
        try {
            let value = String.fromUtf8(File.readFrom(provider.credentialFile)).trimAscii()
            if (value != "") {
                return domain.Result.Ok(value)
            }
        } catch (error: Exception) {
            return domain.Result.Err(
                domain.AgentError(
                    domain.AgentErrorKind.Configuration,
                    "model.credential_file_invalid",
                    "cannot read provider credential: " + error.message,
                    fields: [
                        domain.ErrorField(
                            "path",
                            provider.credentialFile
                        )
                    ]
                )
            )
        }
    }
    configurationError(provider.apiKeyEnv)
}

func removeFile(path: String): Unit {
    try {
        let (_, _, _) = executeWithOutput("rm", ["-f", path])
    } catch (_: Exception) {
        ()
    }
}
