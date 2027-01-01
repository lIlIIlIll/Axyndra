package oros.io

import oros.bytes.ByteView

/* One fixed read-ahead buffer shared by read, peek, consume, and readByte. */
/** 同步预读包装器。填充缓存时若下层失败并交付了字节，先提供这批数据，再以零进度报告延迟失败。 */
public class BufferedReader<R> <: BufferedRead & Resource where R <: Reader {
    let input: R
    let capacity: Int64
    let leaveOpen: Bool
    var buffer: Option<Array<Byte>> = None
    var begin: Int64 = 0
    var end: Int64 = 0
    var pendingError: Option<IOException> = None
    var closed = false

    /**
     * 为下层输入分配预读区，逻辑位置扣除尚未消费的预读量。
     *
     * @param input 提供后续字节的下层输入，沿用其当前位置。
     * @param capacity 缓冲区容量，单位为字节，默认为 8192。
     * @param leaveOpen 是否在本层终结后保留下层，默认为 true；为 false 时向具备对应能力的下层传播终结。
     * @throws IllegalArgumentException 容量不是正数。
     */
    public init(input: R, capacity!: Int64 = 8192, leaveOpen!: Bool = true) {
        if (capacity <= 0) { throw IllegalArgumentException("Invalid buffer capacity") }
        this.input = input
        this.capacity = capacity
        this.leaveOpen = leaveOpen
        this.buffer = Some(Array<Byte>(capacity, repeat: 0))
    }

    /**
     * 查看无需再次读取下层即可消费的数据量。
     *
     * @return 已预读但尚未消费的字节数。
     */
    public prop bufferedBytes: Int64 {
        get() { end - begin }
    }

    /**
     * 检查本层是否已关闭，不查询下层状态。
     *
     * @return 本层已标记关闭时为真，不能据此判定下层是否也已关闭。
     */
    public func isClosed(): Bool { closed }

    /**
     * 关闭本层，不再接受读取。重复关闭无操作。仅在 leaveOpen 为 false 且下层具备对应资源能力时关闭下层。
     *
     * @throws IOException 需要关闭的下层资源报告失败。
     */
    public func close(): Unit {
        if (closed) { return }
        closed = true
        clearReadState()
        buffer = None
        if (!leaveOpen) {
            match (input as Resource) {
                case Some(resource) => resource.close()
                case None => ()
            }
        }
    }

    /**
     * 先交付现有缓存，不为填满目标而继续等待。缓存为空时，目标达到缓冲容量则直读，否则最多预读一批。
     *
     * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
     * @return 实际交付的字节数；非空请求返回零表示本次遇到 EOF，空请求的零不能判断 EOF。
     * @throws IOException 已关闭、下层读取失败或先前预读的延迟错误；直读失败保留已交付前缀。
     * @throws IllegalStateException 下层返回无效的传输计数。
     */
    public func read(destination: Array<Byte>): Int64 {
        ensureOpen()
        if (destination.size == 0) { return 0 }
        if (begin < end) { return copyBuffered(destination) }
        if (pendingError.isSome()) { reportPendingError() }
        if (destination.size >= capacity) {
            return validateReadCount(input.read(destination), destination.size)
        }
        fillBuffer()
        if (begin < end) { return copyBuffered(destination) }
        0
    }

    /**
     * 不推进逻辑游标；缓存为空时最多预读一批，已有缓存时直接借出。
     *
     * @return 临时只读视图，当前 EOF 时为空；须在再次读取、预览、正数消费、定位、存储变更或关闭前使用或复制。
     * @throws IOException 读端已关闭、预读失败或缓存耗尽后遇到延迟错误。
     */
    public func peek(): ByteView {
        ensureOpen()
        if (begin < end) { return ByteView(currentBuffer()).slice(begin, end - begin) }
        if (pendingError.isSome()) { reportPendingError() }
        fillBuffer()
        if (begin < end) { return ByteView(currentBuffer()).slice(begin, end - begin) }
        ByteView.empty
    }

    /**
     * 立即消费当前连续可读区的前缀，不向下层补读。零字节消费不使视图失效。
     *
     * @param count 从可读区起点跳过的字节数。
     * @throws IllegalArgumentException 数量为负或超过当前连续可读字节数。
     * @throws IOException 输入已关闭。
     */
    public func consume(count: Int64): Unit {
        ensureOpen()
        let available = end - begin
        if (count < 0 || count > available) {
            throw IllegalArgumentException("Consume past the exposed interval")
        }
        begin += count
        resetWhenEmpty()
    }

