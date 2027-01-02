/* Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/server_connection.cj, Apache-2.0. Push reserves and
 * publishes through the existing connection, stream registry and writer. */
package oros.http

import oros.http.h2.{Http2StreamId, Http2StreamLimitException}
import oros.io.{DirectResource, DirectWriter, IOOptions}
import oros.time.Clock
import std.collection.ArrayList

/**
 * 服务端对一条已承诺推送响应的写入及关闭权限。
 */
public class Http2OutgoingPush <: DirectResource {
    private let connection: Http2Connection
    private let stream: Http2Stream

    init(connection: Http2Connection, stream: Http2Stream) { this.connection = connection; this.stream = stream }
    /**
     * 读取推送所用的流标识。
     * @return 推送所用的流标识。
     */
    public prop id: Http2StreamId { get() { stream.id } }
    /**
     * 读取推送操作使用的连接时钟。
     * @return 推送操作使用的连接时钟。
     */
    public prop clock: Clock { get() { stream.clock } }

    /**
     * 发布推送响应头，若随头结束则等待实际写完。
     * @param status 响应状态码。
     * @param fields 普通字段名值对，默认空数组。
     * @param endStream 是否随头结束响应，默认否。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalArgumentException 状态或字段不合法。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func sendHead(status: Int64, fields!: Array<(String, String)> = [], endStream!: Bool = false,
        options!: IOOptions = IOOptions()): Unit {
        connection.sendResponseHead(stream, status, regular: fields, endStreamOnHeaders: endStream, options: options)
        if (endStream) { stream.endLocalStream(options: options) }
    }

    /**
     * 取得推送正文的写入端。
     * @return 本推送流的借用写入端。
     */
    public func output(): DirectWriter { stream.output() }
    /**
     * 结束推送发送方向并等待写完。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalStateException 当前状态不允许该操作。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func finish(options!: IOOptions = IOOptions()): Unit { stream.endLocalStream(options: options) }
    /**
     * 关闭推送流，不关闭父请求。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func close(options!: IOOptions = IOOptions()): Unit { stream.close(options: options) }
    /**
     * 中止本次推送。
     */
    public func abort(): Unit { stream.abort() }
    /**
     * 检查推送流是否已关闭。
     * @return 推送流已关闭时为真。
     */
    public func isClosed(): Bool { stream.isClosed() }
}

/**
 * 为已领取的请求预留同源无正文 GET 推送，须服务端与对端均允许；不调度处理器或自动发送响应。
 * @param connection 服务端连接。
 * @param parent 已领取的父请求流。
 * @param url 与父请求同源的绝对地址。
 * @param fields 普通字段名值对，默认空数组。
 * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
 * @return 由调用方写响应并关闭的推送流。
 * @throws IllegalArgumentException 非同源、父流无效、携带正文或代理凭据。
 * @throws IllegalStateException 未允许推送或连接未就绪。
 * @throws Http2StreamLimitException 并发流额度耗尽。
 * @throws IllegalArgumentException 期限与时钟域不符。
 * @throws IOException 操作被停止、超时或传输失败。
 */
public func pushHttp2(connection: Http2Connection, parent: Http2Stream, url: String,
    fields!: Array<(String, String)> = [], options!: IOOptions = IOOptions()): Http2OutgoingPush {
    options.checkActive(connection.clock)
    let origin = HttpOrigin.parse(url)
    let scheme = if (origin.isSecure) { "https" } else { "http" }
    if (fields.any({ field => http1ProxyOwnedHeader(field[0]) })) {
        throw IllegalArgumentException("HTTP/2 push request cannot carry proxy credentials")
    }
    let encoded = encodeHttp2RequestFields("GET", scheme, origin.authority, origin.requestTarget, fields)
    let length = try { parseContentLengths(http2OutgoingLengths(encoded)) }
        catch (failure: Http1FramingException) { throw IllegalArgumentException(failure.message) }
    if (let Some(count) <- length && count != 0) { throw IllegalArgumentException("HTTP/2 push request has a body") }
    connection.beginServerPush(parent, origin, encoded, options)
}

// All uses hold the connection gate; inspect a stream under its own gate.
// A queued irrevocable HPACK batch and an active DATA write still own slots.
class Http2LocalPushes {
    private let maxConcurrent: Int64
    private let streams = ArrayList<Http2Stream>()

    init(maxConcurrent: UInt32) { this.maxConcurrent = Int64(maxConcurrent) }

    func stage(stream: Http2Stream): Unit {
        var index = streams.size
        while (index > 0) {
            index--
            if (streams[index].canReleaseLocalPush()) { let _ = streams.remove(at: index) }
        }
        if (streams.size >= maxConcurrent) { throw Http2StreamLimitException("HTTP/2 server push capacity is exhausted") }
        streams.add(stream)
    }

    func retract(id: Http2StreamId): Unit {
        if (!streams.isEmpty() && streams[streams.size - 1].id.value == id.value) {
            let _ = streams.remove(at: streams.size - 1)
        }
    }

    func hasOutstanding(): Bool {
        for (stream in streams) {
            if (!stream.canReleaseLocalPush()) { return true }
        }
        false
    }
}

func requireServerPushOrigin(origin: HttpOrigin, parent: Http2RequestHead): Unit {
    let authority = if (parent.authority.isEmpty()) { parent.fields.first("host").getOrThrow() }
        else { parent.authority }
    let parentOrigin = HttpOrigin.parse("${parent.scheme}://${authority}/")
    if (!origin.sameOrigin(parentOrigin)) { throw IllegalArgumentException("HTTP/2 push must stay on the parent origin") }
}
