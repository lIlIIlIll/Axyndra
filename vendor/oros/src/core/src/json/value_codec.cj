package oros.json

import oros.serialization.{ExactNumber, Limits, Map, Value, arrayOf}
import std.collection.ArrayList

/**
 * 在语义 JSON 读写器和格式中立的 `Value` 之间直接转换一个值，无需中间 DOM。
 * 可嵌入其他 codec，完整文档的结束检查和输出收尾由外层负责。
 *
 * @group 10-application 应用 API
 */
public class ValueCodec <: JsonCodec<Value> {
    private let limits: Limits

    /**
     * 为每次转换设置独立的值树预算。
     *
     * @param limits 默认使用 `Limits()`；约束深度、成员和元素总数、每个键或字符串的字节数及数字字节数。原始输入总量由外层读入器限制。
     */
    public init(limits!: Limits = Limits()) { this.limits = limits }

    /**
     * 从当前值开始读取，完整消费该值后返回，不要求已经到达文档末尾。
     *
     * @param reader 定位到待解码值的语义读取器；读取失败不回退。
     * @return 保留成员顺序的值树；可用 Int64 表示的整数字面量归入 `Value.Integer`，其余数字归入 `Value.Number`。
     * @throws LimitError 当前值超出值树预算。
     * @throws JsonException 读取器报告语法、状态或读取选项错误。
     */
    public func read(reader: JsonReader): Value {
        let budget = JsonBudget(limits)
        let frames = ArrayList<ValueFrame>()
        while (true) {
            let kind = reader.peekKind()
            var completed: Value
            match (kind) {
                case JsonKind.Object | JsonKind.Array =>
                    budget.requireDepth(frames.size)
                    let frame = ValueFrame(isObject(kind))
                    if (frame.fields.isSome()) { reader.startObject() } else { reader.startArray() }
                    if (frame.prepare(reader, budget)) {
                        frames.add(frame)
                        continue
                    }
                    completed = frame.finish(reader)
                case JsonKind.Null => reader.readNull(); completed = Value.Null
                case JsonKind.Boolean => completed = Value.Boolean(reader.readBool())
                case JsonKind.String =>
                    let text = match (reader) {
                        case source: JsonDirectReader => source.readValueString(limits.maxTextBytes)
                        case source: FastSemanticReaderAdapter => source.readValueString(limits.maxTextBytes)
                        case _ =>
                            let text = reader.readString()
                            budget.requireTextRoom(0, text.size)
                            text
                    }
                    completed = Value.Text(text)
                case JsonKind.Number =>
                    completed = match (reader) {
                        case source: JsonDirectReader =>
                            let number = source.readScannedNumber(limits.maxNumberBytes)
                            if (number.literal.isEmpty()) { Value.Integer(number.integer) }
                            else { Value.Number(ExactNumber(number.literal, limits: limits)) }
                        case _ => classifyLiteral(reader.readNumberLiteral(), limits)
                    }
            }
            while (!frames.isEmpty()) {
                let top = frames.size - 1
                let frame = frames[top]
                frame.add(completed)
                if (frame.prepare(reader, budget)) { break }
                completed = frame.finish(reader)
                frames.remove(at: top)
            }
            if (frames.isEmpty()) { return completed }
        }
        throw IllegalStateException("unreachable JSON traversal")
    }

    /**
     * 在写出任何标记前检查整棵树，然后按成员插入顺序写入一个值，不结束外层文档。
     *
     * @param value 调用期间保持不变的值树，允许在不同路径复用无环容器。
     * @param writer 可接收下一个值的语义写入器，写入失败后可能保留前缀。
     * @throws JsonShapeError 同一遍历路径上出现循环引用。
     * @throws LimitError 值树超出构造时设置的预算。
     * @throws JsonException 写入器拒绝当前操作或超过其输出限制。
     */
    public func write(value: Value, writer: JsonWriter): Unit {
        visitTree(value, RenderCheck(limits))
        visitTree(value, CodecValueWriter(writer))
    }
}

private func isObject(kind: JsonKind): Bool {
    match (kind) {
        case JsonKind.Object => true
        case _ => false
    }
}

