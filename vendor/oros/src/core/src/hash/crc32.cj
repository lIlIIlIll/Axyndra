package oros.hash

import oros.bytes.ByteView

/*
 * One table shared by every instance, so a stream codec no longer builds 256
 * entries for each decoder. It is written only during construction and is not
 * part of the package's public surface. Declared before `Crc32` because a
 * top-level `let` must precede its use site.
 */
internal func buildReflectedCrcTable(polynomial: UInt32): Array<UInt32> {
    let table = Array<UInt32>(256, repeat: 0u32)
    for (index in 0..256) {
        var value = UInt32(index)
        for (_ in 0..8) {
            value = if ((value & 1u32) != 0u32) {
                (value >> UInt64(1)) ^ polynomial
            } else {
                value >> UInt64(1)
            }
        }
        table[index] = value
    }
    table
}

private let crc32Table: Array<UInt32> = buildReflectedCrcTable(0xedb88320u32)

/**
 * 增量计算 IEEE 802.3 CRC-32，使用反射多项式 `0xEDB88320`，适用于 gzip 和 PNG。
 *
 * 可任意分块输入。复制结构体即可保存当前进度；所有实例共享只读查表数据。
 * 同一实例的更新由调用方串行化。
 */
public struct Crc32 {
    private var register: UInt32

    /** 以全 1 寄存器开始一条新消息，空输入的校验和为零。 */
    public init() {
        register = 0xffffffffu32
    }

    /** 丢弃此前输入，恢复到空消息的初始状态。 */
    public mut func reset(): Unit {
        register = 0xffffffffu32
    }

    /**
     * 将单个字节计入当前消息。
     * @param byte 紧接已有前缀的下一个字节。
     */
    public mut func update(byte: Byte): Unit {
        register = (register >> UInt64(8)) ^ crc32Table[Int64((register ^ UInt32(byte)) & 255u32)]
    }

    /**
     * 按视图顺序继续计算 CRC-32，不复制或保留输入。
     * @param bytes 本次借用的消息片段；空片段不改变进度。
     */
    public mut func update(bytes: ByteView): Unit {
        for (index in 0..bytes.size) {
            update(bytes[index])
        }
    }

    /**
     * 查看当前前缀的校验和，不终止后续更新。
     * @return 自构造或最近一次重置以来的寄存器按位取反结果。
     */
    public prop value: UInt32 {
        get() { register ^ 0xffffffffu32 }
    }
}
