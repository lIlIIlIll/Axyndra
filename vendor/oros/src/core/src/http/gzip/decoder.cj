/*
 * Bounded RFC 1952 gzip / RFC 1951 DEFLATE decoder over a borrowed
 * `oros.io.DirectReader`.
 *
 * Adapted from Wirestack `src/gzip/decoder.cj` and `src/gzip/body.cj` at commit
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-content.md).
 *
 * Changed for Oros — this is not a port of `GzipBodyStream`:
 *   - the source is an existing `DirectReader`, and every pull passes the
 *     caller's `IOOptions` through unchanged, so the original absolute
 *     deadline, cancellation token and inherited host scope govern the decode;
 *   - CPU work is checkpointed every 512 codec steps against the same options,
 *     so a bit-flip that expands into a huge match cannot spin without limit;
 *   - the reader owns no HTTP body, no response and no background task, and it
 *     closes a transferred source at most once (only with `leaveOpen: false`);
 *   - failures are `oros.io.IOException` values whose `transferred` is the
 *     plaintext this call wrote into the caller's buffer. A failed inner source
 *     read keeps its own `nativeStatus` and progress as the retained cause.
 *
 * Unchanged: the canonical Huffman construction, the stored/fixed/dynamic block
 * grammar, the single 32 KiB history window reused across blocks of one member
 * and reset between members, the cumulative block budget, per-member header and
 * payload CRC32 plus ISIZE, and the probe that tells an exact input-limit EOF
 * from an over-limit stream.
 *
 * Ownership of the compressed suffix. The decoder consumes its source until the
 * source reports EOF, because that is how a gzip member chain is terminated.
 * It therefore cannot hand back trailing bytes: a caller that shares the reader
 * with a following HTTP message must bound it first (for example with
 * `Http1BodyReader` or `DirectLimitedReader`). Bytes already read ahead into the
 * decoder buffer belong to the decoder, and a non-member byte there is reported
 * as `TrailingData` rather than silently dropped.
 */

package oros.http.gzip

import oros.concurrent.CancellationSource
import oros.hash.Crc32
import oros.io.{DirectReader, DirectResource, IOErrorKind, IOException, IOOptions}
import oros.time.Clock
import std.sync.Monitor

private let gzipCodeOrder: Array<Int64> = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
private let gzipLengthBase: Array<Int64> = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43,
    51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
private let gzipLengthExtra: Array<Int64> = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4,
    4, 5, 5, 5, 5, 0]
private let gzipDistanceBase: Array<Int64> = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385,
    513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]
private let gzipDistanceExtra: Array<Int64> = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9,
    10, 10, 11, 11, 12, 12, 13, 13]

/* Canonical tables use bounded counts and sorted symbols, not a 2^15 lookup table. */
private class GzipHuffman {
    var counts = Array<Int64>(16, repeat: 0)
    var symbols = Array<Int64>(288, repeat: 0)
    var offsets = Array<Int64>(16, repeat: 0)

    func clear(): Unit {
        for (index in 0..16) { counts[index] = 0; offsets[index] = 0 }
    }

    func release(): Unit {
        counts = Array<Int64>()
        symbols = Array<Int64>()
        offsets = Array<Int64>()
    }
}

private enum GzipState {
    | Header
    | Block
    | Stored
    | Codes
    | Trailer
    | NextMember
    | Done
}

/*
 * One gzip body. Reads are single-owner. Close interrupts the active pull and
 * joins its retirement before releasing a transferred source.
 */
/**
 * 按 RFC 1952 解码有界成员链，同一时刻只允许一次读取。预读的尾随字节无法交还，后续消息须先用限长读取器隔离。
 */
public class GzipDecoder <: DirectReader {
    private let source: DirectReader
    private let limits: GzipLimits
    private let clockValue: Clock
    private let leaveOpen: Bool
    private var finishMessage: ?(Bool) -> Unit = None