    /**
     * 从缓存取走一个字节，没有缓存时先尝试填充。
     *
     * @return 读到的字节，当前 EOF 时为 None。
     * @throws IOException 读端关闭、填充失败或遇到缓存后的延迟错误。
     */
    public func readByte(): Option<Byte> {
        ensureOpen()
        if (begin >= end) {
            if (pendingError.isSome()) { reportPendingError() }
            fillBuffer()
            if (begin >= end) { return None }
        }
        let value = ByteView(currentBuffer()).byteAt(begin)
        begin++
        resetWhenEmpty()
        value
    }

    func ensureOpen(): Unit {
        if (closed) { throw IOException(IOErrorKind.Closed, 0) }
    }
    func currentBuffer(): Array<Byte> {
        if (let Some(storage) <- buffer) { return storage }
        throw IOException(IOErrorKind.Closed, 0)
    }

    func clearReadState(): Unit {
        begin = 0
        end = 0
        pendingError = None
    }

    func resetWhenEmpty(): Unit {
        if (begin == end) {
            begin = 0
            end = 0
        }
    }

    private func copyBuffered(destination: Array<Byte>): Int64 {
        let available = end - begin
        let count = if (destination.size < available) { destination.size } else { available }
        let storage = currentBuffer()
        for (i in 0..count) { destination[i] = storage[begin + i] }
        begin += count
        resetWhenEmpty()
        count
    }

    private func fillBuffer(): Unit {
        try {
            let storage = currentBuffer()
            end = validateReadCount(input.read(storage), capacity)
        } catch (e: IOException) {
            if (e.transferred == 0) { throw e }
            if (e.transferred < 0 || e.transferred > capacity) {
                throw IllegalStateException("Reader reported an invalid transferred count")
            }
            end = e.transferred
            pendingError = Some(e)
        }
    }

    private func validateReadCount(count: Int64, destinationSize: Int64): Int64 {
        if (count < 0 || count > destinationSize) {
            throw IllegalStateException("Reader returned an invalid byte count")
        }
        count
    }

    private func reportPendingError(): Unit {
        if (let Some(error) <- pendingError) {
            pendingError = None
            throw IOException(error.kind, error.message, transferred: 0, causes: [error])
        }
    }
}

/** 下层可定位时，允许以扣除未读缓存后的逻辑位置为基准定位。 */
extend<R> BufferedReader<R> <: Seekable where R <: Seekable {
    /**
     * 查询下一字节的逻辑位置，不清空预读缓存。
     *
     * @return 下层位置减去未消费的预读字节数。
     * @throws IOException 资源关闭或下层查询失败。
     */
    public prop position: Int64 {
        get() {
            ensureOpen()
            input.position - bufferedBytes
        }
    }

    /**
     * 按逻辑位置定位，向前移动可直接消费预读区；成功后清除延迟失败，向下层定位成功后清空旧缓存。
     *
     * @param from 以起点、当前逻辑游标或末尾为基准的字节偏移。
     * @return 成功后的绝对字节位置。
     * @throws IllegalArgumentException 目标位置为负或超出可表示范围。
     * @throws IOException 资源关闭或下层定位失败。
     */
    public func seek(from: SeekFrom): Int64 {
        ensureOpen()
        let unread = bufferedBytes
        match (from) {
            case Begin(offset) =>
                let physical = input.position
                let logical = physical - unread
                if (offset >= logical && offset <= physical) {
                    begin += offset - logical
                    resetWhenEmpty()
                    pendingError = None
                    offset
                } else {
                    let result = input.seek(from)
                    clearReadState()
                    result
                }
            case Current(offset) =>
                let physical = input.position
                let logical = physical - unread
                if (offset >= 0 && offset <= unread) {
                    begin += offset
                    resetWhenEmpty()
                    pendingError = None
                    logical + offset
                } else {
                    if (offset < Int64.Min + unread) {
                        throw IllegalArgumentException("Seek target beyond the representable range")
                    }
                    let result = input.seek(SeekFrom.Current(offset - unread))
                    clearReadState()
                    result
                }
            case End(offset) =>
                let result = input.seek(from)
                clearReadState()
                result
        }
    }
}

/** 下层可查询长度时，直接报告来源总长度，不消费预读字节。 */
extend<R> BufferedReader<R> <: Sized where R <: Sized {
    /**
     * 查询下层总长度，不消费或丢弃预读数据。
     *
     * @return 包含已预读部分的下层总字节数。
     * @throws IOException 资源关闭或下层查询失败。
     */
    public prop length: Int64 {
        get() {
            ensureOpen()
            input.length
        }
    }
}
