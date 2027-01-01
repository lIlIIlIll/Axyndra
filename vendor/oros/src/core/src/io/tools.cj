package oros.io

import oros.bytes.{ByteBuffer, ByteView}
import std.io.InputStream
@When[test]
import std.unittest.*
@When[test]
import std.unittest.testmacro.*

/*
 * Synchronous whole-transfer helpers. None of them owns the underlying
 * resources; a failure reports the exact bytes already handled.
 */

/* Reads until `destination` is full; a short source is UnexpectedEof. */
/**
 * 连续短读直至填满目标；目标为空时直接成功，不访问下层也不检查停止。
 *
 * @param destination 从下标零开始接收数据的可写数组，调用结束前不可并发复用。
 * @param from 从当前位置继续读取的来源，调用方仍负责关闭。
 * @throws IOException 提前遇到 EOF 报 UnexpectedEof；读取失败时 transferred 为累计填入字节数。
 * @throws IllegalStateException 下层返回无效的传输计数或失败进度。
 */
public func readExact(destination: Array<Byte>, from!: Reader): Unit {
    var done: Int64 = 0
    while (done < destination.size) {
        let target = destination[done..]
        let count = try {
            from.read(target)
        } catch (e: IOException) {
            requireToolPrefix(e.transferred, target.size, "Reader")
            throw IOException(e.kind, done + e.transferred, nativeStatus: e.nativeStatus, causes: [e])
        }
        requireToolCount(count, target.size, "Reader")
        if (count == 0) {
            throw IOException(IOErrorKind.UnexpectedEof, "Source ended before the destination filled", transferred: done)
        }
        done += count
    }
}

/* Writes the whole view; a target that accepts nothing is WriteZero. */
/**
 * 从每次短写留下的后缀继续写到全部接受，不自动刷新。空源直接成功。
 *
 * @param source 要按顺序写入的只读字节视图，调用结束前不可并发复用。
 * @param to 接收字节的目标，调用方仍负责刷新和关闭。
 * @throws IOException 非空写零进展报 WriteZero；写入失败时 transferred 为累计接受量。
 * @throws IllegalStateException 下层返回无效的传输计数或失败进度。
 */
public func writeAll(source: ByteView, to!: Writer): Unit {
    var done: Int64 = 0
    while (done < source.size) {
        let remaining = source.slice(done, source.size - done)
        let count = try {
            to.write(remaining)
        } catch (e: IOException) {
            requireToolPrefix(e.transferred, remaining.size, "Writer")
            throw IOException(e.kind, done + e.transferred, nativeStatus: e.nativeStatus, causes: [e])
        }
        requireToolCount(count, remaining.size, "Writer")
        if (count == 0) {
            throw IOException(IOErrorKind.WriteZero, "Target accepted no bytes", transferred: done)
        }
        done += count
    }
}

/* Reserve room in the counter before sending a probe to either model. */
func boundedReadToEndSize(accumulated: Int64, remaining: Int64, chunkSize: Int64): Int64 {
    if (remaining >= chunkSize) { return chunkSize }
    let room = Int64.Max - accumulated
    if (remaining < room) { return remaining + 1 }
    room
}

/* Shared bounded collection; the callback receives each target and bytes already held. */
private func collectBytes(maxBytes: Int64, read: (Array<Byte>, Int64) -> Int64): Array<Byte> {
    if (maxBytes < 0) { throw IllegalArgumentException("Negative limit") }
    let out = ByteBuffer()
    /* Each request stays within the remaining allowance plus one probe byte. */
    let chunk = Array<Byte>(8192, repeat: 0)
    while (true) {
        let remaining = maxBytes - out.length
        let want = boundedReadToEndSize(out.length, remaining, chunk.size)
        if (want == 0) {
            throw IOException(IOErrorKind.LimitExceeded, "Read progress cannot be represented",
                transferred: out.length)
        }
        /* A shared descriptor, so the reader writes into the work buffer. */
        let target = chunk.slice(0, want)
        let count = read(target, out.length)
        requireToolCount(count, want, "Reader")
        if (count == 0) { break }
        if (count > remaining) {
            /*
             * Decide before growing: the excess proves the limit is exceeded, so
             * the already-collected bytes plus this whole read are reported and
             * nothing is appended. A failed allocation must not replace the
             * expected LimitExceeded.
             */
            throw IOException(IOErrorKind.LimitExceeded, "Source exceeds the requested limit",
                transferred: out.length + count)
        }
        out.append(ByteView(chunk).slice(0, count))
    }
    out.takeArray()
}

/* Reads to EOF or consumes the first representable byte beyond maxBytes. */
/**
 * 连续短读直到 EOF。恰到上限时最多再消费一个可表示的探测字节，超限不返回截断结果。下层失败时保留累计读取的字节数。
 *
 * @param maxBytes 可接受的最大字节数，含边界；零仅允许空输入。
 * @param from 从当前位置继续读取的来源，调用方仍负责关闭。
 * @return 调用方持有的完整字节数组，空输入得到空数组。
 * @throws IllegalArgumentException 字节上限为负。
 * @throws IOException 输入超限或读取进度无法继续表示时为 LimitExceeded，进度包含已取走的探测字节；下层 I/O 失败按累计读取量报告。
 * @throws IllegalStateException 下层返回无效的传输计数或失败进度。
 */
