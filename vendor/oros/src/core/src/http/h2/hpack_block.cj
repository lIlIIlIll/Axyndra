/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/hpack_block.cj, under Apache-2.0. Modified for Oros: final
 * package `oros.http.h2`; consume excess message fields without losing indexes.
 *
 * Each connection owns one decoder per inbound compression direction and one
 * encoder per outbound direction; the dynamic table is per direction and is
 * never shared between them.
 */
internal package oros.http.h2

import std.collection.ArrayList
import oros.bytes.ByteView

/**
 * 将一个首部字段与实际使用的 HPACK 索引方式配对。
 */
public class HpackFieldEncoding {
    /**
     * 保留待写入的名称和值。
     *
     * @return 原始不可变首部字段。
     */
    public let field: HpackHeaderField
    /**
     * 指明编码时的索引策略。
     *
     * @return 敏感字段固定为 NeverIndexed，其余使用指定模式。
     */
    public let mode: HpackIndexingMode

    /**
     * 指定字段的索引方式，敏感标志优先于调用方的选择。
     *
     * @param field 待处理的首部字段。
     * @param mode 期望的索引方式，默认 Incremental。
     */
    public init(field: HpackHeaderField, mode!: HpackIndexingMode = HpackIndexingMode.Incremental) {
        this.field = field
        this.mode = if (field.sensitive) { HpackIndexingMode.NeverIndexed } else { mode }
    }
}

/**
 * 仅供一个接收方向顺序使用的有状态 HPACK 解码器。
 */
public class HpackDecoder {
    private let limits: Http2Limits
    private let table: HpackDynamicTable

    /**
     * 建立空动态表，并限制压缩块、解码列表与字段数。
     *
     * @param limits HTTP/2 资源限额，默认 Http2Limits()。
     */
    public init(limits!: Http2Limits = Http2Limits()) {
        this.limits = limits
        table = HpackDynamicTable(UInt64(limits.maxHeaderTableBytes))
    }

    /**
     * 按设置更新允许的表容量，缩小时立即淘汰超额条目。
     *
     * @param value 新的表容量或容量上限，单位为字节。
     */
    public func updateAllowedTableCapacity(value: UInt64): Unit { table.updateAllowedCapacity(value) }

    /**
     * 按接收顺序解码完整块并更新动态表，字段数超限也作为异常报告。
     *
     * @param block 完整的 HPACK 压缩首部块。
     * @return 按线序排列的首部字段数组。
     * @throws HpackException 表示无效、索引错误、字符串非法或压缩块及列表超出字节限制。
     * @throws HpackException 字段数超过限制。
     */
    public func decode(block: Array<Byte>): Array<HpackHeaderField> {
        // Explicit match avoids cjc 1.3.0-alpha.15 -O2 cross-package Option.getOrThrow throwing base Exception.
        match (decodeMessage(block)) {
            case Some(fields) => fields
            case None => throw HpackException("HPACK header count exceeds the configured limit")
        }
    }

    /**
     * 字段数超限仍检查余下表示、执行字节限制并更新动态表，使后续流可继续解码。
     *
     * @param block 完整的 HPACK 压缩首部块。
     * @return 完整字段数组；仅字段数超限且块语法完整时为 None。
     * @throws HpackException 表示无效、索引错误、字符串非法或压缩块及列表超出字节限制。
     */
    public func decodeMessage(block: Array<Byte>): ?Array<HpackHeaderField> {
        if (UInt64(block.size) > UInt64(limits.maxHeaderBlockBytes)) {
            throw HpackException("HPACK block exceeds the configured compressed limit")
        }
        let fields = ArrayList<HpackHeaderField>()
        var listBytes = 0u64
        var cursor: Int64 = 0
        var count = 0u64
        while (cursor < block.size) {
            if ((block[cursor] & 0xe0u8) == 0x20u8) {
                if (count != 0) { throw HpackException("HPACK table size update must precede every header field") }
                let update = decodeHpackInteger(block, cursor, 5u8)
                table.setCapacity(update.value)
                cursor = update.nextOffset
                continue
            }
            let (field, next, insert) = decodeField(block, cursor)
            let size = field.tableSize
            if (size > UInt64(limits.maxHeaderListBytes) - listBytes) {
                throw HpackException("HPACK header list exceeds the configured limit")
            }
            listBytes += size
            count++
            if (count <= UInt64(limits.maxHeaderFields)) { fields.add(field) }
            if (insert) { let _ = table.record(field, HpackIndexingMode.Incremental) }
            cursor = next
        }
        if (count > UInt64(limits.maxHeaderFields)) { None<Array<HpackHeaderField>> } else { Some(fields.toArray()) }
    }