private func classifyLiteral(text: String, limits: Limits): Value {
    let number = ExactNumber(text, limits: limits)
    for (index in 0..text.size) {
        let byte = text[index]
        if (byte == b'.' || byte == b'e' || byte == b'E') { return Value.Number(number) }
    }
    try { Value.Integer(number.toInt64Exact()) }
    catch (_: OverflowException) { Value.Number(number) }
}

private class ValueFrame {
    let fields: Option<Map>
    private let items: Option<ArrayList<Value>>
    var name = ""

    init(object: Bool) {
        fields = if (object) { Some(Map()) } else { None<Map> }
        items = if (object) { None<ArrayList<Value>> } else { Some(ArrayList<Value>()) }
    }

    func prepare(reader: JsonReader, budget: JsonBudget): Bool {
        if (fields.isSome()) {
            if (!reader.hasObjectField()) { return false }
            name = match (reader) {
                case source: JsonDirectReader => source.readValueName(budget.maxTextBytes)
                case source: FastSemanticReaderAdapter => source.readValueName(budget.maxTextBytes)
                case _ =>
                    let key = reader.readName()
                    budget.requireTextRoom(0, key.size)
                    key
            }
        } else {
            if (let direct: JsonDirectReader <- reader) {
                return direct.prepareValueArrayItem(items.getOrThrow(), budget)
            }
            if (!reader.hasArrayItem()) { return false }
        }
        budget.countItem()
        true
    }

    func add(value: Value): Unit {
        match (fields) {
            case Some(map) => map.put(name, value)
            case None => items.getOrThrow().add(value)
        }
    }

    func finish(reader: JsonReader): Value {
        if (fields.isSome()) { reader.endObject() } else { reader.endArray() }
        value()
    }

    func value(): Value {
        match (fields) {
            case Some(map) => Value.Record(map)
            case None => arrayOf(items.getOrThrow().toArray())
        }
    }
}

private class CodecValueWriter <: JsonTreeVisitor {
    CodecValueWriter(let writer: JsonWriter) {}

    public func enter(node: JsonContainer, _: Int64): Unit {
        match (node) {
            case JsonContainer.Record(_) => writer.startObject()
            case JsonContainer.Sequence(_) => writer.startArray()
        }
    }

    public func member(name: Option<String>, _: Int64, _: Int64): Unit {
        if (let Some(key) <- name) { writer.writeName(key) }
    }

    public func scalar(value: Value): Unit {
        match (value) {
            case Value.Null => writer.writeNull()
            case Value.Boolean(flag) => writer.writeBool(flag)
            case Value.Text(text) => writer.writeString(text)
            case Value.Integer(integer) => writer.writeInt64(integer)
            case Value.Number(number) => writer.writeNumberLiteral(number.numberText)
            case _ => throw IllegalStateException("JSON container passed as a scalar")
        }
    }

    public func leave(node: JsonContainer, _: Int64, _: Int64): Unit {
        match (node) {
            case JsonContainer.Record(_) => writer.endObject()
            case JsonContainer.Sequence(_) => writer.endArray()
        }
    }
}

/**
 * 遍历只读视图，按原成员顺序构造独立的格式中立值树，不关闭视图所属文档。
 *
 * @param view 待转换的根视图，遍历期间必须保持有效且内容不变。
 * @param limits 默认使用 `Limits()`，约束深度、成员与元素总数、键和字符串及数字字面量的字节数。
 * @return 不再依赖源文档的 `Value`；共享的子树在各位置分别构造。
 * @throws JsonShapeError 视图含重名对象成员，或在同一条路径上再次遇到相同的 JsonNode 容器。
 * @throws LimitError 转换超出值树预算。
 * @throws JsonException 源视图不再可读或访问失败。
 * @group 10-application 应用 API
 */
