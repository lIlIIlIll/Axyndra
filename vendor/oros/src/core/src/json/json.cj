package oros.json

import oros.io.{Reader, Writer}
import oros.serialization.{LimitError, Limits, StreamDecoder, StreamEncoder, Value}

/**
 * 输入无法表示为 JSON 树，例如容器在同一条遍历路径上引用自身，或视图暴露了重名成员。
 * 不同路径共享同一个无环容器是合法的。
 *
 * @group 10-application 应用 API
 */
public class JsonShapeError <: Exception {
    /**
     * 用发现的结构问题构造异常。
     *
     * @param message 说明无法构造 JSON 树的原因。
     */
    public init(message: String) { super(message) }
}

/**
 * 解析 `Value` 文档时发现的 JSON 语法错误，位置按原始 UTF-8 字节计算。
 *
 * @group 10-application 应用 API
 */
public class JsonError <: Exception {
    /**
     * 从文档开头到错误处的字节偏移。
     *
     * @return 从 0 开始的偏移量，不代表输入流已经读取的总字节数。
     */
    public let position: Int64
    /**
     * 错误所在的行，遇到 LF 后换行。
     *
     * @return 从 1 开始的行号。
     */
    public let line: Int64
    /**
     * 错误在当前行中的字节位置。
     *
     * @return 从 1 开始的列号，多字节字符占多列。
     */
    public let column: Int64

    /**
     * 保存错误位置，在消息后追加 `at 行:列`。
     *
     * @param message 不含位置后缀的错误说明。
     * @param position 从文档开头算起的零基字节偏移。
     * @param line 从 1 开始的行号。
     * @param column 从 1 开始的字节列号。
     */
    public init(message: String, position: Int64, line: Int64, column: Int64) {
        super("${message} at ${line}:${column}")
        this.position = position
        this.line = line
        this.column = column
    }
}

/**
 * 将一份完整的 JSON 文本解析为格式中立的值树。根值后只允许 JSON 空白。
 *
 * @param text 含一个根值的文本；空文本或只有空白的文本不合法。
 * @param limits 默认使用 `Limits()`，限制输入字节、容器深度、成员和元素总数、单个键或字符串解码后的字节数及数字字面量字节数。
 * @return 按输入顺序保存对象成员的 `Value`；小数、指数和超出 Int64 范围的整数保留数字原文。
 * @throws JsonError 文法无效、键解码后重复或存在多余内容。
 * @throws LimitError 文档超过任一读取限额。
 * @group 10-application 应用 API
 * @tag parse
 */
public func parse(text: String, limits!: Limits = Limits()): Value {
    readValueDocument(JsonDirectReader(text, config: valueReadOptions(limits), valueDocument: true), limits)
}

/**
 * 从输入流读取一份完整的 UTF-8 文档，直到 EOF；不适用于连续的多个根值。
 *
 * 读取可能预取错误位置之后的字节。底层异常原样传播，其中的进度只对应失败的那次读取。
 *
 * @param from 调用方持有的输入流，从当前位置开始读取，返回或失败时均不关闭。
 * @param limits 默认使用 `Limits()`，限制文档字节数、深度、元素与成员总数以及单个键、字符串和数字的字节数。
 * @return 保留对象成员顺序的 `Value` 树。
 * @throws JsonError UTF-8 或 JSON 语法无效、键解码后重复或根值之后有非空白内容。
 * @throws LimitError 文档超过读取限额；为判定 EOF 可能探读输入限额之外的一个字节。
 * @throws IOException 底层输入流读取失败。
 * @group 10-application 应用 API
 * @tag parse
 */
public func parseFrom(from: Reader, limits!: Limits = Limits()): Value {
    readValueDocument(JsonDirectReader(from, config: valueReadOptions(limits), valueDocument: true), limits)
}

private func valueReadOptions(limits: Limits): JsonReadOptions {
    JsonReadOptions(maxInputBytes: limits.maxInputBytes, maxStringBytes: limits.maxTextBytes,
        maxBufferedValueBytes: Int64.Max, maxDepth: limits.maxDepth)
}

private func readValueDocument(reader: JsonDirectReader, limits: Limits): Value {
    try {
        let result = ValueCodec(limits: limits).read(reader)
        reader.expectEnd()
        result
    } catch (failure: ValueSourceError) {
        throw failure.original
    } catch (error: JsonException) {
        match (error.code) {
            case "max_depth" => throw LimitError("depth", error.message)
            case "string_too_large" => throw LimitError("text", error.message)
            case "parse_error" | "duplicate_key" =>
                if (let Some(whereAt) <- error.location) {
                    throw JsonError(error.message, whereAt.byteOffset, whereAt.line, whereAt.column)
                }
            case _ => ()
        }
        throw error
    }
}

/**
 * 按默认 `Limits()` 将值树渲染成 JSON 文本，保留对象成员的插入顺序。
 *
 * @param value 待编码的值树，调用期间不得修改。
 * @param indent 每层缩进的空格数，默认为 0，表示紧凑输出。
 * @return 包含一个完整 JSON 值的字符串。
 * @throws IllegalArgumentException 缩进为负数。
 * @throws JsonShapeError 值树中存在循环引用。
 * @throws LimitError 深度、成员与元素总数、文本或数字超过默认限额。
 * @group 10-application 应用 API
 */
