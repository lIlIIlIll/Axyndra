package oros.io

import oros.bytes.ByteView

/* Fixed-capacity write-ahead buffer for any synchronous Writer. */
/**
 * 同步缓冲输出。小写入先复制到本层；达到容量的大块写入先提交旧数据再直写。刷新失败只保留尚未提交的后缀。
 */
public class BufferedWriter<W> <: ByteWriter & Flusher & Resource where W <: Writer {
    let output: W
    let capacity: Int64
    let leaveOpen: Bool
    var storage: Option<Array<Byte>> = None
    var begin: Int64 = 0
    var end: Int64 = 0
    var closed = false

    /**
     * 为下层输出建立待提交缓冲区，接收数据不等于已向下层提交。
     *
     * @param output 接收待提交字节的下层输出。
     * @param capacity 缓冲区容量，单位为字节，默认为 8192。
     * @param leaveOpen 是否在本层终结后保留下层，默认为 true；为 false 时向具备对应能力的下层传播终结。
     * @throws IllegalArgumentException 容量不是正数。
     */
    public init(output: W, capacity!: Int64 = 8192, leaveOpen!: Bool = true) {
        if (capacity <= 0) { throw IllegalArgumentException("Invalid buffer capacity") }
        this.output = output
        this.capacity = capacity
        this.leaveOpen = leaveOpen
        this.storage = Some(Array<Byte>(capacity, repeat: 0))
    }

    /**
     * 查看本层已接受但未交给下层的数据量。
     *
     * @return 仍在本层等待提交的字节数，不含下层自己的缓存。
     */
    public prop bufferedBytes: Int64 {
        get() { if (closed) { 0 } else { end - begin } }
    }

    /**
     * 检查本层是否已关闭，不查询下层状态。
     *
     * @return 本层已标记关闭时为真，不能据此判定下层是否也已关闭。
     */
    public func isClosed(): Bool { closed }

    /**
     * 把小块写入缓存，满时先提交待写数据。达到容量的大块先排空缓存再直接交给下层。
     *
     * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
     * @return 本层接受的字节数，允许短写；空请求返回零。
     * @throws IOException 写方向关闭、位置溢出或下层失败；进度只计本次新接受的字节，不含旧缓存。
     * @throws IllegalStateException 下层返回无效的传输计数。
     */
    public func write(source: ByteView): Int64 {
        ensureOpen()
        if (source.size == 0) { return 0 }
        ensureWriteRange(source.size)

        if (source.size >= capacity) {
            if (begin < end) {
                try {
                    drain()
                } catch (e: IOException) {
                    throw IOException(e.kind, e.message, transferred: 0, causes: [e])
                }
            }
            return writeDirect(source)
        }

        var accepted: Int64 = 0
        while (accepted < source.size) {
            if (end == capacity) {
                try {
                    drain()
                } catch (e: IOException) {
                    throw IOException(e.kind, e.message, transferred: accepted, causes: [e])
                }
            }
            let room = capacity - end
            let remaining = source.size - accepted
            let count = if (room < remaining) { room } else { remaining }
            let bytes = pendingStorage()
            for (i in 0..count) { bytes[end + i] = source[accepted + i] }
            end += count
            accepted += count
        }
        accepted
    }

    /**
     * 向缓存追加一个字节，已满时先提交待写数据。
     *
     * @param value 本次要写入的单个字节。
     * @throws IOException 写方向关闭、位置溢出或提交失败；排空旧缓存的进度不计为新字节。
     */
    public func writeByte(value: Byte): Unit {
        ensureOpen()
        ensureWriteRange(1)
        if (end == capacity) {
            try {
                drain()
            } catch (e: IOException) {
                throw IOException(e.kind, e.message, transferred: 0, causes: [e])
            }
        }
        pendingStorage()[end] = value
        end++
    }

    /**
     * 排空待写缓存，再在下层支持刷新时继续刷新；提交失败只保留未提交的后缀。
     *
     * @throws IOException 已关闭、非空排空零进展或下层失败；进度只计本次从本层提交的字节。
     */
    public func flush(): Unit {
        ensureOpen()
        let transferred = drain()
        if (let Some(flusher) <- (output as Flusher)) {
            try {
                flusher.flush()
            } catch (e: IOException) {
                throw IOException(e.kind, e.message, transferred: transferred, causes: [e])
            }
        }
    }

    /**
     * 关闭本层前尝试刷新，即使刷新失败仍尝试释放。重复关闭无操作。仅在 leaveOpen 为 false 且下层具备对应资源能力时关闭下层。
     *
     * @throws IOException 刷新或下层关闭失败；两者均失败时按顺序保留原因，关闭进度为零。
     */
    public func close(): Unit {
        if (closed) { return }
        var flushFailure: Option<IOException> = None
        var closeFailure: Option<IOException> = None
        var programFailure: Option<Exception> = None
        var errorFailure: Option<Error> = None

        try {
            flush()
        } catch (e: IOException) {
            flushFailure = Some(e)
        } catch (e: Exception) {
            programFailure = Some(e)
        } catch (e: Error) {
            errorFailure = Some(e)
        }

        closed = true
        begin = 0
        end = 0
        storage = None

        if (!leaveOpen) {
            try {
                match (output as Resource) {
                    case Some(resource) => resource.close()
                    case None => ()
                }
            } catch (e: IOException) {
                closeFailure = Some(e)
            } catch (e: Exception) {
                if (programFailure.isNone() && errorFailure.isNone()) {
                    programFailure = Some(e)
                }
            } catch (e: Error) {
                if (programFailure.isNone() && errorFailure.isNone()) {
                    errorFailure = Some(e)
                }
            }
        }

        if (let Some(e) <- programFailure) { throw e }
        if (let Some(e) <- errorFailure) { throw e }
        if (let Some(first) <- flushFailure) {
            if (let Some(second) <- closeFailure) {
                throw IOException(first.kind, first.message, transferred: 0, causes: [first, second])
            }
            throw IOException(first.kind, first.message, transferred: 0, causes: [first])
        }
        if (let Some(e) <- closeFailure) {
            throw IOException(e.kind, e.message, transferred: 0, causes: [e])
        }
    }
    private func ensureWriteRange(count: Int64): Unit {
        if (let Some(seekable) <- (output as Seekable)) {
            let base = seekable.position
            if (base < 0) { throw IOException(IOErrorKind.LimitExceeded, 0) }
            let pending = end - begin
            if (pending > Int64.Max - base) {
                throw IOException(IOErrorKind.LimitExceeded, 0)
            }
            let logicalPosition = base + pending
            if (count > Int64.Max - logicalPosition) {
                throw IOException(IOErrorKind.LimitExceeded, 0)
            }
        }
    }


