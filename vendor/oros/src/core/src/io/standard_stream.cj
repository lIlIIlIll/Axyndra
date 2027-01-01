package oros.io

import oros.bytes.ByteView
import std.io.OutputStream

private class WriterOutputStream <: OutputStream {
    private let writer: Writer
    private let flusher: Flusher

    init(writer: Writer, flusher: Flusher) {
        this.writer = writer
        this.flusher = flusher
    }

    public func write(buffer: Array<Byte>): Unit {
        writeAll(ByteView(buffer), to: writer)
    }

    public func flush(): Unit { flusher.flush() }
}

/* Projects a flusher writer into a borrowed streaming output; close stays with the caller. */
/**
 * 把短写补为整写，只在显式刷新时调用底层 flush。非空写零进展报 WriteZero，失败保留累计接受量。
 *
 * @param writer 同时支持写入和刷新的目标。
 * @return 借用底层写入器的标准输出流，底层关闭仍由调用方负责。
 */
public func asOutputStream<W>(writer: W): OutputStream where W <: Writer & Flusher {
    WriterOutputStream(writer, writer)
}
