package oros.serialization

import std.collection.{ArrayList, HashMap}
import std.sync.AtomicUInt64
import oros.serialization.number_lexing.int64LiteralBytes
import std.math.numeric.{BigInt, Decimal}

/**
 * 格式无关的文档值。整数与保留原拼写的数字分开表示，数组和对象节点可以共享。
 */
public enum Value {
    /**
     * 显式空值，与对象中缺少某个键不同。
     */
    | Null
    /**
     * 布尔值，携带真或假。
     */
    | Boolean(Bool)
    /**
     * 以 Int64 表示的有符号整数，不保留数字拼写。
     */
    | Integer(Int64)
    /**
     * 携带验证过的精确十进制数字及原始拼写。
     */
    | Number(ExactNumber)
    /**
     * 字符串值，不自动解释为数字。
     */
    | Text(String)
    /**
     * 携带有独立引用身份的数组节点。
     */
    | ArrayValue(ValueArray)
    /**
     * 携带按键首次插入顺序排列的对象。
     */
    | Record(Map)

    /**
     * 判断是否为显式空值。
     * @return 仅 Null 分支为真。
     */
    public prop isNull: Bool {
        get() {
            match (this) {
                case Null => true
                case _ => false
            }
        }
    }

    /**
     * 只拆出布尔分支。
     * @return 布尔载荷。
     * @throws TypeError 当前值不是 Boolean 分支。
     */
    public func asBoolean(): Bool {
        match (this) {
            case Boolean(value) => value
            case _ => throw TypeError("expected a boolean")
        }
    }

    /**
     * 只拆出整数分支，不转换数学值为整数的 Number。
     * @return 有符号整数载荷。
     * @throws TypeError 当前值不是 Integer 分支。
     */
    public func asInteger(): Int64 {
        match (this) {
            case Integer(value) => value
            case _ => throw TypeError("expected an integer")
        }
    }

    /**
     * 只拆出精确数字分支，不把 Integer 转成字面量。
     * @return 保留原拼写的数字。
     * @throws TypeError 当前值不是 Number 分支。
     */
    public func asNumber(): ExactNumber {
        match (this) {
            case Number(value) => value
            case _ => throw TypeError("expected an exact number token")
        }
    }

    /**
     * 从 Integer 或 Number 精确转换为有符号 64 位整数。
     * @return 与输入等值的整数。
     * @throws TypeError 当前值不是数字或含非零小数部分。
     * @throws OverflowException 整数超出 Int64 范围。
     */
    public func toInt64Exact(): Int64 {
        match (this) {
            case Integer(value) => value
            case Number(value) => value.toInt64Exact()
            case _ => throw TypeError("expected a number")
        }
    }

    /**
     * 从 Integer 或 Number 精确转换为无符号 64 位整数。
     * @return 与输入等值的非负整数，负零转为零。
     * @throws TypeError 当前值不是数字或含非零小数部分。
     * @throws OverflowException 整数为负或超出 UInt64 上限。
     */
    public func toUInt64Exact(): UInt64 {
        match (this) {
            case Integer(value) =>
                if (value < 0) { throw OverflowException("negative value does not fit UInt64") }
                UInt64(value)
            case Number(value) => value.toUInt64Exact()
            case _ => throw TypeError("expected a number")
        }
    }

    /**
     * 从两种数字分支精确构造大整数。
     * @param limits 默认 Limits()，限制含指数展开补零在内的整数位数。
     * @return 与输入等值的大整数。
     * @throws TypeError 当前值不是数字或数学值不是整数。
     * @throws LimitError 超出转换位数预算。
     */
    public func toBigIntExact(limits!: Limits = Limits()): BigInt {
        match (this) {
            case Integer(value) =>
                requireNumericDigits(integerDigits(value), 0, limits)
                BigInt(value)
            case Number(value) => value.toBigIntExact(limits: limits)
            case _ => throw TypeError("expected a number")
        }
    }

    /**
     * 将两种数字分支转换为等值的十进制数，允许调整标度。
     * @param limits 默认 Limits()，限制转换所需系数的位数。
     * @return 精确十进制结果，不保证保留原标度。
     * @throws TypeError 当前值不是数字。
     * @throws OverflowException 所需标度超过 Int32.Max。
     * @throws LimitError 系数超过转换位数预算。
     */
    public func toDecimalExact(limits!: Limits = Limits()): Decimal {
        match (this) {
            case Integer(value) =>
                var coefficient = value
                var scale: Int32 = 0
                while (coefficient != 0 && coefficient % 10 == 0) {
                    coefficient /= 10
                    scale--
                }
                requireNumericDigits(integerDigits(coefficient), 0, limits)
                if (scale == 0) { Decimal(value) } else { Decimal(BigInt(coefficient), scale) }
            case Number(value) => value.toDecimalExact(limits: limits)
            case _ => throw TypeError("expected a number")
        }
    }