    /**
     * 按统一的静态表与动态表索引查询当前字段。
     *
     * @param index 从一开始的 HPACK 线索引。
     * @return 索引对应的不可变字段。
     * @throws HpackException 索引为零或超出当前表范围。
     */
    public func dynamicEntry(index: UInt64): HpackHeaderField { table.get(index) }

    private func decodeField(block: Array<Byte>, cursor: Int64): (HpackHeaderField, Int64, Bool) {
        let first = block[cursor]
        if ((first & 0x80u8) != 0u8) {
            let indexed = decodeHpackInteger(block, cursor, 7u8)
            if (indexed.value == 0u64) { throw HpackException("HPACK indexed field cannot use index zero") }
            return (table.get(indexed.value), indexed.nextOffset, false)
        }
        let insert = (first & 0x40u8) != 0u8
        let mode = if (insert) { HpackIndexingMode.Incremental }
            else if ((first & 0x10u8) != 0u8) { HpackIndexingMode.NeverIndexed }
            else { HpackIndexingMode.WithoutIndexing }
        let decoded = decodeLiteral(block, cursor, if (insert) { 6u8 } else { 4u8 }, mode)
        (decoded.field, decoded.nextOffset, insert)
    }

    private func decodeLiteral(
        block: Array<Byte>,
        offset: Int64,
        prefixBits: UInt8,
        mode: HpackIndexingMode
    ): DecodedLiteral {
        let nameIndex = decodeHpackInteger(block, offset, prefixBits)
        var cursor = nameIndex.nextOffset
        let name = if (nameIndex.value == 0u64) {
            let decodedName = decodeHpackString(
                block,
                cursor,
                UInt64(limits.maxHeaderListBytes),
                maxEncodedBytes: UInt64(limits.maxHeaderBlockBytes)
            )
            cursor = decodedName.nextOffset
            hpackUtf8(decodedName.bytes, "name")
        } else {
            table.get(nameIndex.value).name
        }
        if (cursor >= block.size) { throw HpackException("HPACK literal value is missing") }
        let decodedValue = decodeHpackString(
            block,
            cursor,
            UInt64(limits.maxHeaderListBytes),
            maxEncodedBytes: UInt64(limits.maxHeaderBlockBytes)
        )
        let sensitive = isNeverIndexed(mode)
        DecodedLiteral(
            HpackHeaderField(name, hpackUtf8(decodedValue.bytes, "value"), sensitive: sensitive),
            decodedValue.nextOffset
        )
    }
}

/**
 * 绑定特定编码器版本、尚未发布的压缩块。由串行发布首部的一方独占。
 */
public struct HpackEncodingDraft {
    let encoder: HpackEncoder
    let revision: UInt64
    let stagedTable: HpackDynamicTable
    let block: Array<Byte>

    init(encoder: HpackEncoder, revision: UInt64, table: HpackDynamicTable, block: Array<Byte>) {
        this.encoder = encoder
        this.revision = revision
        stagedTable = table
        this.block = block
    }

    /**
     * 借用草稿的压缩表示用于组帧。
     *
     * @return 共享草稿存储的只读字节视图。
     */
    public func bytes(): ByteView { ByteView(block) }
}

/**
 * 与对端一个解码方向配对的有状态 HPACK 编码器，调用方须串行发布。
 */
public class HpackEncoder {
    private let limits: Http2Limits
    private var table: HpackDynamicTable
    private var pendingCapacity: ?UInt64 = None<UInt64>
    private var smallestPending: ?UInt64 = None
    private var revision = 0u64

