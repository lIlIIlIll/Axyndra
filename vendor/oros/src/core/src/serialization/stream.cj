package oros.serialization

import oros.io.{Reader, Writer}

/**
 * 从调用方持有的字节源解码一份文档，文档边界和语法错误由格式定义。
 */
public interface StreamDecoder {
    /**
     * 从当前位置解码，不接管源。格式可能预读，失败不保证回退。
     * @param from 借用的字节读取端。
     * @return 解码出的格式无关值。
     */
    func decode(from: Reader): Value
}

/**
 * 将一份值文档编码到调用方持有的字节目标。
 */
public interface StreamEncoder {
    /**
     * 按具体格式写入一份文档。写入失败可能留下已接收的前缀。
     * @param value 待编码的值，编码期间不要修改其中的容器。
     * @param to 借用的字节写入端，仍由调用方管理。
     */
    func encode(value: Value, to!: Writer): Unit
}

/**
 * 在应用类型与格式无关的值之间双向转换，独立于文档编解码器。
 */
public interface ValueMapping<T> {
    /**
     * 按应用约定解析输入值，错误由具体映射定义。
     * @param value 待解释的值节点。
     * @return 映射产生的应用对象。
     */
    func fromValue(value: Value): T
    /**
     * 按应用约定构造供编码器使用的值。
     * @param value 需要序列化的应用对象。
     * @return 映射生成的值节点。
     */
    func toValue(value: T): Value
}

/**
 * 先解码一份文档，再执行类型映射。两步的异常原样传播，映射失败不撤销读取。
 * @param from 借用的输入端。
 * @param decoder 定义文档边界和语法的解码器。
 * @param mapping 从文档值构造应用对象的规则。
 * @return 映射产生的应用对象。
 */
public func decodeMapped<T>(from: Reader, decoder: StreamDecoder, mapping: ValueMapping<T>): T {
    mapping.fromValue(decoder.decode(from))
}

/**
 * 先映射应用对象，再编码写入。映射失败不调用编码器；编码错误原样传播，可能已写入前缀。
 * @param value 待序列化的应用对象。
 * @param to 借用的输出端。
 * @param encoder 负责实际格式与写入的编码器。
 * @param mapping 从应用对象构造文档值的规则。
 */
public func encodeMapped<T>(value: T, to!: Writer, encoder!: StreamEncoder, mapping!: ValueMapping<T>): Unit {
    encoder.encode(mapping.toValue(value), to: to)
}

/**
 * 读取缺失的必填字段且没有缺省值时报告的异常。
 */
public class MissingFieldError <: Exception {
    /**
     * 定位缺失的字段。
     * @return 未找到的线上字段名。
     */
    public let name: String

    /**
     * 记录缺失的必填字段。
     * @param name 用于诊断的线上字段名。
     */
    public init(name: String) {
        super("missing required field '${name}'")
        this.name = name
    }
}

/**
 * 为指定线上字段名绑定双向转换规则。只有缺键时才考虑缺省值，显式 Null 仍交给解码函数。
 */
public class Field<T> {
    /**
     * 指定读写共用的键。
     * @return 文档对象中的字段名。
     */
    public let name: String
    private let decode: (Value) -> T
    private let encode: (T) -> Value
    private let defaultValue: Option<() -> T>

    /**
     * 保存字段转换函数，构造时不求缺省值。
     * @param name 对象中使用的键名。
     * @param decode 键存在时将值节点转换成字段值的函数。
     * @param encode 将字段值转换成值节点的函数。
     * @param defaultValue 每次缺键时调用的函数，默认 None 表示必填。
     */
    public init(name: String, decode: (Value) -> T, encode: (T) -> Value, defaultValue!: Option<() -> T> = None) {
        this.name = name
        this.decode = decode
        this.encode = encode
        this.defaultValue = defaultValue
    }

    /**
     * 按名称读取字段并调用解码函数或缺省值函数，回调异常原样传播。
     * @param fields 要查找字段的对象。
     * @return 解码得到的字段值或本次生成的缺省值。
     * @throws MissingFieldError 对象缺键且未提供缺省值函数。
     */
    public func read(fields: Map): T {
        if (let Some(value) <- fields.get(name)) { return decode(value) }
        if (let Some(defaultForMissing) <- defaultValue) { return defaultForMissing() }
        throw MissingFieldError(name)
    }

    /**
     * 先编码再写入同名字段，即使等于缺省值也写入。编码异常原样传播，不执行插入。
     * @param fields 原地更新的对象，覆盖同名字段不改变顺序。
     * @param value 显式提供的字段值。
     */
    public func write(fields: Map, value: T): Unit { fields.put(name, encode(value)) }
}
