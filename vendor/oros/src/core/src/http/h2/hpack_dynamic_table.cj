/*
 * Adapted from Wirestack d496a242fec98cc3271f8f71b5a79a3aba60feea,
 * src/internal/http2/hpack_dynamic_table.cj, under Apache-2.0. Modified for
 * Oros: final package `oros.http.h2`; no behavioural change. One instance is
 * owned per compression direction per connection.
 */
internal package oros.http.h2

import std.collection.ArrayList

/**
 * 控制字面量字段能否进入动态表。
 */
public enum HpackIndexingMode {
    /**
     * 使用增量索引，符合条件时记录新字段。
     */
    | Incremental
    /**
     * 本次不加入动态表。
     */
    | WithoutIndexing
    /**
     * 标记为禁止索引，避免敏感字段进入共享压缩状态。
     */
    | NeverIndexed
}

/**
 * 按 RFC 7541 维护动态表，最新条目的线索引为 62；每次变更同步淘汰最旧的超额条目。
 */
public class HpackDynamicTable {
    private let entries = ArrayList<HpackHeaderField>()
    private var allowedCapacityValue: UInt64
    private var capacityValue: UInt64
    private var usedBytesValue: UInt64 = 0u64

    /**
     * 限定可设置的动态表容量。
     *
     * @return 当前允许的最大字节数。
     */
    public prop allowedCapacity: UInt64 { get() { allowedCapacityValue } }
    /**
     * 指示生效的动态表容量。
     *
     * @return 当前可用的计费字节上限。
     */
    public prop capacity: UInt64 { get() { capacityValue } }
    /**
     * 统计动态表实际计费量。
     *
     * @return 含每项 32 字节开销的总字节数。
     */
    public prop usedBytes: UInt64 { get() { usedBytesValue } }
    /**
     * 统计仍可索引的动态条目。
     *
     * @return 不含静态表的条目数量。
     */
    public prop entryCount: Int64 { get() { entries.size } }

    /**
     * 创建空动态表，初始容量等于允许上限。
     *
     * @param allowedCapacity 允许的最大动态表字节数。
     */
    public init(allowedCapacity: UInt64) {
        allowedCapacityValue = allowedCapacity
        capacityValue = allowedCapacity
    }

    // Fields are immutable. A tentative block needs its own index order and
    // eviction counters only when the first literal would actually mutate it.
    func fork(): HpackDynamicTable {
        let next = HpackDynamicTable(allowedCapacityValue)
        next.capacityValue = capacityValue
        next.usedBytesValue = usedBytesValue
        for (field in entries) { next.entries.add(field) }
        next
    }

    /**
     * 更新设置给出的硬上限，必要时立即缩容淘汰；提高上限不主动扩容。
     *
     * @param value 新的表容量或容量上限，单位为字节。
     */
    public func updateAllowedCapacity(value: UInt64): Unit {
        allowedCapacityValue = value
        if (capacityValue > value) { capacityValue = value }
        evictToCapacity()
    }

    /**
     * 应用首部块的表大小更新，缩容时同步淘汰。
     *
     * @param value 新的表容量或容量上限，单位为字节。
     * @throws HpackException 容量超过允许上限。
     */
    public func setCapacity(value: UInt64): Unit {
        if (value > allowedCapacityValue) {
            throw HpackException("HPACK dynamic table size update exceeds the peer limit")
        }
        capacityValue = value
        evictToCapacity()
    }

    /**
     * 仅对增量索引写入。字段大于当前容量时清空动态表并放弃插入。
     *
     * @param field 待处理的首部字段。
     * @param mode 决定是否记录条目的索引模式。
     * @return 实际插入时为 true，未索引或过大时为 false。
     * @throws HpackException 要求对敏感字段进行增量索引。
     */
    public func record(field: HpackHeaderField, mode: HpackIndexingMode): Bool {
        match (mode) {
            case HpackIndexingMode.WithoutIndexing => return false
            case HpackIndexingMode.NeverIndexed => return false
            case HpackIndexingMode.Incremental => ()
        }
        if (field.sensitive) {
            throw HpackException("sensitive HPACK fields cannot use incremental indexing")
        }
        let size = field.tableSize
        if (size > capacityValue) {
            clear()
            return false
        }
        entries.add(HpackHeaderField(field.name, field.value))
        usedBytesValue += size
        evictToCapacity()
        true
    }

    /**
     * 按一套编号查询静态表和动态表。
     *
     * @param index 从一开始的 HPACK 线索引。
     * @return 给定线索引对应的字段。
     * @throws HpackException 索引为零或超出当前表范围。
     */
    public func get(index: UInt64): HpackHeaderField {
        if (index == 0u64) { throw HpackException("HPACK index zero is invalid") }
        if (index <= hpackStaticTableSize()) { return hpackStaticTableEntry(index) }
        let dynamicOffset = index - hpackStaticTableSize() - 1u64
        if (dynamicOffset >= UInt64(entries.size)) {
            throw HpackException("HPACK dynamic-table index is out of bounds")
        }
        let position = entries.size - 1 - Int64(dynamicOffset)
        let field = entries[position]
        HpackHeaderField(field.name, field.value, sensitive: field.sensitive)
    }

    /**
     * 优先从静态表查找名称和值均相等的字段。
     *
     * @param name 首部字段名。
     * @param value 首部字段的值文本。
     * @return 匹配项的最小线索引，无匹配时为 None。
     */
    public func findExact(name: String, value: String): ?UInt64 {
        for (index in 1u64..(hpackStaticTableSize() + 1u64)) {
            let field = hpackStaticTableEntry(index)
            if (field.name == name && field.value == value) { return Some(index) }
        }
        for (offset in 0..entries.size) {
            let field = entries[entries.size - 1 - offset]
            if (field.name == name && field.value == value) {
                return Some(hpackStaticTableSize() + 1u64 + UInt64(offset))
            }
        }
        None<UInt64>
    }

    /**
     * 优先从静态表查找同名字段。
     *
     * @param name 首部字段名。
     * @return 匹配名称的最小线索引，无匹配时为 None。
     */
    public func findName(name: String): ?UInt64 {
        for (index in 1u64..(hpackStaticTableSize() + 1u64)) {
            if (hpackStaticTableEntry(index).name == name) { return Some(index) }
        }
        for (offset in 0..entries.size) {
            let field = entries[entries.size - 1 - offset]
            if (field.name == name) {
                return Some(hpackStaticTableSize() + 1u64 + UInt64(offset))
            }
        }
        None<UInt64>
    }

    /**
     * 清空动态条目并归零计费字节，保留当前容量及上限。
     */
    public func clear(): Unit {
        entries.clear()
        usedBytesValue = 0u64
    }

    private func evictToCapacity(): Unit {
        while (usedBytesValue > capacityValue && !entries.isEmpty()) {
            let removed = entries.remove(at: 0)
            usedBytesValue -= removed.tableSize
        }
    }
}