    /**
     * 将两种数字分支转成双精度浮点数，允许舍入。
     * @return 有限结果，精确数字下溢至零时保留符号。
     * @throws TypeError 当前值不是数字。
     * @throws OverflowException 结果会溢出为无穷大。
     */
    public func toFloat64(): Float64 {
        match (this) {
            case Integer(value) => Float64(value)
            case Number(value) => value.toFloat64()
            case _ => throw TypeError("expected a number")
        }
    }

    /**
     * 只拆出文本分支，不格式化其他值。
     * @return 原字符串。
     * @throws TypeError 当前值不是 Text 分支。
     */
    public func asText(): String {
        match (this) {
            case Text(value) => value
            case _ => throw TypeError("expected text")
        }
    }

    /**
     * 借用数组节点的元素存储，不复制元素。
     * @return 与节点共享的数组，修改元素会反映到节点。
     * @throws TypeError 当前值不是 ArrayValue 分支。
     */
    public func asArray(): Array<Value> {
        match (this) {
            case ArrayValue(array) => array.items
            case _ => throw TypeError("expected an array")
        }
    }

    /**
     * 访问对象节点，不复制键值。
     * @return 原有的可变有序对象。
     * @throws TypeError 当前值不是 Record 分支。
     */
    public func asObject(): Map {
        match (this) {
            case Record(fields) => fields
            case _ => throw TypeError("expected an object")
        }
    }
}

private func integerDigits(value: Int64): Int64 {
    int64LiteralBytes(value) - (if (value < 0) { 1 } else { 0 })
}

/**
 * 为数组和对象节点提供稳定的引用身份，可用作遍历路径集合的键。内容变化不改变身份。
 */
public abstract class ValueContainer <: Equatable<ValueContainer> & Hashable {
    private static let NextHash = AtomicUInt64(0)
    private let hash = Int64(NextHash.fetchAdd(1) & UInt64(Int64.Max))

    /**
     * 比较节点身份，不递归比较内容。
     * @param other 另一容器节点。
     * @return 仅在两者引用同一实例时为真。
     */
    public operator func ==(other: ValueContainer): Bool { refEq(this, other) }
    /**
     * 按节点身份散列，不暴露存储地址。
     * @return 实例生命周期内稳定的散列值，不保证唯一。
     */
    public func hashCode(): Int64 { hash }
}

/**
 * 为一段元素数组赋予节点身份。即使底层切片重叠，不同实例也代表不同节点。
 */
public class ValueArray <: ValueContainer {
    /**
     * 保留构造时传入的数组。
     * @return 共享的元素数组，可原地修改。
     */
    public let items: Array<Value>

    /**
     * 包装元素存储并建立新的节点身份。
     * @param items 直接持有的数组，不做快照。
     */
    public init(items: Array<Value>) { this.items = items }
}

/**
 * 按键首次插入顺序存储文档成员的可变对象。覆盖保序，删除后重插移到末尾。
 */
public class Map <: ValueContainer {
    private let names = ArrayList<String>()
    private let values = HashMap<String, Value>()

    /**
     * 创建不含成员的对象。
     */
    public init() {}

    /**
     * 统计当前不同键的数量。
     * @return 现有成员数。
     */
    public prop size: Int64 { get() { names.size } }

    /**
     * 按插入顺序取出全部键。
     * @return 独立的键数组快照。
     */
    public prop keys: Array<String> { get() { names.toArray() } }

    /**
     * 直接按插入顺序访问一个键，不复制全部键名。
     * @param index 从零开始的位置，必须小于 size。
     * @return 当前位置的键名。
     * @throws IndexOutOfBoundsException 位置越界。
     */
    public func keyAt(index: Int64): String { names[index] }

    /**
     * 按名称查询成员，区分显式空值与缺键。
     * @param name 要匹配的完整键名。
     * @return 存在时返回 Some 包装的值，包括 Null；缺键时返回 None。
     */
    public func get(name: String): Option<Value> { values.get(name) }

    /**
     * 判断是否存在指定名称的成员。
     * @param name 要匹配的完整键名。
     * @return 键存在即为真，不受成员值影响。
     */
    public func contains(name: String): Bool { values.contains(name) }

    /**
     * 插入新成员或覆盖原位置的值，不复制嵌套容器。
     * @param name 要插入或更新的键。
     * @param value 保存的文档值。
     */
    public func put(name: String, value: Value): Unit {
        if (!values.contains(name)) { names.add(name) }
        values[name] = value
    }

    /**
     * 删除指定成员，保持其他键的相对顺序。
     * @param name 待删除的键名，不存在时不做修改。
     */
    public func remove(name: String): Unit {
        if (!values.contains(name)) { return }
        values.remove(name)
        var index: Int64 = 0
        while (index < names.size) {
            if (names[index] == name) {
                names.remove(at: index)
                break
            }
            index++
        }
    }
}

