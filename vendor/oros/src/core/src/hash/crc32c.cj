package oros.hash

import oros.bytes.ByteView

/*
 * Castagnoli CRC-32C: reflected polynomial 0x82F63B78, distinct from the IEEE
 * Crc32 used by ZIP and gzip. Like Crc32 it is an incremental value type: copy
 * an instance to snapshot progress, and call reset to begin another message.
 * The shared table is built once and is not reachable from consumers.
 */
private let crc32cTable: Array<UInt32> = buildReflectedCrcTable(0x82f63b78u32)

/**
 * 增量计算 Castagnoli CRC-32C，反射多项式为 `0x82F63B78`，不能替代 gzip 使用的 `Crc32`。
 * 复制结构体可保存当前进度；同一实例的更新须由调用方串行化。
 */
public struct Crc32c {
    private var register: UInt32

    /** 从空消息开始计算，初始校验和为零。 */
    public init() {
        register = 0xffffffffu32
    }

    /** 清除已累计的前缀，将校验和恢复为零。 */
    public mut func reset(): Unit {
        register = 0xffffffffu32
    }

    /**
     * 在当前消息末尾加入一个字节并更新 CRC-32C。
     * @param byte 参与校验的下一个字节。
     */
    public mut func update(byte: Byte): Unit {
        register = (register >> UInt64(8)) ^ crc32cTable[Int64((register ^ UInt32(byte)) & 255u32)]
    }

    /**
     * 按顺序累计整段内容，不复制或保留输入。
     * @param bytes 调用期间借用的字节范围；空范围不改变状态。
     */
    public mut func update(bytes: ByteView): Unit {
        for (index in 0..bytes.size) {
            update(bytes[index])
        }
    }

    /**
     * 查看当前消息的 CRC-32C，不结束计算。
     * @return 自构造或最近一次重置以来所有输入字节的校验和。
     */
    public prop value: UInt32 {
        get() { register ^ 0xffffffffu32 }
    }
}