public func render(value: Value, indent!: Int64 = 0): String {
    render(value, limits: Limits(), indent: indent)
}

/**
 * 按指定限额渲染 JSON 文本，按插入顺序输出对象成员，在每个出现位置展开共享的无环子树。
 *
 * @param value 待编码的值树，调用期间不得修改。
 * @param limits 限制容器深度、成员与元素总数、单个键或字符串以及单个数字的字节数；`maxInputBytes` 不限制输出长度。
 * @param indent 每层缩进的空格数，默认为 0，表示紧凑输出。
 * @return 保留 `Value.Number` 字面量的完整 JSON 字符串。
 * @throws IllegalArgumentException 缩进为负数。
 * @throws JsonShapeError 同一条路径重复经过同一个容器。
 * @throws LimitError 值树超过指定的渲染限额。
 * @group 10-application 应用 API
 */
public func render(value: Value, limits!: Limits, indent!: Int64 = 0): String {
    let writer = JsonDirectWriter(JsonWriteOptions.forValue(indent, limits.maxDepth))
    ValueCodec(limits: limits).write(value, writer)
    writer.finishString()
}

/**
 * 用默认 `Limits()` 检查值树后，按对象插入顺序增量写出 UTF-8，不构造整份输出字符串。
 *
 * @param value 待编码的值树，调用期间不得修改。
 * @param to 借用的目标流，不刷新也不关闭。
 * @param indent 每层缩进的空格数，默认为 0，表示紧凑输出。
 * @throws IllegalArgumentException 缩进为负数。
 * @throws JsonShapeError 值树有环，尚未写入目标。
 * @throws LimitError 值树超过默认渲染限额，尚未写入目标。
 * @throws IOException 写入失败；底层异常原样传播，目标可能已接收部分前缀。
 * @group 10-application 应用 API
 */
public func renderTo(value: Value, to!: Writer, indent!: Int64 = 0): Unit {
    renderTo(value, to: to, limits: Limits(), indent: indent)
}

/**
 * 先检查整棵值树的形状与限额，再增量写出 UTF-8。对象保留插入顺序，共享的无环容器逐处写出。
 *
 * @param value 待编码的值树，检查和写入期间均不得修改。
 * @param to 调用方持有的目标流，不刷新也不关闭；失败后不回滚已写入的前缀。
 * @param limits 限制深度、成员与元素总数、单个键或字符串以及单个数字的字节数；不限制输出总字节数。
 * @param indent 每层缩进的空格数，默认为 0，表示紧凑输出。
 * @throws IllegalArgumentException 缩进为负数。
 * @throws JsonShapeError 值树有环，尚未写入目标。
 * @throws LimitError 值树超过指定渲染限额，尚未写入目标。
 * @throws IOException 目标写入失败；底层异常原样传播。
 * @group 10-application 应用 API
 */
public func renderTo(value: Value, to!: Writer, limits!: Limits, indent!: Int64 = 0): Unit {
    requireIndent(indent)
    let writer = JsonDirectWriter(to, config: JsonWriteOptions.forValue(indent, limits.maxDepth))
    ValueCodec(limits: limits).write(value, writer)
    writer.finish()
}

/**
 * 通过格式中立的流编解码接口读写单份 JSON 文档。读写共用一组限额，调用方管理端点。
 *
 * @group 10-application 应用 API
 */
public class JsonFormat <: StreamDecoder & StreamEncoder {
    private let limits: Limits
    private let indent: Int64

    /**
     * 为后续每次文档读写保存配置，缩进只影响编码。
     *
     * @param limits 默认使用 `Limits()`；输入总字节限额只用于解码。
     * @param indent 每层缩进的空格数，默认为 0，表示紧凑输出。
     * @throws IllegalArgumentException 缩进为负数。
     */
    public init(limits!: Limits = Limits(), indent!: Int64 = 0) {
        requireIndent(indent)
        this.limits = limits
        this.indent = indent
    }

    /**
     * 按构造时的限额从当前位置读取完整文档直到 EOF。
     *
     * @param from 借用的 UTF-8 输入流，不关闭；失败时可能已读过错误位置。
     * @return JSON 根值对应的格式中立值树。
     * @throws JsonError 文档语法或 UTF-8 无效、键重复或存在尾随非空白内容。
     * @throws LimitError 输入或值树超出读取限额。
     * @throws IOException 输入流读取失败，原样传播。
     */
    public func decode(from: Reader): Value { parseFrom(from, limits: limits) }

    /**
     * 用构造时的缩进配置将一个值写成 UTF-8 文档，写入前检查形状与限额。
     *
     * @param value 待编码的值树，调用期间不得修改。
     * @param to 借用的目标流，不刷新也不关闭。
     * @throws JsonShapeError 值树中存在循环引用。
     * @throws LimitError 值树超过渲染限额。
     * @throws IOException 目标写入失败，原样传播，已写入的前缀不会回滚。
     */
    public func encode(value: Value, to!: Writer): Unit { renderTo(value, to: to, limits: limits, indent: indent) }
}

private func requireIndent(indent: Int64): Unit {
    if (indent < 0) { throw IllegalArgumentException("negative indent") }
}
