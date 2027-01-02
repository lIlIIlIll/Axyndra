/* Adapted from Wirestack src/http/redirect.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0).
 * Oros resolves references with oros.url, validates raw authorities and
 * refuses ambiguous Location fields. The policy neither opens nor drains a body. */
package oros.http

import oros.io.IOOptions
import oros.url.{parse as parseReference, render, resolve}

/**
 * 重定向决策被拒绝的原因。
 */
public enum HttpRedirectErrorCode {
    /** 已达到允许跟随的跳数。 */ | TooManyRedirects /** 策略禁止从 HTTPS 降级到 HTTP。 */ | InsecureDowngrade /** Location 重复或无法解析为合法目标。 */ | InvalidLocation /** 下一跳需要重新发送一次性正文。 */ | BodyNotReplayable
}

/**
 * 报告重定向策略或目标校验失败。
 */
public class HttpRedirectException <: Exception {
    /**
     * 记录本次重定向失败的分类。
     * @return 本次重定向失败的分类。
     */
    public let code: HttpRedirectErrorCode
    /**
     * 记录解析等操作的原始异常，没有关联异常时为 None。
     * @return 解析等操作的原始异常，没有关联异常时为 None。
     */
    public let cause: ?Exception
    init(code: HttpRedirectErrorCode, message: String, cause!: ?Exception = None) {
        super(message)
        this.code = code
        this.cause = cause
    }
}

/**
 * 控制显式跟随重定向时的跳数、降级和中间响应排空行为。
 */
public struct HttpRedirectPolicy {
    /**
     * 记录是否允许构造下一跳请求。
     * @return 是否允许构造下一跳请求。
     */
    public let followRedirects: Bool
    /**
     * 记录最多跟随的重定向次数，不含初始请求。
     * @return 最多跟随的重定向次数，不含初始请求。
     */
    public let maximumRedirects: Int64
    /**
     * 记录是否允许 HTTPS 降级到 HTTP。
     * @return 是否允许 HTTPS 降级到 HTTP。
     */
    public let allowHttpsDowngrade: Bool
    /**
     * 记录每个中间响应最多排空的正文净字节数，不限制传输预读。
     * @return 每个中间响应最多排空的正文净字节数，不限制传输预读。
     */
    public let maximumDrainBytes: Int64

    /**
     * 配置重定向处理，不会使常规 request 自动跟随。
     * @param followRedirects 默认跟随。
     * @param maximumRedirects 零至 100，默认 10。
     * @param allowHttpsDowngrade 默认禁止降级。
     * @param maximumDrainBytes 排空字节上限，默认 65536，零不排空。
     * @throws IllegalArgumentException 跳数不在范围内或排空上限为负。
     */
    public init(followRedirects!: Bool = true, maximumRedirects!: Int64 = 10,
        allowHttpsDowngrade!: Bool = false, maximumDrainBytes!: Int64 = 64 * 1024) {
        if (maximumRedirects < 0 || maximumRedirects > 100 || maximumDrainBytes < 0) {
            throw IllegalArgumentException("Invalid HTTP redirect limits")
        }
        this.followRedirects = followRedirects
        this.maximumRedirects = maximumRedirects
        this.allowHttpsDowngrade = allowHttpsDowngrade
        this.maximumDrainBytes = maximumDrainBytes
    }

    /**
     * 解析相对位置，跨源去除认证和 Cookie，每跳重建 Host。303 或 POST 遇到 301、302 时去除正文并改用 GET，HEAD 保持方法。
     * @param origin 当前请求源站。
     * @param request 当前方法与正文。
     * @param response 当前响应头。
     * @param redirectsFollowed 已跟随次数，默认零。
     * @param limits 消息大小限制，默认 HttpLimits()。
     * @return 下一目标和请求，未启用、状态不适用或无 Location 时为 None。
     * @throws IllegalArgumentException 已跟随次数为负或重建字段超限。
     * @throws HttpRedirectException 地址歧义或非法、降级被拒、正文不能重放或跳数超限。
     */
    public func nextRequest(origin: HttpOrigin, request: Http1ClientRequest, response: Http1ResponseHead,
        redirectsFollowed!: Int64 = 0, limits!: HttpLimits = HttpLimits()): ?(HttpOrigin, Http1ClientRequest) {
        let status = response.status
        if (!followRedirects || !(status == 301 || status == 302 || status == 303 || status == 307 || status == 308)) {
            return None
        }
        let locations = response.headers.getAll("Location")
        if (locations.isEmpty()) { return None }
        if (locations.size != 1) { throw HttpRedirectException(InvalidLocation, "Ambiguous Location") }
        if (redirectsFollowed < 0) { throw IllegalArgumentException("Invalid redirect count") }
        if (redirectsFollowed >= maximumRedirects) { throw HttpRedirectException(TooManyRedirects, "Redirect limit reached") }
        let target = try {
            let location = locations[0]
            let scheme = if (origin.isSecure) { "https" } else { "http" }
            let ref = parseReference(location)
            if (ref.hasAuthority) {
                let _ = HttpOrigin.parse(if (ref.scheme.isSome()) { location } else { "${scheme}:${location}" })
            }
            HttpOrigin.parse(render(resolve(parseReference("${scheme}://${origin.authority}${origin.requestTarget}"), ref)))
        } catch (error: Exception) {
            throw HttpRedirectException(InvalidLocation, "Invalid redirect Location", cause: error)
        }
        if (origin.isSecure && !target.isSecure && !allowHttpsDowngrade) {
            throw HttpRedirectException(InsecureDowngrade, "HTTPS downgrade is disabled")
        }
        let rewrite = status == 303 || ((status == 301 || status == 302) && request.method.value == "POST")
        if (!rewrite) {
            if (let Some(body) <- request.body) {
                match (body.ownership) {
                    case HttpBodyOwnership.OneShot => throw HttpRedirectException(BodyNotReplayable, "Cannot replay one-shot body")
                    case HttpBodyOwnership.Replayable => ()
                }
            }
        }
        let method = if (rewrite && request.method.value != "HEAD") { HttpMethod("GET") } else { request.method }
        let crossOrigin = !origin.sameOrigin(target)
        let fields = HttpHeaders.builder(limits: limits)
        for (entry in request.headers.entries) {
            let omit = match (entry.name.toAsciiLower()) {
                case "host" => true // Always derived by the target connection.
                case "content-length" | "transfer-encoding" | "content-type" | "content-encoding" | "trailer" |
                    "content-language" | "content-location" | "content-range" | "content-disposition" |
                    "content-digest" | "repr-digest" | "digest" | "content-md5" | "expect" => rewrite
                case "authorization" | "proxy-authorization" | "cookie" | "cookie2" => crossOrigin
                case _ => false
            }
            if (!omit) { fields.add(entry.name, entry.value) }
        }
        Some((target, Http1ClientRequest(method, request.timeouts, continueWait: request.continueWait,
            headers: fields.build(), body: if (rewrite) { None } else { request.body })))
    }
}

/* Payload bound, not a bound on transport prefetch. No extra probe when all
 * budget was spent: release discards unless the actual framing proved EOF. */
func drainHttp1Body(body: Http1BodyReader, maximum: Int64, options: IOOptions): Unit {
    if (maximum == 0 || body.isComplete) { return }
    let scratch = Array<Byte>(min(maximum, 8192), repeat: 0)
    var remaining = maximum
    while (remaining > 0 && !body.isComplete) {
        let n = body.read(scratch[..min(remaining, scratch.size)], options: options)
        if (n == 0) { break }
        remaining -= n
    }
}