    /* Decoder state is mutated only by the one active call. */
    private let gate = Monitor()
    private let stop = CancellationSource()
    private var owner: ?Thread = None
    private var closed = false
    private var released = false
    private var finished = false
    private var firstFailure: ?IOException = None<IOException>
    private var releaseFailure: ?Exception = None
    private var releaseError: ?Error = None

    private var input: Array<Byte>
    private var window = Array<Byte>(32768, repeat: 0)
    private var lengths = Array<Int64>(320, repeat: 0)
    /* Shared `oros.hash.Crc32` state; the table is built once, not per decoder. */
    private var crc = Crc32()
    private var headerCrc = Crc32()
    private let literal = GzipHuffman()
    private let distance = GzipHuffman()
    private let codeLength = GzipHuffman()

    private var options: IOOptions = IOOptions()
    private var fixedTables = false
    private var inputAt: Int64 = 0
    private var inputEnd: Int64 = 0
    private var wireEof = false
    private var bitValue: UInt32 = 0
    private var bitCount: Int64 = 0
    private var state = GzipState.Header
    private var finalBlock = false
    private var storedLeft: Int64 = 0
    private var matchLeft: Int64 = 0
    private var matchDistance: Int64 = 0
    private var history: Int64 = 0
    private var windowAt: Int64 = 0
    private var headerBytes: Int64 = 0
    private var memberSize: UInt32 = 0
    private var memberDecoded: Int64 = 0
    private var memberStartConsumed: Int64 = 0
    private var blocks: Int64 = 0
    private var work: Int64 = 0
    private var validatedEof = false

    /* Counters published to the caller; updated under the same single owner. */
    private var encodedTotal: Int64 = 0
    private var decodedTotal: Int64 = 0
    private var members: Int64 = 0
    private var maxWork: Int64 = 0
    private var callProduced: Int64 = 0
    private var published = (0i64, 0i64, 0i64, 0i64)

    /*
     * Creates a bounded decoder over an already-open compressed source.
     * @param source Borrowed compressed reader; closed at most once when
     *        `leaveOpen` is false, never otherwise. It must be bounded to the
     *        compressed body because the decoder reads it to EOF.
     * @param limits Absolute input/output and fixed-work bounds.
     * @param leaveOpen Keep the source open (default) or accept ownership.
     */
    /**
     * 在已打开的压缩源上创建解码器，读取到物理 EOF 才能确认最后一个成员。
     *
     * @param source 限定在压缩正文范围内的读取器。
     * @param limits 解码资源上限，默认使用 GzipLimits()。
     * @param leaveOpen 默认 true，即借用；false 时接管并至多关闭一次。
     * @throws IllegalArgumentException 要求接管的源未实现 DirectResource。
     */
    public init(source: DirectReader, limits!: GzipLimits = GzipLimits(), leaveOpen!: Bool = true) {
        if (!leaveOpen && !(source is DirectResource)) {
            throw IllegalArgumentException("A transferred gzip source must be a DirectResource")
        }
        this.source = source
        this.limits = limits
        this.clockValue = source.clock
        this.leaveOpen = leaveOpen
        let capacity = min(limits.inputBufferBytes, limits.maximumEncodedBytes)
        this.input = Array<Byte>(capacity, repeat: 0)
    }

    /**
     * 沿用压缩源的时钟。
     *
     * @return 解释绝对截止时间的时钟。
     */
    public prop clock: Clock { get() { clockValue } }

    internal init(source: DirectReader, limits: GzipLimits, finish: (Bool) -> Unit) {
        this(source, limits: limits)
        finishMessage = Some(finish)
    }

    /* A decoded length is unknown until verified EOF and never equals a wire length. */
    /**
     * 不从压缩长度推断明文长度。
     *
     * @return 始终为 None，已产出数量见 decodedBytes。
     */
    public prop contentLength: ?Int64 { get() { None<Int64> } }

    /* Compressed bytes actually pulled, including bounded read-ahead. */
    /**
     * 统计压缩源读取进度。
     *
     * @return 含预读的累计压缩字节数。
     */
    public prop encodedBytesRead: Int64 { get() { synchronized(gate) { published[0] } } }