    func ensureOpen(): Unit {
        if (closed) { throw IOException(IOErrorKind.Closed, 0) }
    }

    private func pendingStorage(): Array<Byte> {
        if (let Some(bytes) <- storage) { return bytes }
        throw IOException(IOErrorKind.Closed, 0)
    }

    private func writeDirect(source: ByteView): Int64 {
        try {
            let written = output.write(source)
            if (written < 0 || written > source.size) {
                throw IllegalStateException("Writer returned an invalid byte count")
            }
            written
        } catch (e: IOException) {
            if (e.transferred < 0 || e.transferred > source.size) {
                throw IllegalStateException("Writer reported an invalid transferred count")
            }
            throw e
        }
    }

    private func drain(): Int64 {
        let initialBegin = begin
        while (begin < end) {
            let remaining = end - begin
            var written: Int64 = 0
            try {
                written = output.write(ByteView(pendingStorage()).slice(begin, remaining))
            } catch (e: IOException) {
                if (e.transferred < 0 || e.transferred > remaining) {
                    throw IllegalStateException("Writer reported an invalid transferred count")
                }
                let transferred = begin - initialBegin + e.transferred
                begin += e.transferred
                if (begin == end) {
                    begin = 0
                    end = 0
                }
                throw IOException(e.kind, e.message, transferred: transferred, causes: [e])
            }
            if (written < 0 || written > remaining) {
                throw IllegalStateException("Writer returned an invalid byte count")
            }
            if (written == 0) {
                throw IOException(IOErrorKind.WriteZero, "Writer made no progress",
                    transferred: begin - initialBegin)
            }
            begin += written
        }
        let transferred = end - initialBegin
        begin = 0
        end = 0
        transferred
    }
}

/** 下层可定位时，允许查询含待提交字节的位置并在刷新后定位。 */
extend<W> BufferedWriter<W> <: Seekable where W <: Seekable {
    /**
     * 查询已接受数据后的逻辑位置，不触发刷新。
     *
     * @return 下层位置与待提交字节数之和。
     * @throws IOException 资源关闭或下层查询失败，或逻辑位置溢出。
     */
    public prop position: Int64 {
        get() {
            ensureOpen()
            let base = output.position
            let pending = bufferedBytes
            if (base < 0 || pending > Int64.Max - base) {
                throw IOException(IOErrorKind.LimitExceeded, 0)
            }
            base + pending
        }
    }

    /**
     * 刷新后向下层定位，相对当前位置的偏移按刷新前逻辑位置计算。定位失败不回滚已完成的刷新。
     *
     * @param from 以起点、当前逻辑游标或末尾为基准的字节偏移。
     * @return 成功后的绝对字节位置。
     * @throws IllegalArgumentException 目标位置为负或超出可表示范围。
     * @throws IOException 资源关闭或下层定位失败，或定位前刷新失败。
     */
    public func seek(from: SeekFrom): Int64 {
        ensureOpen()
        match (from) {
            case Begin(offset) =>
                flush()
                output.seek(SeekFrom.Begin(offset))
            case Current(offset) =>
                let base = position
                if (offset > 0 && base > Int64.Max - offset) {
                    throw IllegalArgumentException("Seek target exceeds the representable range")
                }
                if (offset < 0 && offset < -base) {
                    throw IllegalArgumentException("Negative seek target")
                }
                let target = base + offset
                if (target < 0) { throw IllegalArgumentException("Negative seek target") }
                flush()
                output.seek(SeekFrom.Begin(target))
            case End(offset) =>
                flush()
                output.seek(SeekFrom.End(offset))
        }
    }
}

/** 下层同时支持定位与长度时，把缓冲输出对文件末尾的扩展计入逻辑长度。 */
extend<W> BufferedWriter<W> <: Sized where W <: Seekable & Sized {
    /**
     * 在不刷新的情况下计算待写数据对长度的影响。
     *
     * @return 有待写数据时取下层长度和逻辑位置的较大值；仅越尾定位不扩展长度。
     * @throws IOException 资源关闭或下层查询失败，或逻辑位置溢出。
     */
    public prop length: Int64 {
        get() {
            ensureOpen()
            let physicalLength = output.length
            let pending = bufferedBytes
            if (pending == 0) { return physicalLength }
            let logicalPosition = position
            if (logicalPosition > physicalLength) { logicalPosition } else { physicalLength }
        }
    }
}