    /**
     * 以本地动态表和首部限额创建编码器。
     *
     * @param limits HTTP/2 资源限额，默认 Http2Limits()。
     */
    public init(limits!: Http2Limits = Http2Limits()) {
        this.limits = limits
        table = HpackDynamicTable(UInt64(limits.maxHeaderTableBytes))
    }

    /**
     * 按对端容量和本地上限的较小值调整表；保留待发送的最小及最终容量指令，使旧草稿失效。
     *
     * @param value 新的表容量或容量上限，单位为字节。
     * @throws IllegalStateException 编码器版本号已耗尽。
     */
    public func updatePeerTableCapacity(value: UInt64): Unit {
        requireNextRevision()
        let capacity = min(value, UInt64(limits.maxHeaderTableBytes))
        table.updateAllowedCapacity(capacity)
        table.setCapacity(capacity)
        smallestPending = Some(min(smallestPending.getOrDefault({ => capacity }), capacity))
        pendingCapacity = Some(capacity)
        revision++
    }

    /**
     * 编码并立即提交动态索引及容量变更，调用方须按顺序发送。
     *
     * @param fields 按报文顺序排列的字段及其索引策略。
     * @return 完整压缩块的字节数组。
     * @throws IllegalStateException 编码器版本号已耗尽。
     * @throws HpackException 字段数、首部列表或压缩块超出限制。
     */
    public func encode(fields: Array<HpackFieldEncoding>): Array<Byte> {
        encodeAndPublish(fields, { block => block })
    }

    /**
     * 独占编码器期间调用发布回调，只有正常返回才提交整批索引与容量指令。抛错原样传播，不能引用被拒绝的块。
     *
     * @param fields 按报文顺序排列的字段及其索引策略。
     * @param publish 接收完整压缩块的回调，须整批接受或抛错，不得重入编码器。
     * @return 发布回调的返回值。
     * @throws IllegalStateException 编码器版本号已耗尽。
     * @throws HpackException 字段数、首部列表或压缩块超出限制。
     */
    public func encodeAndPublish<T>(fields: Array<HpackFieldEncoding>, publish: (Array<Byte>) -> T): T {
        let draft = prepare(fields)
        // The direct encoding API has exclusive ownership throughout its
        // publication callback; outside-gate callers use a validated draft.
        let result = publish(draft.block)
        install(draft)
        result
    }

    /**
     * 暂存首部编码与表变化，未发布前不改变已提交的动态索引。
     *
     * @param fields 按报文顺序排列的字段及其索引策略。
     * @return 与当前版本绑定的编码草稿。
     * @throws IllegalStateException 编码器版本号已耗尽。
     * @throws HpackException 字段数、首部列表或压缩块超出限制。
     */
    public func prepare(fields: Array<HpackFieldEncoding>): HpackEncodingDraft {
        requireNextRevision()
        validateEncodeList(fields)
        let output = ArrayList<Byte>()
        if (let Some(value) <- pendingCapacity) {
            if (let Some(low) <- smallestPending && low < value) {
                appendEncoded(output, encodeHpackInteger(low, 5u8, prefix: 0x20u8))
            }
            appendEncoded(output, encodeHpackInteger(value, 5u8, prefix: 0x20u8))
        }
        let staged = HpackEncodingTable(table)
        for (encodedField in fields) {
            encodeField(output, encodedField, staged)
            if (UInt64(output.size) > UInt64(limits.maxHeaderBlockBytes)) {
                throw HpackException("encoded HPACK block exceeds the configured compressed limit")
            }
        }
        HpackEncodingDraft(this, revision, staged.current, output.toArray())
    }

    /**
     * 在与整批发布相同的串行区检查草稿。
     *
     * @param draft 本编码器预先生成的编码草稿。
     * @return 来源为本编码器且版本仍一致时为 true。
     */
    public func isCurrent(draft: HpackEncodingDraft): Bool {
        refEq(draft.encoder, this) && draft.revision == revision
    }

    /**
     * 在同一串行事务内确认整批已获发送准入后，安装草稿中的表并推进版本。
     *
     * @param draft 本编码器预先生成的编码草稿。
     * @throws IllegalStateException 草稿过期或不属于此编码器。
     */
    public func commit(draft: HpackEncodingDraft): Unit {
        if (!isCurrent(draft)) { throw IllegalStateException("stale HTTP/2 header encoding") }
        install(draft)
    }