    /* Cumulative plaintext produced, including output a later trailer check rejects. */
    /**
     * 统计已产生的明文，后续校验失败不回退。
     *
     * @return 累计明文字节数。
     */
    public prop decodedBytes: Int64 { get() { synchronized(gate) { published[1] } } }

    /* Members whose headers were accepted. */
    /**
     * 统计已接受头部的 gzip 成员。
     *
     * @return 累计成员数，含尚未校验尾部的成员。
     */
    public prop memberCount: Int64 { get() { synchronized(gate) { published[2] } } }

    /* True only after every trailer and the physical end of the compressed body. */
    /**
     * 判断成员尾部和物理 EOF 是否均已验证。
     *
     * @return 完整验证结束时为 true。
     */
    public prop integrityVerified: Bool { get() { synchronized(gate) { finished } } }

    /* Largest observed codec step count between caller-budget checks; never above 512. */
    /**
     * 记录两次预算检查之间最长的解码工作段。
     *
     * @return 已观测的最大步骤数，不超过 512。
     */
    public prop maximumWorkBetweenChecks: Int64 { get() { synchronized(gate) { published[3] } } }

    /* Local close or a terminal failure; verified EOF is not a close. */
    /**
     * 判断解码器是否已关闭或终止失败。
     *
     * @return 已终止时为 true，验证 EOF 本身不等于关闭。
     */
    public prop isClosed: Bool { get() { synchronized(gate) { closed } } }

    /* True when this decoder never closes its source. */
    /**
     * 指示解码器是否保留源的外部所有权。
     *
     * @return 关闭时不关闭源则为 true。
     */
    public prop borrowsSource: Bool { get() { leaveOpen } }