/**
 * 表示值类型或数值形态不符合所请求的访问方式。
 */
public class TypeError <: Exception {
    /**
     * 说明请求的类型要求。
     * @param message 用于诊断类型不匹配的消息。
     */
    public init(message: String) { super(message) }
}

/**
 * 为文档编解码和精确数字转换指定正数限额。各格式按其契约使用这些上限。
 */
public struct Limits {
    /**
     * 限制容器嵌套层数。
     * @return 最大深度，JSON 根容器算一层，空容器也计入。
     */
    public let maxDepth: Int64
    /**
     * 限制文档内成员与元素总数。
     * @return JSON 全树的对象成员和数组元素合计上限，不含根值。
     */
    public let maxItems: Int64
    /**
     * 限制单个文本值或键的长度。
     * @return 解码后的 UTF-8 字节数上限。
     */
    public let maxTextBytes: Int64

    /**
     * 限制单个数字字面量的长度。
     * @return 包含符号、小数点与指数的字节数上限。
     */
    public let maxNumberBytes: Int64
    /**
     * 限制一次显式大数转换的工作量。
     * @return 用于转换的十进制位数上限。
     */
    public let maxNumericConversionDigits: Int64
    /**
     * 限制一份输入文档的大小。
     * @return 允许读取的文档字节数上限。
     */
    public let maxInputBytes: Int64

    /**
     * 指定各项独立上限，允许恰好达到上限。
     * @param maxDepth 容器最大深度，默认 64 层。
     * @param maxItems 元素和成员总数上限，默认 100000。
     * @param maxTextBytes 单个文本或键的字节上限，默认 1 MiB。
     * @param maxNumberBytes 单个数字的字节上限，默认 1 MiB。
     * @param maxNumericConversionDigits 大数转换位数上限，默认 4096。
     * @param maxInputBytes 文档输入字节上限，默认 Int64.Max。
     * @throws IllegalArgumentException 任一上限不为正数。
     */
    public init(maxDepth!: Int64 = 64, maxItems!: Int64 = 100000, maxTextBytes!: Int64 = 1 << 20,
        maxNumberBytes!: Int64 = 1 << 20, maxNumericConversionDigits!: Int64 = 4096,
        maxInputBytes!: Int64 = Int64.Max) {
        if (maxDepth <= 0 || maxItems <= 0 || maxTextBytes <= 0 || maxNumberBytes <= 0 ||
            maxNumericConversionDigits <= 0 || maxInputBytes <= 0) {
            throw IllegalArgumentException("limits must be positive")
        }
        this.maxDepth = maxDepth
        this.maxItems = maxItems
        this.maxTextBytes = maxTextBytes
        this.maxNumberBytes = maxNumberBytes
        this.maxNumericConversionDigits = maxNumericConversionDigits
        this.maxInputBytes = maxInputBytes
    }
}

/**
 * 文档处理或数值转换超过资源上限时的异常。
 */
public class LimitError <: Exception {
    /**
     * 区分触发的资源限制。
     * @return 限额类别标识，如 number 或 numeric-conversion。
     */
    public let limit: String

    /**
     * 同时记录限额类别和诊断说明。
     * @param limit 被突破的限额标识。
     * @param message 超限原因和上下文。
     */
    public init(limit: String, message: String) {
        super(message)
        this.limit = limit
    }
}

/**
 * 从已绑定的输入解码文档，具体格式定义语法错误。
 */
public interface Decoder {
    /**
     * 按实现绑定的格式解析输入。
     * @return 解码出的文档值。
     */
    func decode(): Value
}

/**
 * 将值渲染成格式文本，缩进和成员顺序由具体实现决定。
 */
public interface Encoder {
    /**
     * 按具体格式生成文档文本。
     * @param value 待渲染的值。
     * @return 编码后的完整字符串。
     */
    func encode(value: Value): String
}

/**
 * 按给定顺序构造新对象。同名键保留首次位置，采用最后的值。
 * @param pairs 键值对序列，嵌套容器不做深复制。
 * @return 包含新有序对象的 Record 分支。
 */
public func recordOf(pairs: Array<(String, Value)>): Value {
    let map = Map()
    for ((name, value) in pairs) { map.put(name, value) }
    Record(map)
}

/**
 * 把字符串作为文本保存，不解析其内容。
 * @param value 原始字符串。
 * @return 包含该字符串的 Text 分支。
 */
public func textOf(value: String): Value { Text(value) }

/**
 * 以有符号整数分支表示数值。
 * @param value 要保存的 Int64 数字。
 * @return 包含该整数的 Integer 分支。
 */
public func integerOf(value: Int64): Value { Integer(value) }

/**
 * 为现有数组建立新的文档节点，不复制数组。
 * @param items 与新节点共享的元素数组。
 * @return 包装新节点的 ArrayValue 分支。
 */
public func arrayOf(items: Array<Value>): Value { ArrayValue(ValueArray(items)) }
