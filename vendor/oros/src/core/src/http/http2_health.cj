/* Caller-driven RFC 9113 PING tracking. This state owns no timer, socket,
 * queue or thread. Adapted from Wirestack's H2 health state machine. */
package oros.http

import std.deriving.Derive
import std.sync.Monitor
import oros.http.h2.{Http2Frame, encodeHttp2Ping, http2FrameTypeCode}
import oros.time.{Clock, MonotonicInstant}

/**
 * 通过空闲后发送 PING 并限时等待应答判断连接健康。
 */
public class Http2HealthPolicy {
    /**
     * 记录发起探测前的空闲时长。
     * @return 发起探测前的空闲时长。
     */
    public let idleTimeout: Duration
    /**
     * 记录等待 PING 确认的最长时长。
     * @return 等待 PING 确认的最长时长。
     */
    public let pingTimeout: Duration

    /**
     * 设置空闲探测和应答预算。
     * @param idleTimeout 空闲时长，默认 30 秒。
     * @param pingTimeout 探测超时，默认 10 秒。
     * @throws IllegalArgumentException 任一时长非正。
     */
    public init(idleTimeout!: Duration = 30 * Duration.second, pingTimeout!: Duration = 10 * Duration.second) {
        if (idleTimeout <= Duration.Zero || pingTimeout <= Duration.Zero) {
            throw IllegalArgumentException("HTTP/2 health budgets must be positive")
        }
        this.idleTimeout = idleTimeout
        this.pingTimeout = pingTimeout
    }
}

/**
 * HTTP/2 健康探测的当前状态。
 */
@Derive[Equatable, ToString]
public enum Http2HealthState {
    /**
     * 连接健康，无未决探测。
     */
    | Healthy
    /**
     * 已发起探测，等待确认。
     */
    | ProbePending
    /**
     * 探测判定连接不可用。
     */
    | Unhealthy
    /**
     * 连接已关闭，不再探测。
     */
    | Closed
}

/**
 * 一次健康轮询的判定、待写探测和下次检查时刻。
 */
public struct Http2HealthPoll {
    /**
     * 记录本次轮询后的健康状态。
     * @return 本次轮询后的健康状态。
     */
    public let state: Http2HealthState
    /**
     * 记录本次生成的探测写入票据，无新探测时为 None。
     * @return 本次生成的探测写入票据，无新探测时为 None。
     */
    public let probe: ?Http2WriteTicket
    /**
     * 记录下次应轮询的单调时刻，无计划时为 None。
     * @return 下次应轮询的单调时刻，无计划时为 None。
     */
    public let nextCheck: ?MonotonicInstant

    init(state: Http2HealthState, probe: ?Http2WriteTicket, nextCheck: ?MonotonicInstant) {
        this.state = state
        this.probe = probe
        this.nextCheck = nextCheck
    }
}

class Http2HealthWatch {
    private let gate = Monitor()
    private let clock: Clock
    private let policy: Http2HealthPolicy
    private var current = Http2HealthState.Healthy
    private var due: MonotonicInstant
    private var payload: ?Array<Byte> = None
    private var sequence: UInt64 = 0u64

    init(clock: Clock, policy: Http2HealthPolicy) {
        this.clock = clock
        this.policy = policy
        due = clock.now() + policy.idleTimeout
    }

    func usable(): Bool {
        synchronized(gate) { current == Http2HealthState.Healthy || current == Http2HealthState.ProbePending }
    }

    func outbound(): Unit {
        synchronized(gate) {
            if (current == Http2HealthState.Healthy) { due = clock.now() + policy.idleTimeout }
        }
    }

    func inbound(frame: Http2Frame): Bool {
        synchronized(gate) {
            if (current == Http2HealthState.Healthy) {
                due = clock.now() + policy.idleTimeout
            } else if (current == Http2HealthState.ProbePending && http2FrameTypeCode(frame.header.frameType) == 6u8 &&
                frame.header.flags.isAck() && frame.payload == payload.getOrThrow()) {
                // Late or unsolicited ACKs cannot make an expired probe healthy.
                let now = clock.now()
                let expired = now >= due
                if (expired) { current = Http2HealthState.Unhealthy }
                else { current = Http2HealthState.Healthy; due = now + policy.idleTimeout }
                payload = None
                return expired
            }
            false
        }
    }

    func poll(writer: Http2WriteScheduler): Http2HealthPoll {
        synchronized(gate) {
            match (current) {
                case Http2HealthState.Closed | Http2HealthState.Unhealthy => return Http2HealthPoll(current, None, None)
                case _ => ()
            }
            let now = clock.now()
            if (now < due) { return Http2HealthPoll(current, None, Some(due)) }
            if (current == Http2HealthState.ProbePending) {
                current = Http2HealthState.Unhealthy
                payload = None
                return Http2HealthPoll(current, None, None)
            }
            // The high bit is reserved for cancelled Push-parent fences.
            let next = if (sequence == 0x7fffffffffffffffu64) { 1u64 } else { sequence + 1u64 }
            let bytes = Array<Byte>(8, { index => UInt8((next >> (56 - 8 * index)) & 0xffu64) })
            let ticket = writer.enqueue(encodeHttp2Ping(bytes))
            sequence = next
            current = Http2HealthState.ProbePending
            due = now + policy.pingTimeout
            payload = Some(bytes)
            Http2HealthPoll(current, Some(ticket), Some(due))
        }
    }

    func close(): Unit {
        synchronized(gate) { current = Http2HealthState.Closed; payload = None }
    }
}