    /*
     * Decodes up to `min(destination.size, maximumReadBytes)` plaintext bytes.
     * A zero return with a non-empty destination means verified physical EOF;
     * use `integrityVerified`, not a zero return, to distinguish that from an
     * empty destination.
     * @param destination Caller-owned output, never retained or expanded.
     * @param options Original absolute budget; forwarded unchanged to every pull.
     * @return Plaintext bytes written, or zero at verified EOF.
     */
    /**
     * 单次最多产出 maximumReadBytes 字节。失败的 transferred 是本次写入的明文前缀；源异常保留压缩进度。
     *
     * @param destination 调用方提供的输出缓冲区，不保留引用。
     * @param options 本次操作的截止时间和取消选项，默认使用 IOOptions()。
     * @return 写入字节数，空目标返回零；非空目标返回零表示已验证 EOF。
     * @throws GzipException 解码并发冲突、格式无效、校验失败或超出解码限额。
     * @throws IOException 已关闭、取消、超时或源读取失败。
     */
    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        options.checkClock(clockValue)
        if (destination.size == 0) {
            let stopped = synchronized(gate) { firstFailure }
            if (let Some(error) <- stopped) { throw lift(error, 0) }
            if (synchronized(gate) { closed }) {
                throw IOException(IOErrorKind.Closed, "gzip decoder is closed", transferred: 0)
            }
            return 0
        }
        synchronized(gate) {
            if (owner.isSome()) {
                throw GzipException(GzipErrorCode.ConcurrentOperation, "gzip decoder is already reading")
            }
            if (let Some(error) <- firstFailure) { throw lift(error, 0) }
            if (closed) { throw IOException(IOErrorKind.Closed, "gzip decoder is closed", transferred: 0) }
            owner = Some(Thread.currentThread)
        }
        var success = false
        callProduced = 0
        try {
            options.withAdditionalCancellation(stop.token, { child =>
                this.options = child
                check()
                if (!validatedEof) { decodeLoop(destination, min(destination.size, limits.maximumReadBytes)) }
            })
            success = true
            callProduced
        } catch (error: IOException) {
            let failure = if (error.kind == IOErrorKind.Cancelled && synchronized(gate) { closed }) {
                GzipException(GzipErrorCode.Closed, "gzip decoder closed during read", cause: error,
                    delivered: callProduced)
            } else { lift(error, callProduced) }
            recordFailure(failure)
            throw failure
        } catch (error: Exception) {
            synchronized(gate) { closed = true }
            throw error
        } catch (error: Error) {
            synchronized(gate) { closed = true }
            throw error
        } finally {
            endCall(success)
        }
    }

    /*
     * Stops decoding and releases codec storage. Idempotent. A borrowed source
     * stays open; a transferred source is closed exactly once here, and its
     * close failure is reported after the decoder is already sealed.
     */
    /**
     * 中断读取并等待退出，再释放已接管的源。可重复关闭；源关闭报错时解码器已封闭。
     *
     * @throws IOException 底层资源终结失败。
     * @throws IllegalStateException 从正在读取或关闭的源回调中等待自身退出。
     */
    public func close(): Unit {
        synchronized(gate) {
            if (let Some(thread) <- owner && thread.id == Thread.currentThread.id) {
                throw IllegalStateException("gzip source cannot join its own read or close")
            }
            closed = true
        }
        try { stop.cancel() } finally {
            synchronized(gate) {
                while (owner.isSome()) { gate.wait() }
                owner = Some(Thread.currentThread)
            }
            try { releaseOnce(true) } finally { relinquish() }
        }
    }

    /* Failure the caller observed first, if any; mirrored by later read attempts. */
    /**
     * 保留首次终止读取的 I/O 失败。
     *
     * @return 后续读取反映的首个错误，无失败时为 None。
     */
    public prop failure: ?IOException { get() { synchronized(gate) { firstFailure } } }

    private func decodeLoop(destination: Array<Byte>, capacity: Int64): Unit {
        checkpoint()
        while (callProduced < capacity && !validatedEof) {
            step()
            match (state) {
                case GzipState.Header =>
                    header()
                case GzipState.Block =>
                    block()
                case GzipState.Stored =>
                    if (storedLeft == 0) {
                        state = if (finalBlock) { endDeflate() } else { GzipState.Block }
                    } else {
                        emit(destination, byte())
                        storedLeft--
                    }
                case GzipState.Codes =>
                    if (matchLeft > 0) {
                        emit(destination, window[(windowAt - matchDistance + 32768) & 32767])
                        matchLeft--
                    } else {
                        let value = symbol(literal)
                        if (value < 256) {
                            emit(destination, UInt8(UInt64(value)))
                        } else if (value == 256) {
                            state = if (finalBlock) { endDeflate() } else { GzipState.Block }
                        } else {
                            if (value > 285) { fail(GzipErrorCode.InvalidDeflate) }
                            let lengthIndex = value - 257
                            matchLeft = gzipLengthBase[lengthIndex] + bits(gzipLengthExtra[lengthIndex])
                            let distanceSymbol = symbol(distance)
                            if (distanceSymbol > 29) { fail(GzipErrorCode.InvalidDeflate) }
                            matchDistance = gzipDistanceBase[distanceSymbol] + bits(gzipDistanceExtra[distanceSymbol])
                            if (matchDistance > history) { fail(GzipErrorCode.InvalidDeflate) }
                        }
                    }
                case GzipState.Trailer =>
                    trailer()
                case GzipState.NextMember =>
                    nextMember()
                case GzipState.Done => ()
            }
        }
        checkpoint()
    }

    /* Ratio is a per-member fact, decided before the trailer is read. */
    private func endDeflate(): GzipState {
        if (let Some(policy) <- limits.ratio) {
            /* Consumed from the member start through the current bit position;
             * unread read-ahead is excluded, so a later member cannot dilute
             * this member's observed ratio. */
            let consumed = streamPosition() - memberStartConsumed
            if (!policy.allows(consumed, memberDecoded)) { fail(GzipErrorCode.RatioLimit) }
        }
        GzipState.Trailer
    }

    private func trailer(): Unit {
        align()
        if (little32() != crc.value) { fail(GzipErrorCode.ChecksumMismatch) }
        if (little32() != memberSize) { fail(GzipErrorCode.SizeMismatch) }
        state = GzipState.NextMember
    }

    private func nextMember(): Unit {
        let first = nextByte()
        if (first < 0) {
            validatedEof = true
            // Public EOF and counters are published together at read retirement.
            state = GzipState.Done
            return
        }
        if (first != 31) { fail(GzipErrorCode.TrailingData) }
        header(first: first)
    }

    private func header(first!: Int64 = -1): Unit {
        if (members == limits.maximumMembers) { fail(GzipErrorCode.MemberLimit) }
        headerBytes = 0
        headerCrc.reset()
        /* Count the member's compressed bytes from its first magic byte. When
         * `nextMember()` already consumed that byte, back up one position. */
        memberStartConsumed = streamPosition() - if (first < 0) { 0 } else { 1 }
        var magic: Int64 = 0
        if (first < 0) {
            magic = Int64(headerByte())
        } else {
            magic = first
            headerBytes = 1
            headerCrc.update(UInt8(UInt64(first)))
        }
        if (magic != 31) { fail(GzipErrorCode.InvalidHeader) }
        if (Int64(headerByte()) != 139) {
            fail(if (first < 0) { GzipErrorCode.InvalidHeader } else { GzipErrorCode.TrailingData })
        }
        if (Int64(headerByte()) != 8) { fail(GzipErrorCode.InvalidHeader) }
        let flags = headerByte()
        if ((flags & 0xe0u8) != 0u8) { fail(GzipErrorCode.InvalidHeader) }
        for (_ in 0..6) { let _ = headerByte() }
        if ((flags & 4u8) != 0u8) {
            let low = Int64(headerByte())
            let size = low | (Int64(headerByte()) << 8)
            for (_ in 0..size) { let _ = headerByte() }
        }
        if ((flags & 8u8) != 0u8) { while (headerByte() != 0u8) {} }
        if ((flags & 16u8) != 0u8) { while (headerByte() != 0u8) {} }
        if ((flags & 2u8) != 0u8) {
            let expected = Int64(headerCrc.value & 65535u32)
            let low = Int64(headerByte())
            let actual = low | (Int64(headerByte()) << 8)
            if (actual != expected) { fail(GzipErrorCode.ChecksumMismatch) }
        }
        members++
        history = 0
        windowAt = 0
        memberSize = 0
        memberDecoded = 0
        crc.reset()
        state = GzipState.Block
    }

    private func block(): Unit {
        step()
        if (blocks == limits.maximumBlocks) { fail(GzipErrorCode.BlockLimit) }
        blocks++
        finalBlock = bits(1) == 1
        let kind = bits(2)
        if (kind == 0) {
            align()
            let low = Int64(byte())
            storedLeft = low | (Int64(byte()) << 8)
            let inverseLow = Int64(byte())
            let inverse = inverseLow | (Int64(byte()) << 8)
            if ((storedLeft ^ inverse) != 65535) { fail(GzipErrorCode.InvalidDeflate) }
            state = GzipState.Stored
        } else if (kind == 1) {
            fixed()
            state = GzipState.Codes
        } else if (kind == 2) {
            dynamic()
            state = GzipState.Codes
        } else {
            fail(GzipErrorCode.InvalidDeflate)
        }
    }

    private func fixed(): Unit {
        if (fixedTables) { return }
        for (index in 0..288) {
            step()
            lengths[index] = if (index < 144) { 8 } else if (index < 256) { 9 } else if (index < 280) { 7 } else { 8 }
        }
        build(literal, 0, 288, true)
        for (index in 0..32) { step(); lengths[index] = 5 }
        build(distance, 0, 32, true)
        fixedTables = true
    }

    private func dynamic(): Unit {
        fixedTables = false
        let literals = bits(5) + 257
        let distances = bits(5) + 1
        let codes = bits(4) + 4
        if (literals > 286) { fail(GzipErrorCode.InvalidDeflate) }
        for (index in 0..19) { step(); lengths[index] = 0 }
        for (index in 0..codes) { step(); lengths[gzipCodeOrder[index]] = bits(3) }
        build(codeLength, 0, 19, true)
        var index: Int64 = 0
        while (index < literals + distances) {
            step()
            let value = symbol(codeLength)
            if (value < 16) { lengths[index] = value; index++; continue }
            var repeat: Int64 = 0
            var length: Int64 = 0
            if (value == 16) {
                if (index == 0) { fail(GzipErrorCode.InvalidDeflate) }
                repeat = bits(2) + 3
                length = lengths[index - 1]
            } else if (value == 17) {
                repeat = bits(3) + 3
            } else if (value == 18) {
                repeat = bits(7) + 11
            } else {
                fail(GzipErrorCode.InvalidDeflate)
            }
            if (repeat > literals + distances - index) { fail(GzipErrorCode.InvalidDeflate) }
            for (_ in 0..repeat) { step(); lengths[index] = length; index++ }
        }
        if (lengths[256] == 0) { fail(GzipErrorCode.InvalidDeflate) }
        build(literal, 0, literals, false)
        build(distance, literals, distances, false)
    }

    private func build(tree: GzipHuffman, start: Int64, count: Int64, complete: Bool): Unit {
        tree.clear()
        var maximum: Int64 = 0
        for (index in 0..count) {
            step()
            let length = lengths[start + index]
            if (length < 0 || length > 15) { fail(GzipErrorCode.InvalidDeflate) }
            tree.counts[length]++
            maximum = max(maximum, length)
        }
        var left: Int64 = 1
        for (length in 1..16) {
            step()
            left = (left << 1) - tree.counts[length]
            if (left < 0) { fail(GzipErrorCode.InvalidDeflate) }
        }
        /* RFC1951 permits a single one-bit symbol for literal/distance trees,
         * and a zero-symbol distance tree for a literal-only block. */
        if (left != 0 && (complete || maximum > 1)) { fail(GzipErrorCode.InvalidDeflate) }
        for (length in 1..15) {
            step()
            tree.offsets[length + 1] = tree.offsets[length] + tree.counts[length]
        }
        for (index in 0..count) {
            step()
            let length = lengths[start + index]
            if (length != 0) { tree.symbols[tree.offsets[length]] = index; tree.offsets[length]++ }
        }
    }

    private func symbol(tree: GzipHuffman): Int64 {
        var code: Int64 = 0
        var first: Int64 = 0
        var index: Int64 = 0
        for (length in 1..16) {
            step()
            code |= bits(1)
            let count = tree.counts[length]
            if (code >= first && code - first < count) { return tree.symbols[index + code - first] }
            index += count
            first = (first + count) << 1
            code <<= 1
        }
        fail(GzipErrorCode.InvalidDeflate)
    }

    private func emit(destination: Array<Byte>, value: Byte): Unit {
        step()
        if (decodedTotal == limits.maximumDecodedBytes) { fail(GzipErrorCode.OutputLimit) }
        destination[callProduced] = value
        window[windowAt] = value
        windowAt = (windowAt + 1) & 32767
        history = min(32768, history + 1)
        decodedTotal++
        memberDecoded++
        callProduced++
        memberSize = memberSize + 1u32
        crc.update(value)
    }

    private func little32(): UInt32 {
        var value: UInt32 = 0
        for (index in 0..4) { value |= UInt32(byte()) << UInt64(index * 8) }
        value
    }

    private func step(): Unit {
        work++
        if (work > maxWork) { maxWork = work }
        if (work == 512) { checkpoint() }
    }

    private func checkpoint(): Unit {
        work = 0
        check()
    }

    private func check(): Unit {
        if (synchronized(gate) { closed }) {
            throw GzipException(GzipErrorCode.Closed, "gzip decoder is closed")
        }
        options.checkActive(clockValue)
    }

    private func fail(code: GzipErrorCode): Nothing {
        throw GzipException(code, "gzip decode failed")
    }

    /* Compressed bytes of the stream consumed by the codec, excluding read-ahead. */
    private func streamPosition(): Int64 { encodedTotal - (inputEnd - inputAt) }

    private func nextByte(): Int64 {
        step()
        if (inputAt == inputEnd) {
            if (wireEof) { return -1 }
            checkpoint()
            let remaining = limits.maximumEncodedBytes - encodedTotal
            if (remaining == 0) {
                /* One probe byte distinguishes an exact-limit EOF from more input. */
                let count = pull(input.slice(0, 1))
                if (count == 0) { wireEof = true; return -1 }
                if (count != 1) { throw IllegalStateException("Reader returned an invalid probe count") }
                fail(GzipErrorCode.InputLimit)
            }
            let target = if (input.size > remaining) { input.slice(0, remaining) } else { input }
            inputEnd = pull(target)
            inputAt = 0
            if (inputEnd == 0) { wireEof = true; return -1 }
        }
        let value = Int64(input[inputAt])
        inputAt++
        value
    }

    private func pull(target: Array<Byte>): Int64 {
        let count = try {
            source.read(target, options: options)
        } catch (error: IOException) {
            if (error.transferred < 0 || error.transferred > target.size) {
                throw IllegalStateException("Reader reported an invalid transferred count")
            }
            /* The source did move these compressed bytes; the read still fails. */
            encodedTotal += error.transferred
            throw error
        }
        if (count < 0 || count > target.size) {
            throw IllegalStateException("Reader returned an invalid byte count")
        }
        encodedTotal += count
        check()
        count
    }

    private func byte(): Byte {
        let value = nextByte()
        if (value < 0) { fail(GzipErrorCode.UnexpectedEof) }
        UInt8(UInt64(value))
    }

    private func bits(count: Int64): Int64 {
        while (bitCount < count) {
            bitValue |= UInt32(byte()) << UInt64(bitCount)
            bitCount += 8
        }
        let mask: UInt32 = (1u32 << UInt64(count)) - 1u32
        let result = Int64(bitValue & mask)
        bitValue = bitValue >> UInt64(count)
        bitCount -= count
        result
    }

    private func align(): Unit {
        bitValue = 0
        bitCount = 0
    }

    private func headerByte(): Byte {
        if (headerBytes == limits.maximumHeaderBytes) { fail(GzipErrorCode.HeaderLimit) }
        let value = byte()
        headerBytes++
        headerCrc.update(value)
        value
    }

    private func recordFailure(error: IOException): Unit {
        synchronized(gate) {
            closed = true
            if (firstFailure.isNone()) { firstFailure = Some(error) }
        }
    }

    /* A failure reports the plaintext this call wrote, never a compressed count. */
    private func lift(error: IOException, produced: Int64): IOException {
        if (error.transferred == produced) { return error }
        match (error) {
            case typed: GzipException =>
                GzipException(typed.code, typed.message, cause: error, delivered: produced)
            case _ =>
                IOException(error.kind, produced, nativeStatus: error.nativeStatus, causes: [error])
        }
    }

    private func relinquish(): Unit {
        synchronized(gate) { owner = None; gate.notifyAll() }
    }

    /* Keep ownership through source cleanup, including its error publication. */
    private func endCall(success: Bool): Unit {
        try {
            let done = synchronized(gate) {
                published = (encodedTotal, decodedTotal, members, maxWork)
                finished = validatedEof
                closed || finished
            }
            if (done) { releaseOnce(success) }
        } catch (error: IOException) {
            throw lift(error, callProduced)
        } finally { relinquish() }
    }

    private func releaseOnce(propagate: Bool): Unit {
        if (!released) {
            released = true
            try { releaseStorageAndSource() }
            catch (error: Exception) { releaseFailure = Some(error) }
            catch (error: Error) { releaseError = Some(error) }
        }
        if (propagate) {
            if (let Some(error) <- releaseFailure) { throw error }
            if (let Some(error) <- releaseError) { throw error }
        }
    }

    private func releaseStorageAndSource(): Unit {
        input = Array<Byte>()
        window = Array<Byte>()
        lengths = Array<Int64>()
        literal.release()
        distance.release()
        codeLength.release()
        if (let Some(finish) <- finishMessage) {
            finishMessage = None
            finish(validatedEof)
        }
        if (!leaveOpen) {
            (source as DirectResource).getOrThrow().close(options: IOOptions())
        }
    }
}
