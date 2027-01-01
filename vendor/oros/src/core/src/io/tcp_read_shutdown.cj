package oros.io

import oros.time.Clock

/** 仅 TCP 绑定可选的读半关闭能力；执行系统调用前必须先移交裁决权。 */
public interface AttachedTcpReadShutdown <: AttachedProvider {
    /**
     * 执行接收方向关闭，并通过专用发布接口报告真实执行结果和停止裁决。
     *
     * @param admission 与当前请求对应的原始准入凭据。
     * @param context 宿主捕获的调用方、停止源与互斥槽信息。
     * @param nativeBytes 该次准入可用的原生字节预算。
     */
    func invokeShutdownRead(admission: Admission, context: CallContext, nativeBytes: Int64): Unit
}

/** 独立于停止仲裁和清理失败的接收方向关闭事实。 */
public enum TcpReadShutdownOutcome {
    /** 未执行系统调用，不能据此认定读方向已结束。 */
    | NotExecuted
    /** 底层已成功关闭接收方向，即使公开结果为停止。 */
    | Succeeded
    /** 底层关闭失败，携带正的原生错误码。 */
    | Failed(Int32)
}

/** 专用于接收方向关闭的宿主发布通道，同时保存实际执行事实和公开裁决。 */
public interface ProviderTcpReadShutdown {
    /**
     * 替代普通 publish 封存接收关闭结果。若已委托，须在此后释放裁决权并调用 authorityRetired。
     *
     * @param admission 与当前请求对应的原始准入凭据。
     * @param completion 按最终精确进度构造的完成记录。
     * @param outcome 是否实际执行及原生结果；停止胜出也须如实报告。
     * @throws IllegalStateException 准入失效、重复发布、执行事实和完成状态不一致或进度非零。
     */
    func publishReadShutdown(admission: Admission, completion: Completion, outcome: TcpReadShutdownOutcome): Unit
}

/** 与 TCP 绑定共享生命周期的读半关闭控制，不取得独立端点所有权。 */
protected class TcpReadShutdownControl <: ClockedIO {
    private let state: FileState

    init(state: FileState) { this.state = state }

    /**
     * 为本资源的绝对截止时间选择时钟域。
     *
     * @return 提供方引擎绑定的时钟。
     */
    public prop clock: Clock { get() { state.engine.clockSource() } }

    /**
     * 在读方向提交并等待接收关闭，不终结写方向。实际成功后重复请求不再执行系统调用。
     *
     * @param options 本次调用的取消令牌和同域绝对截止时间，默认不额外限制。
     * @throws IOException 绑定已关闭、槽或预算不可用、停止胜出或原生接收关闭失败。
     * @throws IllegalArgumentException 截止时间与所用时钟不在同一时间域。
     * @throws IllegalStateException 调用未处于已注册的任务作用域。
     */
    public func shutdownRead(options!: IOOptions = IOOptions()): Unit {
        state.engine.shutdownRead(state, options)
    }
}

/**
 * 按已连接 TCP 适配器的能力提取接收关闭控制。
 *
 * @param views 待查询能力的同一绑定的流视图。
 * @return 绑定显式支持该能力时返回控制对象，否则为 None。
 */
protected func tcpReadShutdownControl(views: StreamViews): Option<TcpReadShutdownControl> {
    if (let Some(state) <- views.direct.tcpOptionState()) {
        if (state.readShutdownBound) { return Some(TcpReadShutdownControl(state)) }
    }
    None
}

func validReceiveRecord(a: Admission, completion: Completion, outcome: ?TcpReadShutdownOutcome): Bool {
    if (!a.shuttingRead) { return outcome.isNone() }
    if (completion.value != 0 || a.invalidReadRecord) { return false }
    if (let Some(fact) <- outcome) {
        return validShutdownOutcome(fact, completion, a.delegated)
    }
    false
}

func validShutdownOutcome(fact: TcpReadShutdownOutcome, result: Completion, delegated: Bool): Bool {
    if (let NotExecuted <- fact) { return !result.succeeded }
    if (!delegated || result.raised.isSome() || result.raisedError.isSome()) { return false }
    let stopped = result.status == IOErrorKind.Cancelled.statusCode || result.status == IOErrorKind.Closed.statusCode ||
        result.status == IOErrorKind.TimedOut.statusCode
    if (let Failed(code) <- fact) {
        if (code <= 0) { return false }
        if (result.status == code) { return result.causeNativeStatus == 0 || result.causeNativeStatus == code }
        if (!stopped || result.laterCauseCount == 0) { return false }
        let (kind, native, _) = result.laterCause(result.laterCauseCount - 1)
        return result.causeNativeStatus == 0 && kind == IOErrorKind.Other.statusCode && native == code
    }
    result.causeNativeStatus == 0 && (result.succeeded || stopped)
}