public func readToEnd(maxBytes!: Int64, from!: Reader): Array<Byte> {
    collectBytes(maxBytes, { target, accumulated =>
        try {
            from.read(target)
        } catch (e: IOException) {
            requireToolPrefix(e.transferred, target.size, "Reader")
            throw IOException(e.kind, accumulated + e.transferred, nativeStatus: e.nativeStatus, causes: [e])
        }
    })
}

/* Collects standard input without inferring progress; failures keep their original identity. */
/**
 * 连续短读直到 EOF。恰到上限时最多再消费一个可表示的探测字节，超限不返回截断结果。标准流抛出的异常原样传播，不推算进度。
 *
 * @param from 从当前位置读取的标准输入流，调用方仍负责关闭。
 * @param maxBytes 可接受的最大字节数，含边界；零仅允许空输入。
 * @return 调用方持有的完整字节数组，空输入得到空数组。
 * @throws IllegalArgumentException 字节上限为负。
 * @throws IOException 输入超限或读取进度无法继续表示时为 LimitExceeded，进度包含已取走的探测字节。
 * @throws IllegalStateException 下层返回无效的传输计数或失败进度。
 */
public func readStreamToEnd(from: InputStream, maxBytes!: Int64): Array<Byte> {
    collectBytes(maxBytes, { target, _ => from.read(target) })
}

/* The default workspace is privately owned and can be moved into a failure. */
/**
 * 按块读取并把每块全部写出后再读下一块，直到 EOF；不刷新或关闭两端。使用私有的 8192 字节工作区，失败时保留未接受的后缀。
 *
 * @param from 从当前位置继续读取的来源，调用方仍负责关闭。
 * @param to 接收字节的目标，调用方仍负责刷新和关闭。
 * @return 目标累计接受的字节数。
 * @throws CopyException 读写失败、非空写零进展或累计进度达到可表示上限而无法再探测 EOF；分别报告已读、已写和待写后缀。
 * @throws IllegalStateException 下层返回无效的传输计数或失败进度。
 */
public func copy(from: Reader, to: Writer): Int64 {
    copyUsing(Array<Byte>(8192, repeat: 0), from, to, false, 0)
}

/**
 * 按块读取并把每块全部写出后再读下一块，直到 EOF；不刷新或关闭两端。失败时待写后缀复制到独立存储。
 *
 * @param buffer 调用方独占提供的非空工作区，复制结束前不得复用。
 * @param from 从当前位置继续读取的来源，调用方仍负责关闭。
 * @param to 接收字节的目标，调用方仍负责刷新和关闭。
 * @return 目标累计接受的字节数。
 * @throws CopyException 读写失败、非空写零进展或累计进度达到可表示上限而无法再探测 EOF；分别报告已读、已写和待写后缀。
 * @throws IllegalArgumentException 工作区为空。
 * @throws IllegalStateException 下层返回无效的传输计数或失败进度。
 */
public func copy(buffer!: Array<Byte>, from!: Reader, to!: Writer): Int64 {
    if (buffer.size == 0) { throw IllegalArgumentException("Copy buffer must not be empty") }
    copyUsing(buffer, from, to, true, 0)
}

private func copyUsing(buffer: Array<Byte>, from: Reader, to: Writer, callerOwned: Bool, copied: Int64): Int64 {
    var total = copied
    while (true) {
        let room = Int64.Max - total
        if (room == 0) {
            throw CopyException(IOErrorKind.LimitExceeded, "Copy progress cannot be represented",
                readBytes: total, writtenBytes: total, pending: ByteView.empty)
        }
        let target = if (buffer.size <= room) { buffer } else { buffer.slice(0, room) }
        let count = try {
            from.read(target)
        } catch (error: IOException) {
            requireToolPrefix(error.transferred, target.size, "Reader")
            throw CopyException(error.kind, "", readBytes: total + error.transferred, writtenBytes: total,
                pending: copyPendingView(buffer, 0, error.transferred, callerOwned), causes: [error])
        }
        requireToolCount(count, target.size, "Reader")
        if (count == 0) { return total }
        var offset: Int64 = 0
        while (offset < count) {
            let accepted = try {
                to.write(ByteView(buffer).slice(offset, count - offset))
            } catch (error: IOException) {
                requireToolPrefix(error.transferred, count - offset, "Writer")
                let produced = offset + error.transferred
                throw CopyException(error.kind, "", readBytes: total + count, writtenBytes: total + produced,
                    pending: copyPendingView(buffer, produced, count, callerOwned), causes: [error])
            }
            requireToolCount(accepted, count - offset, "Writer")
            if (accepted == 0) {
                throw CopyException(IOErrorKind.WriteZero, "", readBytes: total + count,
                    writtenBytes: total + offset, pending: copyPendingView(buffer, offset, count, callerOwned))
            }
            offset += accepted
        }
        total += count
    }
    total
}

