package shell_plugin

import std.collection.*
import std.io.*
import std.sync.*
import std.time.*
import oros.json.*
import json_support.*

class BrokerPending {
    let invocation: JsonNode
    private let lock = Mutex()
    private var response: ?JsonNode = None
    init(invocation: JsonNode) { this.invocation = invocation }
    func complete(value: JsonNode): Unit { lock.lock(); try { require(response.isNone(), "shell_plugin.duplicate_response"); response = Some(value) } finally { lock.unlock() } }
    func poll(): ?JsonNode { lock.lock(); try { response } finally { lock.unlock() } }
}
class BrokerWindow {
    let invocation: JsonNode
    let startup: Bool
    let refresh: Bool
    let expectedHex: String
    var usedWrite = false
    var inFlight: Int64 = 0
    var requestCount: Int64 = 0
    init(invocation: JsonNode, startup: Bool, expectedHex: String, refresh: Bool) {
        this.invocation = invocation; this.startup = startup; this.expectedHex = expectedHex; this.refresh = refresh
    }
}

// One session, one actual invocation window, bounded stdout/stderr readers. Empty reads are
// local waits, not EOF. No host service request can be emitted while idle.
class BrokerChannel {
    private let output: WireOutput
    private let lock = Mutex()
    private let closed = AtomicBool(false)
    private var window: ?BrokerWindow = None
    private var serial: Int64 = 0
    private let pending = HashMap<String, BrokerPending>()
    private var outStream: ?BrokerInput = None
    private var errStream: ?BrokerInput = None
    init(output: WireOutput) {
        this.output = output; outStream = Some(BrokerInput(this, "stdout")); errStream = Some(BrokerInput(this, "stderr"))
    }
    public prop stdout: InputStream { get() { outStream.getOrThrow() } }
    public prop stderr: InputStream { get() { errStream.getOrThrow() } }
    func isClosed(): Bool { closed.load() }
    func openWindow(invocation: JsonNode, startup: Bool): Unit { openWindow(invocation, startup, "") }
    func openWindow(invocation: JsonNode, startup: Bool, expectedHex: String): Unit {
        lock.lock(); try {
            require(!closed.load() && window.isNone() && pending.isEmpty(), "shell_plugin.session_unavailable")
            window = Some(BrokerWindow(invocation, startup, expectedHex, false))
        } finally { lock.unlock() }
    }
    func openRefreshWindow(invocation: JsonNode): Unit {
        lock.lock(); try {
            require(!closed.load() && window.isNone() && pending.isEmpty(), "shell_plugin.session_unavailable")
            window = Some(BrokerWindow(invocation, true, "", true))
        } finally { lock.unlock() }
    }
    func closeWindow(): Unit {
        lock.lock(); let captured = try { let old = window; window = None; old } finally { lock.unlock() }
        let deadline = MonoTime.now() + Duration.second * 2
        while (true) {
            lock.lock(); let drained = try { captured.isNone() || captured.getOrThrow().inFlight == 0 } finally { lock.unlock() }
            if (drained) { return }
            if (closed.load() || MonoTime.now() >= deadline) { abort(); throw PluginFailure("shell_plugin.poll_drain_failed") }
            sleep(Duration.millisecond * 1)
        }
    }
    func receive(frame: JsonNode): Unit {
        if (closed.load()) { return }
        lock.lock()
        let request = try { pending.get(text(frame, "request_id")) } finally { lock.unlock() }
        require(request.isSome() && sameIdentity(frame, request.getOrThrow().invocation), "shell_plugin.response_identity_invalid")
        request.getOrThrow().complete(frame)
    }
    // None means the read gate is idle; it must never become InputStream EOF.
    func request(service: String, arguments: JsonNode, writing!: Bool = false, bytesHex!: String = ""): ?JsonNode {
        lock.lock()
        let admitted = try {
            if (closed.load()) { throw PluginFailure("shell_plugin.session_closed") }
            if (window.isNone()) {
                if (writing) { throw PluginFailure("shell_plugin.write_outside_invocation") }
                return None
            }
            let active = window.getOrThrow()
            var selectedService = service
            var selectedArguments = arguments
            // Directory refresh has its own existing 25 ms Host read window.
            // Normal startup/active stdout stays at 1000 ms; stderr stays zero.
            if (active.refresh && service == "process.channel.read" && text(arguments, "stream") == "stdout") {
                selectedArguments = jsonObject([
                    JsonObjectEntry("stream", field(arguments, "stream")),
                    JsonObjectEntry("max_bytes", field(arguments, "max_bytes")),
                    JsonObjectEntry("wait_ms", jsonNumber(min(number(arguments, "wait_ms"), 25).toString())),
                    JsonObjectEntry("encoding", field(arguments, "encoding"))])
            }
            if (writing) {
                if (active.startup) {
                    selectedService = if (active.refresh) { "process.channel.refresh.write" } else { "process.channel.startup.write" }
                    selectedArguments = jsonObject([JsonObjectEntry("bytes_hex", jsonString(bytesHex))])
                } else {
                    require(!active.usedWrite && bytesHex == active.expectedHex, "shell_plugin.write_not_prepared")
                    active.usedWrite = true
                    selectedService = "process.channel.write"
                    selectedArguments = jsonObject([JsonObjectEntry("intent_id", jsonString("shell-call"))])
                }
            }
            require(active.requestCount < 4096, "shell_plugin.service_request_limit")
            active.requestCount += 1; active.inFlight += 1; serial += 1
            let id = "shell-channel-" + serial.toString()
            let entry = BrokerPending(active.invocation); pending.add(id, entry)
            (active, id, entry, selectedService, selectedArguments)
        } finally { lock.unlock() }
        let (active, id, entry, selectedService, selectedArguments) = admitted
        try {
            let entries = envelope(active.invocation, "service_request")
            entries.add(JsonObjectEntry("request_id", jsonString(id)))
            entries.add(JsonObjectEntry("service", jsonString(selectedService)))
            entries.add(JsonObjectEntry("arguments", selectedArguments))
            output.writeGuarded(jsonObject(entries.toArray()), { => !closed.load() })
            let deadline = MonoTime.now() + Duration.second * 5
            while (!closed.load() && MonoTime.now() < deadline) {
                match (entry.poll()) {
                    case Some(frame) =>
                        require(boolean(frame, "ok"), "shell_plugin.channel_service_failed")
                        return Some(field(frame, "result"))
                    case None => sleep(Duration.millisecond * 1)
                }
            }
            abort(); throw PluginFailure("shell_plugin.channel_response_timeout")
        } finally {
            lock.lock(); try { pending.remove(id); active.inFlight -= 1 } finally { lock.unlock() }
        }
    }
    public func write(bytes: Array<Byte>): Unit {
        require(!bytes.isEmpty() && bytes.size <= 30720, "shell_plugin.rpc_frame_limit")
        let result = request("", jsonObject([]), writing: true, bytesHex: hex(bytes)).getOrThrow()
        require(number(result, "written_bytes") == bytes.size, "shell_plugin.write_ack_invalid")
        // Receipt identity is required for every approved active write. Startup
        // writes settle within the actual canonical lifecycle root instead.
        lock.lock(); let activeWrite = try { window.isSome() && !window.getOrThrow().startup } finally { lock.unlock() }
        if (activeWrite) { require(text(result, "receipt_id") != "", "shell_plugin.write_receipt_missing") }
    }
    public func flush(): Unit { require(!closed.load(), "shell_plugin.session_closed") }
    public func abort(): Unit { closed.store(true) }
    public func stop(_: Int64): Unit { abort() }
    public func close(): Unit { abort() }
}

