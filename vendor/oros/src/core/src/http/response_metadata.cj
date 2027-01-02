package oros.http

import oros.http.h2.{Http2ErrorCode, Http2ErrorScope, Http2ProtocolException, Http2StreamId}
import std.collection.ArrayList

/**
 * HTTP/2 客户端可选的响应头策略，不改变现有分帧与 DATA 限制。缺少长度声明不等同于零且不限制流式读取。
 */
public struct Http2ResponsePolicy {
    /**
     * 记录是否保留信息响应头内容，关闭时仍计数。
     * @return 是否保留信息响应头内容，关闭时仍计数。
     */
    public let retainInformational: Bool
    /**
     * 记录声明正文长度的字节上限，None 不额外限制。
     * @return 声明正文长度的字节上限，None 不额外限制。
     */
    public let maxDeclaredResponseBytes: ?Int64

    /**
     * 配置响应头保留和声明长度准入；HEAD、304 不按表示长度占用正文额度。
     * @param retainInformational 默认仅计数，不保存信息头。
     * @param maxDeclaredResponseBytes 声明的正文净字节上限，默认无，零仅允许已知正文长度为零或无声明。
     * @throws IllegalArgumentException 声明长度上限为负。
     */
    public init(retainInformational!: Bool = false, maxDeclaredResponseBytes!: ?Int64 = None) {
        if (let Some(limit) <- maxDeclaredResponseBytes && limit < 0) {
            throw IllegalArgumentException("Negative declared response length limit")
        }
        this.retainInformational = retainInformational
        this.maxDeclaredResponseBytes = maxDeclaredResponseBytes
    }

    // Called after framing validation. HEAD and 304 have zero remaining body
    // bytes even when their representation length is nonzero. A tunnel has none.
    func admit(id: Http2StreamId, remaining: ?Int64): Unit {
        if (let Some(limit) <- maxDeclaredResponseBytes && let Some(length) <- remaining && length > limit) {
            throw Http2ProtocolException(Http2ErrorCode.Cancel, Http2ErrorScope.Stream(id),
                "Declared response length exceeds the configured limit")
        }
    }
}

/**
 * 已验证的最终或信息响应头，普通字段不包含 HTTP/2 伪字段。
 */
public struct HttpResponseHead {
    /**
     * 记录响应的三位状态码。
     * @return 响应的三位状态码。
     */
    public let status: UInt16
    /**
     * 记录HTTP/1.1 原因短语，可为空串；HTTP/2 为 None。
     * @return HTTP/1.1 原因短语，可为空串；HTTP/2 为 None。
     */
    public let reason: ?String
    /**
     * 记录去除伪字段的有序普通字段集合。
     * @return 去除伪字段的有序普通字段集合。
     */
    public let headers: HttpHeaders
    /**
     * 记录声明的字节数而非剩余长度，显式零与缺失不同，成功 CONNECT 为 None。
     * @return 声明的字节数而非剩余长度，显式零与缺失不同，成功 CONNECT 为 None。
     */
    public let declaredContentLength: ?Int64

    init(head: Http1ResponseHead) {
        status = head.status
        reason = Some(head.reason)
        headers = head.headers
        declaredContentLength = parseContentLengths(head.headers.getAll("content-length"))
    }

    init(head: Http2ResponseHead, tunnel: Bool) {
        status = UInt16(head.status)
        reason = None
        headers = HttpHeaders(head.fields, regularStart: 1)
        declaredContentLength = if (tunnel) { None<Int64> } else { parseContentLengths(head.fields.all("content-length")) }
    }
}

/**
 * 一次性响应元数据快照，不随后续输入更新，尾部只有在分帧验证通过后可见。
 */
public struct HttpResponseMetadata {
    /**
     * 记录最终响应头，不会以信息响应替代。
     * @return 最终响应头，不会以信息响应替代。
     */
    public let head: HttpResponseHead
    /**
     * 记录最终响应前收到的信息头数量。
     * @return 最终响应前收到的信息头数量。
     */
    public let informationalCount: Int64
    /**
     * 记录调用方拥有的有序信息头数组，None 表示未保留而非没有收到。
     * @return 调用方拥有的有序信息头数组，None 表示未保留而非没有收到。
     */
    public let interim: ?Array<HttpResponseHead>
    /**
     * 记录已验证的尾部字段，None 可能表示尚未收到，不代表 EOF。
     * @return 已验证的尾部字段，None 可能表示尚未收到，不代表 EOF。
     */
    public let trailer: ?HttpTrailer

    init(response: Http1Response) {
        head = HttpResponseHead(response.head)
        let prior = response.interim
        informationalCount = prior.size
        interim = Some(prior.map { value => HttpResponseHead(value) })
        trailer = response.body.trailer
    }

    init(finalHead: Http2ResponseHead, prior: ?ArrayList<Http2ResponseHead>, tail: ?Http2HeaderList,
        tunnel: Bool, retained: Bool) {
        head = HttpResponseHead(finalHead, tunnel)
        informationalCount = finalHead.informational
        interim = if (let Some(list) <- prior) {
            Some(Array<HttpResponseHead>(list.size, { i => HttpResponseHead(list[i], false) }))
        } else if (retained) { Some(Array<HttpResponseHead>()) } else { None<Array<HttpResponseHead>> }
        trailer = tail.map { fields => HttpTrailer(headers: HttpHeaders(fields, regularStart: 0)) }
    }
}
