package oros.hash

import oros.binary.getU64LE
import oros.bytes.ByteView
import std.math.rotate
import std.overflow.*

private const Prime1: UInt64 = 0x9e3779b185ebca87
private const Prime2: UInt64 = 0xc2b2ae3d27d4eb4f
private const Prime3: UInt64 = 0x165667b19e3779f9
private const Prime4: UInt64 = 0x85ebca77c2b2ae63
private const Prime5: UInt64 = 0x27d4eb2f165667c5

/**
 * 增量计算非密码学散列 XXH64，字运算按 2 的 64 次方取模。
 * 复制结构体时连同不足 32 字节的尾段一起复制，各副本可独立继续计算。
 * 同一实例的更新由调用方串行化。
 */
public struct XxHash64 {
    private let seed: UInt64
    private var lanes: VArray<UInt64, $4>
    private var tail: VArray<UInt64, $4> = [0, 0, 0, 0]
    private var length: UInt64 = 0

    /**
     * 用指定种子初始化空消息的散列状态。
     * @param seed 参与散列的初始值，默认 `0`；比较结果时应使用相同种子。
     */
    public init(seed!: UInt64 = 0) {
        this.seed = seed
        lanes = initialLanes(seed)
    }

    /** 丢弃所有已累计的字节，使用构造时的种子重新开始。 */
    public mut func reset(): Unit {
        lanes = initialLanes(seed)
        length = 0
    }

    /**
     * 将一个字节追加到当前消息。
     * @param byte 消息中的下一个字节。
     * @throws IllegalArgumentException 已累计 `UInt64.Max` 字节；原状态不变。
     */
    public mut func update(byte: Byte): Unit {
        if (length == UInt64.Max) { throw IllegalArgumentException("XXH64 length overflow") }
        appendByte(byte)
    }

    /**
     * 按顺序追加整段字节，直接处理完整的 32 字节块，仅保留未完成块的内容。
     * @param bytes 只在调用期间借用的消息片段；允许空视图。
     * @throws IllegalArgumentException 追加后总字节数将超过 `UInt64.Max`；不接受任何前缀。
     */
    public mut func update(bytes: ByteView): Unit {
        if (UInt64(bytes.size) > UInt64.Max - length) { throw IllegalArgumentException("XXH64 length overflow") }
        var offset: Int64 = 0
        while (offset < bytes.size && (length & 31) != 0) {
            appendByte(bytes[offset])
            offset++
        }
        while (bytes.size - offset >= 32) {
            for (i in 0..4) { lanes[i] = round(lanes[i], getU64LE(bytes, offset + i * 8)) }
            length += 32
            offset += 32
        }
        while (offset < bytes.size) {
            appendByte(bytes[offset])
            offset++
        }
    }

    private mut func appendByte(byte: Byte): Unit {
        let lane = Int64((length & 31) >> 3)
        let shift = (length & 7) * 8
        if (shift == 0) { tail[lane] = 0 }
        tail[lane] |= UInt64(byte) << shift
        length++
        if ((length & 31) == 0) {
            for (i in 0..4) { lanes[i] = round(lanes[i], tail[i]) }
        }
    }

    private func initialDigest(): UInt64 {
        if (length < 32) { return seed.wrappingAdd(Prime5) }
        var digest = rotate(lanes[0], 1).wrappingAdd(rotate(lanes[1], 7))
            .wrappingAdd(rotate(lanes[2], 12)).wrappingAdd(rotate(lanes[3], 18))
        for (i in 0..4) {
            digest = (digest ^ round(0, lanes[i])).wrappingMul(Prime1).wrappingAdd(Prime4)
        }
        digest
    }

    /**
     * 计算当前前缀的散列值，不消耗尾段，之后仍可继续更新。
     * @return 使用构造种子对最近一次重置以来全部输入计算的 64 位散列值。
     */
    public prop value: UInt64 {
        get() {
            var digest = initialDigest().wrappingAdd(length)
            let complete = Int64((length & 31) >> 3)
            for (i in 0..complete) {
                digest ^= round(0, tail[i])
                digest = rotate(digest, 27).wrappingMul(Prime1).wrappingAdd(Prime4)
            }
            var word = tail[complete]
            if ((length & 4) != 0) {
                digest ^= (word & 0xffffffffu64).wrappingMul(Prime1)
                digest = rotate(digest, 23).wrappingMul(Prime2).wrappingAdd(Prime3)
                word = word >> 32
            }
            for (_ in 0..Int64(length & 3)) {
                digest ^= (word & 255).wrappingMul(Prime5)
                digest = rotate(digest, 11).wrappingMul(Prime1)
                word = word >> 8
            }
            digest = (digest ^ (digest >> 33)).wrappingMul(Prime2)
            digest = (digest ^ (digest >> 29)).wrappingMul(Prime3)
            digest ^ (digest >> 32)
        }
    }
}

private func initialLanes(seed: UInt64): VArray<UInt64, $4> {
    [seed.wrappingAdd(Prime1).wrappingAdd(Prime2), seed.wrappingAdd(Prime2), seed, seed.wrappingSub(Prime1)]
}

private func round(accumulator: UInt64, lane: UInt64): UInt64 {
    rotate(accumulator.wrappingAdd(lane.wrappingMul(Prime2)), 31).wrappingMul(Prime1)
}