class BrokerInput <: InputStream {
    private let channel: BrokerChannel
    private let stream: String
    private var buffered: Array<Byte> = []
    private var offset: Int64 = 0
    private var eof = false
    init(channel: BrokerChannel, stream: String) { this.channel = channel; this.stream = stream }
    public func read(buffer: Array<Byte>): Int64 {
        if (buffer.isEmpty()) { return 0 }
        while (true) {
            if (channel.isClosed()) { return 0 }
            if (offset < buffered.size) {
                let count = if (buffer.size < buffered.size - offset) { buffer.size } else { buffered.size - offset }
                for (index in 0..count) { buffer[index] = buffered[offset + index] }
                offset += count; return count
            }
            if (eof) { return 0 }
            let response = channel.request("process.channel.read", jsonObject([
                JsonObjectEntry("stream", jsonString(stream)), JsonObjectEntry("max_bytes", jsonNumber("32768")),
                JsonObjectEntry("encoding", jsonString("base64")),
                JsonObjectEntry("wait_ms", jsonNumber(if (stream == "stderr") { "0" } else { "1000" }))]))
            match (response) {
                case None => sleep(Duration.millisecond * 5)
                case Some(value) =>
                    exact(value, ["bytes_base64", "eof"])
                    require(field(value, "bytes_base64").unifiedKind == UnifiedJsonKind.Text &&
                        field(value, "eof").unifiedKind == UnifiedJsonKind.Boolean, "shell_plugin.channel_response_invalid")
                    // A channel chunk may split UTF-8 or contain arbitrary
                    // binary bytes. The frame reader validates text later.
                    buffered = shellChannelBase64(text(value, "bytes_base64")); offset = 0; eof = boolean(value, "eof")
                    if (buffered.isEmpty() && !eof) {
                        // Host callbacks are synchronous. Empty stderr polling
                        // must not block the stdout/artifact service path.
                        let until = MonoTime.now() + Duration.millisecond * (if (stream == "stderr") { 1000 } else { 2 })
                        while (!channel.isClosed() && MonoTime.now() < until) { sleep(Duration.millisecond * 10) }
                    }
            }
        }
        0
    }
}
