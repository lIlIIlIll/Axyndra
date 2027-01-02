package oros.env

import std.collection.{ArrayList, HashMap}
import std.env.{getHomeDirectory, getVariable, getVariables}

/**
 * 直接查询当前进程的一个变量，不缓存或去除空白，系统读取错误向外传播。
 *
 * @param name 不含 NUL 的变量名。
 * @return 非空变量值；缺失或空串均为 None。
 * @throws IllegalArgumentException 变量名含 NUL。
 */
public func nonEmptyVariable(name: String): ?String {
    match (getVariable(name)) {
        case Some(value) where !value.isEmpty() => Some(value)
        case _ => None
    }
}

/**
 * 仅将单独的 `~` 或 `~/` 中的波浪号展开为当前用户主目录，系统查询错误向外传播。
 *
 * @param text 原始路径拼写，不做规范化或文件检查。
 * @return 主目录与原后缀的拼接结果；不匹配时不查询并原样返回。
 */
public func expandUserHome(text: String): String {
    if (text == "~") { return getHomeDirectory().toString() }
    if (text.size >= 2 && text[0] == 0x7E && text[1] == 0x2F) {
        return getHomeDirectory().toString() + text[1..]
    }
    text
}

/**
 * 环境变量的独立快照，普通查询不访问进程环境。
 */
public class Environment {
    private let values: HashMap<String, String>

    /**
     * 复制全部变量，后续修改原映射不影响快照。
     *
     * @param values 要保留的名称和值，允许空串。
     */
    public init(values: HashMap<String, String>) {
        let snapshot = HashMap<String, String>()
        for ((key, value) in values) { snapshot[key] = value }
        this.values = snapshot
    }

    /**
     * 读取一次当前进程环境，系统读取错误向外传播。
     *
     * @return 与后续进程环境变化隔离的新快照。
     */
    public static func current(): Environment {
        let snapshot = HashMap<String, String>()
        for ((key, value) in getVariables()) { snapshot[key] = value }
        Environment(snapshot)
    }

    /**
     * 构造不读取进程环境的空视图。
     *
     * @return 不含任何变量的新快照。
     */
    public static func empty(): Environment { Environment(HashMap<String, String>()) }

    /**
     * 按名称查询快照，区分缺失和空值。
     *
     * @param name 精确匹配的变量名。
     * @return 已保存的文本，未设置时为 None。
     */
    public func get(name: String): Option<String> { values.get(name) }

    /**
     * 仅当变量缺失时使用备用文本。
     *
     * @param name 要查询的变量名。
     * @param fallback 未设置时返回的文本。
     * @return 快照中的值或备用文本，空值仍返回空串。
     */
    public func getOr(name: String, fallback: String): String {
        match (values.get(name)) {
            case Some(value) => value
            case None => fallback
        }
    }

    /**
     * 检查变量名是否已设置。
     *
     * @param name 要查询的变量名。
     * @return 存在时为 true，包括值为空串的情况。
     */
    public func contains(name: String): Bool { values.contains(name) }

    /**
     * 复制快照后新增或覆盖一个变量，不改变原快照或进程环境。
     *
     * @param name 待设置的变量名。
     * @param value 替换后的文本，可为空。
     * @return 包含新绑定的独立快照。
     */
    public func extended(name: String, value: String): Environment {
        let copy = HashMap<String, String>()
        for ((key, existing) in values) { copy[key] = existing }
        copy[name] = value
        Environment(copy)
    }

    /**
     * 按字符串升序列出变量名。
     *
     * @return 排序后的独立名称数组。
     */
    public func names(): Array<String> {
        let out = ArrayList<String>()
        for ((key, _) in values) { out.add(key) }
        /* Insertion sort: `oros.env` has no Oros production dependency by design. */
        let items = out.toArray()
        for (i in 1..items.size) {
            var j = i
            while (j > 0 && compareStrings(items[j - 1], items[j]) > 0) {
                let held = items[j]
                items[j] = items[j - 1]
                items[j - 1] = held
                j--
            }
        }
        items
    }
}

/**
 * 将程序名和已分词的命令行参数分开保存，不执行 shell 拆词。
 */
public struct Args {
    /**
     * 记录调用时使用的程序名称。
     *
     * @return 独立于参数列表的程序名文本。
     */
    public let program: String
    /**
     * 保存不含程序名的参数序列。
     *
     * @return 共享的参数数组，需要独立副本时调用 toArray。
     */
    public let values: Array<String>

    /**
     * 直接保存程序名和参数数组，不复制数组。
     *
     * @param program 程序名文本。
     * @param values 不包含程序名的参数序列。
     */
    public init(program: String, values: Array<String>) {
        this.program = program
        this.values = values
    }

    /**
     * 将首项分作程序名，其余项作为共享切片。
     *
     * @param argv 包含程序名的原始参数数组。
     * @return 分离后的调用信息，空输入得到空程序名和空参数列表。
     */
    public static func from(argv: Array<String>): Args {
        if (argv.size == 0) { return Args("", Array<String>()) }
        Args(argv[0], argv.slice(1, argv.size - 1))
    }

    /**
     * 统计程序名之后的参数。
     *
     * @return 不含程序名的参数个数。
     */
    public prop size: Int64 { get() { values.size } }

    /**
     * 按下标读取程序名之后的参数。
     *
     * @param index 从零开始的参数下标。
     * @return 该位置的原始参数文本。
     * @throws IndexOutOfBoundsException 下标为负或不小于参数个数。
     */
    public operator func [](index: Int64): String { values[index] }

    /**
     * 复制全部参数，不包含程序名。
     *
     * @return 不再共享原参数存储的新数组。
     */
    public func toArray(): Array<String> { values.clone() }
}

/**
 * 表示指定快照不能提供有效的目录变量。
 */
public class EnvError <: Exception {
    /**
     * 以说明文本构造环境查询异常。
     *
     * @param message 描述缺失变量或空值的诊断信息。
     */
    public init(message: String) { super(message) }
}

/**
 * 从指定快照读取非空目录文本，不回退到进程环境，也不检查文件系统。
 *
 * @param view 提供变量的环境快照。
 * @param name 保存目录文本的变量名。
 * @return 未经规范化的非空原值。
 * @throws EnvError 变量未设置或为空串。
 */
public func directory(view: Environment, name: String): String {
    match (view.get(name)) {
        case Some(value) =>
            if (value.size == 0) { throw EnvError("${name} is empty") }
            value
        case None => throw EnvError("${name} is not set")
    }
}

/* Lexicographic compare as Int64, so callers can sort names deterministically. */
func compareStrings(left: String, right: String): Int64 {
    match (left.compare(right)) {
        case Ordering.LT => -1
        case Ordering.GT => 1
        case Ordering.EQ => 0
    }
}

/**
 * 按冒号拆分搜索路径，忽略所有空项。
 *
 * @param value 完整的搜索路径文本。
 * @return 保留原顺序及重复项的非空路径数组。
 */
public func searchPath(value: String): Array<String> {
    let out = ArrayList<String>()
    var start: Int64 = 0
    for (i in 0..value.size) {
        if (value[i] == 0x3A) {
            if (i > start) { out.add(value[start..i]) }
            start = i + 1
        }
    }
    if (value.size > start) { out.add(value[start..value.size]) }
    out.toArray()
}
