package oros.net

import oros.bytes.ByteView

/**
 * 记录单条数据报的来源和截断前后的长度；空报文不表示 EOF。
 */
public struct UnixDatagram {
    /**
     * 数据报的实际来源。
     *
     * @return 内核报告的 Unix 源地址，可以是未命名端点。
     */
    public let source: UnixEndpoint
    /**
     * 本次保留的正文长度。
     *
     * @return 已复制的字节数，可能为零。
     */
    public let transferred: Int64
    /**
     * 截断前的数据报长度。
     *
     * @return 原始正文的总字节数。
     */
    public let datagramBytes: Int64

    /**
     * 核对已保留的前缀与原始报文的长度关系。
     *
     * @param source 内核报告的 Unix 源地址，可以是未命名端点。
     * @param transferred 实际保留的非负字节数。
     * @param datagramBytes 截断前的报文字节数。
     * @throws IllegalArgumentException 前缀长度为负或超过原始长度。
     */
    public init(source: UnixEndpoint, transferred: Int64, datagramBytes: Int64) {
        if (transferred < 0 || datagramBytes < transferred) {
            throw IllegalArgumentException("Datagram prefix must fit the datagram")
        }
        this.source = source
        this.transferred = transferred
        this.datagramBytes = datagramBytes
    }

    /**
     * 区分收到空报文和零容量截断。
     *
     * @return 仅当保留的字节数小于原长时为真。
     */
    public prop truncated: Bool { get() { transferred < datagramBytes } }
}

/**
 * 单条 Unix 域数据报的只读前缀和原始长度记录。
 */
public struct UnixDatagramReceiveResult {
    /**
     * 保留截断前的报文信息。
     *
     * @return 来源、已复制长度和原长。
     */
    public let datagram: UnixDatagram
    /**
     * 只读的已接收正文。
     *
     * @return 长度恰为 transferred 字节的前缀视图。
     */
    public let payload: ByteView

    /**
     * 直接保留所给视图，不复制底层字节。需要稳定快照时调用方应避免通过可写别名修改它。
     *
     * @param datagram 记录来源、已传输字节数和报文原长的元数据。
     * @param payload 长度必须等于 transferred 的正文视图。
     * @throws IllegalArgumentException 视图长度与已传输字节数不等。
     */

    public init(datagram: UnixDatagram, payload: ByteView) {
        if (payload.size != datagram.transferred) {
            throw IllegalArgumentException("Unix datagram payload must match the reported prefix")
        }
        this.datagram = datagram
        this.payload = payload
    }
}