public func toValue(view: JsonValueView, limits!: Limits = Limits()): Value {
    let budget = JsonBudget(limits)
    let frames = ArrayList<ViewFrame>()
    var current = view
    while (true) {
        var completed: Value
        let kind = current.kind()
        match (kind) {
            case JsonKind.Object | JsonKind.Array =>
                if (let node: JsonNode <- current) {
                    for (ancestor in frames) {
                        if (let previous: JsonNode <- ancestor.view) {
                            if (refEq(node, previous)) { throw JsonShapeError("cyclic JSON container") }
                        }
                    }
                }
                budget.requireDepth(frames.size)
                let frame = ViewFrame(current, ValueFrame(isObject(kind)))
                if (frame.count != 0) {
                    current = frame.next(budget)
                    frames.add(frame)
                    continue
                }
                completed = frame.output.value()
            case JsonKind.Null => completed = Value.Null
            case JsonKind.Boolean => completed = Value.Boolean(current.asBool())
            case JsonKind.String =>
                let text = current.asString()
                budget.requireTextRoom(0, text.size)
                completed = Value.Text(text)
            case JsonKind.Number => completed = classifyLiteral(current.asNumberText(), limits)
        }
        while (!frames.isEmpty()) {
            let top = frames.size - 1
            let frame = frames[top]
            frame.output.add(completed)
            if (frame.index < frame.count) { current = frame.next(budget); break }
            completed = frame.output.value()
            frames.remove(at: top)
        }
        if (frames.isEmpty()) { return completed }
    }
    throw IllegalStateException("unreachable JSON view traversal")
}

private class ViewFrame {
    let view: JsonValueView
    let output: ValueFrame
    let count: Int64
    var index: Int64 = 0

    init(view: JsonValueView, output: ValueFrame) {
        this.view = view
        this.output = output
        this.count = view.size()
    }

    func next(budget: JsonBudget): JsonValueView {
        budget.countItem()
        let member = index
        index++
        if (let Some(fields) <- output.fields) {
            let key = view.memberName(member)
            budget.requireTextRoom(0, key.size)
            if (fields.contains(key)) { throw JsonShapeError("duplicate JSON object name") }
            output.name = key
            return view.memberValue(member)
        }
        view.element(member).getOrThrow()
    }
}

/**
 * 按成员插入顺序构造可变 JSON 树；共享的无环子树在每个位置分别展开。
 *
 * @param value 转换期间保持不变的格式中立值树。
 * @param limits 默认使用 `Limits()`，限制深度、成员与元素总数、单个键或字符串及数字字面量的字节数。
 * @return 不与输入共享可变容器的根节点。
 * @throws JsonShapeError 值树中存在循环引用。
 * @throws LimitError 值树超出指定预算。
 * @group 10-application 应用 API
 */
public func toJsonNode(value: Value, limits!: Limits = Limits()): JsonNode {
    visitTree(value, RenderCheck(limits))
    let build = NodeWriter()
    visitTree(value, build)
    build.root.getOrThrow()
}

private class NodeWriter <: JsonTreeVisitor {
    private let path = ArrayList<JsonNode>()
    private var name = ""
    var root: Option<JsonNode> = None

    private func add(child: JsonNode): Unit {
        if (path.isEmpty()) { root = Some(child); return }
        match (path[path.size - 1]) {
            case object: JsonObject => object.put(name, child)
            case array: JsonArray => array.add(child)
            case _ => throw IllegalStateException("invalid JSON parent")
        }
    }

    public func enter(node: JsonContainer, _: Int64): Unit {
        let child: JsonNode = match (node) {
            case JsonContainer.Record(_) => JsonObject()
            case JsonContainer.Sequence(_) => JsonArray()
        }
        add(child)
        path.add(child)
    }

    public func member(key: Option<String>, _: Int64, _: Int64): Unit {
        if (let Some(value) <- key) { name = value }
    }

    public func scalar(value: Value): Unit {
        let child: JsonNode = match (value) {
            case Value.Null => JsonNullValue()
            case Value.Boolean(flag) => JsonBoolValue(flag)
            case Value.Text(text) => JsonStringValue(text)
            case Value.Integer(integer) => JsonIntValue(integer)
            case Value.Number(number) => JsonNumberLiteralValue.fromParsedLiteral(number.numberText)
            case _ => throw IllegalStateException("JSON container passed as a scalar")
        }
        add(child)
    }

    public func leave(_: JsonContainer, _: Int64, _: Int64): Unit { path.remove(at: path.size - 1) }
}