    private func install(draft: HpackEncodingDraft): Unit {
        table = draft.stagedTable
        pendingCapacity = None
        smallestPending = None
        revision++
    }

    private func requireNextRevision(): Unit {
        if (revision == UInt64.Max) { throw IllegalStateException("HTTP/2 header revision space exhausted") }
    }

    private func encodeField(output: ArrayList<Byte>, encoded: HpackFieldEncoding, staged: HpackEncodingTable): Unit {
        let field = encoded.field
        if (!isNeverIndexed(encoded.mode)) {
            if (let Some(index) <- staged.current.findExact(field.name, field.value)) {
                appendEncoded(output, encodeHpackInteger(index, 7u8, prefix: 0x80u8))
                return
            }
        }
        let nameIndex = match (staged.current.findName(field.name)) {
            case Some(value) => value
            case None => 0u64
        }
        match (encoded.mode) {
            case HpackIndexingMode.Incremental =>
                appendEncoded(output, encodeLiteral(field, nameIndex, 6u8, 0x40u8))
                staged.record(field)
            case HpackIndexingMode.WithoutIndexing =>
                appendEncoded(output, encodeLiteral(field, nameIndex, 4u8, 0x00u8))
            case HpackIndexingMode.NeverIndexed =>
                appendEncoded(output, encodeLiteral(field, nameIndex, 4u8, 0x10u8))
        }
    }

    private func encodeLiteral(
        field: HpackHeaderField,
        nameIndex: UInt64,
        prefixBits: UInt8,
        prefix: Byte
    ): Array<Byte> {
        let output = ArrayList<Byte>()
        appendEncoded(output, encodeHpackInteger(nameIndex, prefixBits, prefix: prefix))
        if (nameIndex == 0u64) { appendEncoded(output, bestString(field.name.toArray())) }
        appendEncoded(output, bestString(field.value.toArray()))
        output.toArray()
    }

    private func bestString(value: Array<Byte>): Array<Byte> {
        let raw = encodeHpackString(value, maxEncodedBytes: UInt64(limits.maxHeaderBlockBytes))
        let huffman = encodeHpackString(
            value, huffman: true, maxEncodedBytes: UInt64(limits.maxHeaderBlockBytes)
        )
        if (huffman.size < raw.size) { huffman } else { raw }
    }

    private func validateEncodeList(fields: Array<HpackFieldEncoding>): Unit {
        if (UInt64(fields.size) > UInt64(limits.maxHeaderFields)) {
            throw HpackException("HPACK header count exceeds the configured limit")
        }
        var bytes = 0u64
        for (encoded in fields) {
            let size = encoded.field.tableSize
            if (size > UInt64(limits.maxHeaderListBytes) -
                min(bytes, UInt64(limits.maxHeaderListBytes))) {
                throw HpackException("HPACK header list exceeds the configured limit")
            }
            bytes += size
        }
    }
}

private class HpackEncodingTable {
    var current: HpackDynamicTable
    private var owned = false
    init(current: HpackDynamicTable) { this.current = current }
    func record(field: HpackHeaderField): Unit {
        if (!owned) { current = current.fork(); owned = true }
        let _ = current.record(field, HpackIndexingMode.Incremental)
    }
}

private class DecodedLiteral {
    let field: HpackHeaderField
    let nextOffset: Int64
    init(field: HpackHeaderField, nextOffset: Int64) {
        this.field = field; this.nextOffset = nextOffset
    }
}

private func appendEncoded(output: ArrayList<Byte>, bytes: Array<Byte>): Unit {
    for (octet in bytes) { output.add(octet) }
}

private func hpackUtf8(bytes: Array<Byte>, kind: String): String {
    try {
        String.fromUtf8(bytes)
    } catch (_: IllegalArgumentException) {
        throw HpackException("HPACK literal ${kind} is not valid UTF-8")
    }
}

private func isNeverIndexed(mode: HpackIndexingMode): Bool {
    match (mode) { case HpackIndexingMode.NeverIndexed => true; case _ => false }
}