/**
 * 分别查询长度和位置，不定位也不读取内容。
 *
 * @param from 同时支持查询位置和长度的输入源。
 * @return 总长度减去逻辑位置，越尾时为零。
 * @throws IOException 下层长度或位置查询失败。
 */
public func remaining<R>(from: R): Int64 where R <: Reader & Seekable & Sized {
    let length = from.length
    let position = from.position
    if (length > position) { length - position } else { 0 }
}

/* A cost witness only: pin both live arrays and compare the address of the
 * first byte. No invalidated ByteView is read or made part of the contract. */
@When[test]
private func requireTransferredBacking(before: Array<Byte>, after: Array<Byte>, offset: Int64): Unit {
    let same = unsafe {
        let source = acquireArrayRawData(before)
        try {
            let result = acquireArrayRawData(after)
            try { result.pointer.toUIntNative() == source.pointer.toUIntNative() + UIntNative(offset) }
            finally { releaseArrayRawData(result) }
        } finally { releaseArrayRawData(source) }
    }
    if (!same) { throw IllegalStateException("takeBytes copied a contiguous range") }
}

@When[test]
@Test
func memoryStreamTransfersSpareBackingWithoutCopy(): Unit {
    let stream = MemoryStream(capacity: 8)
    stream.write(ByteView("ab"))
    stream.seek(SeekFrom.Begin(1))
    let before = stream.takeBytesBackingForTest()
    let after = stream.takeBytes()
    requireTransferredBacking(before, after, 0)
    if (after.size != 2 || stream.capacity != 0 || stream.length != 0 || stream.position != 0) {
        throw IllegalStateException("takeBytes did not transfer the full logical content and reset the stream")
    }
    stream.write(ByteView("XY"))
    if (after[0] != 0x61 || after[1] != 0x62) {
        throw IllegalStateException("Reusing the stream changed the transferred bytes")
    }
}

@When[test]
private func checkQueueTransferBacking(source: String, removed: Int64, expected: String): Unit {
    let queue = ByteQueue(capacity: 6)
    queue.write(ByteView(source))
    queue.consume(removed)
    let before = queue.takeBytesBackingForTest()
    let after = queue.takeBytes()
    requireTransferredBacking(before, after, removed)
    if (after.size != ByteView(expected).size || queue.size != 0 || queue.capacity != 0) {
        throw IllegalStateException("takeBytes retained the queue's capacity or exposed unused bytes")
    }
    queue.write(ByteView("XXXXXX"))
    let expect = ByteView(expected)
    for (i in 0..after.size) {
        if (after[i] != expect[i]) { throw IllegalStateException("takeBytes did not preserve FIFO content") }
    }
}

@When[test]
@Test
func byteQueueTransfersEveryContiguousLayoutWithoutCopy(): Unit {
    checkQueueTransferBacking("ab", 0, "ab")
    checkQueueTransferBacking("abcdef", 0, "abcdef")
    checkQueueTransferBacking("xyab", 2, "ab")
    checkQueueTransferBacking("wxyzab", 4, "ab")
}

@When[test]
private class FinalCopyReader <: Reader {
    var reads: Int64 = 0

    public func read(destination: Array<Byte>): Int64 {
        if (reads >= 2 || destination.size != 2 - reads) {
            throw IllegalStateException("Copy read outside the remaining representable progress")
        }
        destination[0] = if (reads == 0) { 0x61 } else { 0x62 }
        reads++
        1
    }
}

@When[test]
@Test
func syncCopyStopsAtRepresentableProgress(): Unit {
    let from = FinalCopyReader()
    let to = MemoryStream()
    let scratch = Array<Byte>(3, repeat: 0x58)
    try {
        copyUsing(scratch, from, to, true, Int64.Max - 2)
    } catch (error: CopyException) {
        if (error.kind != IOErrorKind.LimitExceeded || error.readBytes != Int64.Max ||
            error.writtenBytes != Int64.Max || error.transferred != Int64.Max || error.pending.size != 0) {
            throw error
        }
        let delivered = to.toArray()
        if (from.reads != 2 || delivered.size != 2 || delivered[0] != 0x61 || delivered[1] != 0x62 ||
            scratch[1] != 0x58 || scratch[2] != 0x58) {
            throw IllegalStateException("Copy changed the final two bytes or probed after using the last byte of progress")
        }
        return
    }
    throw IllegalStateException("Copy succeeded without room for an EOF probe")
}

@When[test]
@Test
func syncReadToEndOnlyProbesWithinRepresentableProgress(): Unit {
    if (boundedReadToEndSize(Int64.Max - 2, 1, 8) != 2 ||
        boundedReadToEndSize(Int64.Max - 2, 2, 8) != 2 ||
        boundedReadToEndSize(Int64.Max - 1, 0, 8) != 1 ||
        boundedReadToEndSize(Int64.Max, 0, 8) != 0) {
        throw IllegalStateException("readToEnd lost a representable probe or requested an unrepresentable prefix")
    }
}
