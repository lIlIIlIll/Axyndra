/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_algorithms

import oros.json.*

import std.collection.*
import oros.serialization.ExactNumber

// Every format this specification defines (Draft 2020-12 section 7.3).
// Declaring the format-assertion vocabulary with a value of true obliges an
// implementation to provide full validation support for all of them, or to
// refuse the schema (section 7.2.2). This list is the inventory that admission
// checks, not the set of names a particular schema happens to use.
private let JSON_SCHEMA_STANDARD_FORMATS: Array<String> = [
    "date-time", "date", "time", "duration",
    "email", "idn-email",
    "hostname", "idn-hostname",
    "ipv4", "ipv6",
    "uri", "uri-reference", "iri", "iri-reference", "uuid",
    "uri-template",
    "json-pointer", "relative-json-pointer",
    "regex"]
private let SchemaVocabularyBase = "https://json-schema.org/draft/2020-12/vocab/"
private let FormatAssertionVocabulary = SchemaVocabularyBase + "format-assertion"
private let ValidationVocabulary = SchemaVocabularyBase + "validation"
private let OtherSupportedVocabularies: Array<String> = [
    SchemaVocabularyBase + "core", SchemaVocabularyBase + "applicator", SchemaVocabularyBase + "unevaluated",
    SchemaVocabularyBase + "meta-data", SchemaVocabularyBase + "format-annotation", SchemaVocabularyBase + "content"]

/**
 * 一次 JSON Schema 不匹配的诊断，记录实例路径、模式路径、错误码和可读消息。
 *
 * @group 10-application 应用 API
 * @tag schema
 */
public class JsonSchemaViolation {
    /**
     * 未通过验证的实例位置，使用 JSON Pointer，根位置为空字符串。
     *
     * @return 实例侧 JSON Pointer 文本，根位置为空串。
     *
     * @group 10-application 应用 API
     * @tag schema
     */
    public let instancePath: String
    /**
     * 产生诊断的模式位置，根位置为 `#`。
     *
     * @return 模式侧位置文本，根位置为 `#`。
     *
     * @group 10-application 应用 API
     * @tag schema
     */
    public let schemaPath: String
    /**
     * 诊断的机器可读错误码，默认 `schema_validation`。
     *
     * @return 错误码文本，未显式指定时为 `schema_validation`。
     *
     * @group 10-application 应用 API
     * @tag schema
     */
    public let code: String
    /**
     * 解释不匹配原因的消息；应用逻辑应依据错误码和路径。
     *
     * @return 不匹配原因的可读文本，用于诊断展示。
     *
     * @group 10-application 应用 API
     * @tag schema
     */
    public let message: String

    /**
     * 构造一条诊断；路径和错误码按提供的文本保存，不执行模式验证。
     *
     * @param instancePath 实例中的 JSON Pointer。
     * @param schemaPath 对应模式中的位置。
     * @param message 可读的不匹配原因。
     * @param code 机器可读错误码，默认 `schema_validation`。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let violation = JsonSchemaViolation("/age", "#/properties/age/type", "expected integer")
     * println(violation.instancePath)
     * println(violation.code)
     * ```
     * ```output
     * /age
     * schema_validation
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public init(instancePath: String, schemaPath: String, message: String,
        code!: String = "schema_validation") {
        this.instancePath = instancePath
        this.schemaPath = schemaPath
        this.code = code
        this.message = message
    }
}

/**
 * 一次完整 JSON Schema 验证的不可变结果；不匹配保存为诊断，工作预算或读取错误通过异常报告。
 *
 * @group 10-application 应用 API
 * @tag schema
 */
public class JsonSchemaResult {
    private let items: Array<JsonSchemaViolation>

    init(items: Array<JsonSchemaViolation>) { this.items = items }

    /**
     * 判断此次验证是否没有诊断。
     *
     * @return 诊断列表为空时为 `true`。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let result = JsonSchema.parse("{\"type\":\"integer\"}").validate(JsonNode.string("x"))
     * println(result.valid)
     * ```
     * ```output
     * false
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public prop valid: Bool { get() { items.isEmpty() } }
    /**
     * 取得本次验证产生的诊断条目数。
     *
     * @return 诊断列表的长度。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let result = JsonSchema.parse("{\"type\":\"integer\"}").validate(JsonNode.string("x"))
     * println(result.size)
     * ```
     * ```output
     * 1
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public prop size: Int64 { get() { items.size } }
    /**
     * 判断诊断列表是否为空，与 `valid` 相同。
     *
     * @return 没有诊断时为 `true`。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let result = JsonSchema.parse("{\"type\":\"integer\"}").validate(JsonNode.string("x"))
     * println(result.isEmpty())
     * ```
     * ```output
     * false
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func isEmpty(): Bool { items.isEmpty() }
    /**
     * 按诊断产生顺序读取条目。
     *
     * @param index 从 0 开始的诊断下标，必须小于 size。
     * @return 指定位置的不可变诊断。
     * @throws IndexOutOfBoundsException 下标不在有效范围内。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let result = JsonSchema.parse("{\"type\":\"integer\"}").validate(JsonNode.string("x"))
     * println(result[0].code)
     * ```
     * ```output
     * schema_validation
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public operator func [](index: Int64): JsonSchemaViolation { items[index] }

    /**
     * 取得诊断数组副本，修改数组不改变验证结果。
     *
     * @return 保持诊断顺序的数组；诊断条目本身不可变。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let result = JsonSchema.parse("{\"type\":\"integer\"}").validate(JsonNode.string("x"))
     * let violations = result.violations()
     * println(violations.size)
     * println(violations[0].code)
     * ```
     * ```output
     * 1
     * schema_validation
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func violations(): Array<JsonSchemaViolation> {
        let copy = ArrayList<JsonSchemaViolation>(items.size)
        for (item in items) { copy.add(item) }
        copy.toArray()
    }
}

private class JsonSchemaMismatchSignal <: Exception {}

/**
 * 一个命名格式的字符串断言。实例可被多个验证器共享，且可能并发调用；实现须保持不可变或自行同步状态。
 *
 * @group 10-application 应用 API
 * @tag schema
 */
public interface JsonSchemaFormat {
    /**
     * 检验字符串是否满足该格式；Schema Assertion 模式会对字符串实例调用此方法。
     *
     * @param value 待检验的字符串，不包含 JSON 引号。
     * @return 满足该格式时为 `true`。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let formats = JsonSchemaFormatRegistry.withCoreFormats()
     * let format: JsonSchemaFormat = formats.resolve("date").getOrThrow()
     * println(format.validate("2026-10-26"))
     * let config = JsonSchemaConfig(formatMode: JsonSchemaFormatMode.Assertion, formats: formats)
     * println(JsonSchema.parse("{\"format\":\"date\"}", config: config).isValid(JsonNode.string("2026-10-26")))
     * ```
     * ```output
     * true
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    func validate(value: String): Bool
}

/**
 * 将一组相关格式安装到显式注册表的提供者；安装规则和名称冲突处理由实现决定。
 *
 * @group 10-application 应用 API
 * @tag schema
 */
public interface JsonSchemaFormatProvider {
    /**
     * 把提供者支持的格式注册到目标；通过 registry.install 调用时也进入此方法。
     *
     * @param registry 接收格式的注册表，安装过程可以因名称冲突或冻结状态失败。
     *
     * @example 用法（profile: schema-formats） {run}
     * ```cangjie
     * let formats = JsonSchemaFormatRegistry.withCoreFormats()
     * let provider: JsonSchemaFormatProvider = StandardInternationalFormats()
     * provider.installInto(formats)
     * let config = JsonSchemaConfig(formatMode: JsonSchemaFormatMode.Assertion, formats: formats)
     * let schema = JsonSchema.parse("{\"format\":\"idn-hostname\"}", config: config)
     * println(schema.isValid(JsonNode.string("실례.테스트")))
     * ```
     * ```output
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    func installInto(registry: JsonSchemaFormatRegistry): Unit
}

/**
 * Assertion 模式使用的命名格式注册表；构建模式时会复制并冻结表，格式实例本身仍由调用者提供。
 *
 * @group 10-application 应用 API
 * @tag schema
 */
public class JsonSchemaFormatRegistry {
    private let formats = HashMap<String, JsonSchemaFormat>()
    private var frozen: Bool = false

    /**
     * 注册一个格式实例；构建模式后修改原注册表不会改变已构建模式的名称映射。
     *
     * @param name 非空且区分大小写的格式名称。
     * @param format 字符串断言实例，可能被多个验证器共享。
     * @param replace 是否允许替换已注册的同名格式，默认 false。
     * @throws IllegalStateException 注册表已经冻结。
     * @throws IllegalArgumentException 名称为空，或已有同名格式且未允许替换。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let core = JsonSchemaFormatRegistry.withCoreFormats()
     * let formats = JsonSchemaFormatRegistry()
     * formats.register("calendar-day", core.resolve("date").getOrThrow())
     * formats.register("calendar-day", core.resolve("date").getOrThrow(), replace: true)
     * let config = JsonSchemaConfig(formatMode: JsonSchemaFormatMode.Assertion, formats: formats)
     * println(JsonSchema.parse("{\"format\":\"calendar-day\"}", config: config).isValid(JsonNode.string("2026-10-26")))
     * ```
     * ```output
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func register(name: String, format: JsonSchemaFormat, replace!: Bool = false): Unit {
        if (frozen) { throw IllegalStateException("Schema format registry is immutable") }
        if (name.isEmpty()) { throw IllegalArgumentException("Schema format name must not be empty") }
        if (!replace && formats.get(name).isSome()) {
            throw IllegalArgumentException("Schema format ${name} is already registered")
        }
        formats[name] = format
    }

    /**
     * 调用格式提供者，把其支持的格式安装到当前注册表；不提供事务回滚。
     *
     * @param provider 要安装的格式提供者。
     * @throws Exception 提供者报告的注册错误向调用者传播。
     *
     * @example 用法（profile: schema-formats） {run}
     * ```cangjie
     * let formats = JsonSchemaFormatRegistry.withCoreFormats()
     * formats.install(StandardInternationalFormats())
     * let config = JsonSchemaConfig(formatMode: JsonSchemaFormatMode.Assertion, formats: formats)
     * println(JsonSchema.parse("{\"format\":\"idn-hostname\"}", config: config).isValid(JsonNode.string("실례.테스트")))
     * ```
     * ```output
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func install(provider: JsonSchemaFormatProvider): Unit { provider.installInto(this) }

    /**
     * 按名称查找格式断言，不执行格式验证。
     *
     * @param name 区分大小写的格式名称。
     * @return 已注册的格式实例；名称不存在时为 None。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let formats = JsonSchemaFormatRegistry.withCoreFormats()
     * println(formats.resolve("date").getOrThrow().validate("2026-10-26"))
     * println(formats.resolve("not-registered").isNone())
     * ```
     * ```output
     * true
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func resolve(name: String): Option<JsonSchemaFormat> { formats.get(name) }

    /**
     * 创建内置核心格式注册表；不包含依赖 libidn2 的国际化格式。
     *
     * @return 包含 date、time、date-time、duration、email、ipv4、ipv6、uuid、regex、json-pointer 和 relative-json-pointer 的可变注册表。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let formats = JsonSchemaFormatRegistry.withCoreFormats()
     * let config = JsonSchemaConfig(formatMode: JsonSchemaFormatMode.Assertion, formats: formats)
     * let schema = JsonSchema.parse("{\"format\":\"date\"}", config: config)
     * println(schema.isValid(JsonNode.string("2026-10-26")))
     * println(schema.isValid(JsonNode.string("2026-02-30")))
     * ```
     * ```output
     * true
     * false
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public static func withCoreFormats(): JsonSchemaFormatRegistry {
        let registry = JsonSchemaFormatRegistry()
        for (name in ["date", "time", "date-time", "duration", "email", "ipv4", "ipv6", "uuid",
            "regex", "json-pointer", "relative-json-pointer"]) {
            registry.register(name, CoreJsonSchemaFormat(name))
        }
        registry
    }

    func frozenCopy(): JsonSchemaFormatRegistry {
        let copy = JsonSchemaFormatRegistry()
        for ((name, format) in formats) { copy.formats[name] = format }
        copy.frozen = true
        copy
    }
}

/**
 * 模式构建期间使用的资源解析器；可以读取内存、磁盘或应用缓存，oros.json 自身不执行网络 I/O。构建完成后验证器不再持有解析器。
 *
 * @group 10-application 应用 API
 * @tag schema
 */
public interface UriResolver {
    /**
     * 解析绝对或应用定义的模式资源 URI；结果由模式构造器复制。
     *
     * @param uri 不含片段的资源 URI。
     * @return 资源对应的模式树；无法解析时为 None。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let registry = JsonSchemaRegistry()
     * registry.register("https://example.test/count", "{\"type\":\"integer\"}")
     * let resolver: UriResolver = registry
     * println(resolver.resolve("https://example.test/count").isSome())
     * let config = JsonSchemaConfig(resolver: Some(resolver))
     * let schema = JsonSchema.parse("{\"$ref\":\"https://example.test/count\"}", config: config)
     * println(schema.isValid(JsonNode.int64(7)))
     * ```
     * ```output
     * true
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    func resolve(uri: String): Option<JsonNode>
}

/**
 * 内存中的模式资源解析器；注册和读取均深复制，外部修改不会改变已登记的资源。
 *
 * @group 10-application 应用 API
 * @tag schema
 */
public class JsonSchemaRegistry <: UriResolver {
    private let resources = HashMap<String, JsonNode>()

    /**
     * 复制并注册模式树；同一个 URI 再次注册会替换原资源。
     *
     * @param uri 非空且不含 # 的资源 URI。
     * @param schema 要保存的模式树。
     * @throws IllegalArgumentException URI 为空或包含片段标记 #。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let registry = JsonSchemaRegistry()
     * registry.register("https://example.test/allow", JsonNode.boolean(true))
     * registry.register("https://example.test/count", "{\"type\":\"integer\"}")
     * let config = JsonSchemaConfig(resolver: Some<UriResolver>(registry))
     * let schema = JsonSchema.parse("{\"$ref\":\"https://example.test/count\"}", config: config)
     * println(schema.isValid(JsonNode.int64(7)))
     * println(registry.resolve("https://example.test/allow").getOrThrow().asBool())
     * ```
     * ```output
     * true
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func register(uri: String, schema: JsonNode): Unit {
        if (uri.isEmpty() || uri.contains("#")) {
            throw IllegalArgumentException("Schema registry URI must be a non-empty resource URI without a fragment")
        }
        resources[uri] = schema.deepCopy()
    }

    /**
     * 解析 JSON 文本并注册其独立副本；同一个 URI 再次注册会替换原资源。
     *
     * @param uri 非空且不含 # 的资源 URI。
     * @param schemaText 包含模式的完整 JSON 文本。
     * @throws IllegalArgumentException URI 为空或包含片段标记 #。
     * @throws JsonException 文本不是有效 JSON。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let registry = JsonSchemaRegistry()
     * registry.register("https://example.test/allow", JsonNode.boolean(true))
     * registry.register("https://example.test/count", "{\"type\":\"integer\"}")
     * let config = JsonSchemaConfig(resolver: Some<UriResolver>(registry))
     * let schema = JsonSchema.parse("{\"$ref\":\"https://example.test/count\"}", config: config)
     * println(schema.isValid(JsonNode.int64(7)))
     * println(registry.resolve("https://example.test/allow").getOrThrow().asBool())
     * ```
     * ```output
     * true
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func register(uri: String, schemaText: String): Unit { register(uri, JsonNode.parse(schemaText)) }

    /**
     * 复制并返回已登记的资源，调用者可以修改返回树而不影响注册表。
     *
     * @param uri 注册时使用的资源 URI。
     * @return 资源的深副本；没有登记时为 None。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let registry = JsonSchemaRegistry()
     * registry.register("https://example.test/allow", "true")
     * println(registry.resolve("https://example.test/allow").getOrThrow().asBool())
     * println(registry.resolve("https://example.test/missing").isNone())
     * ```
     * ```output
     * true
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func resolve(uri: String): Option<JsonNode> {
        match (resources.get(uri)) {
            case Some(value) => Some(value.deepCopy())
            case None => None<JsonNode>
        }
    }
}

/**
 * JSON Schema 中 format 关键字的求值策略。
 *
 * @group 10-application 应用 API
 * @tag schema
 */
public enum JsonSchemaFormatMode {
    /**
     * 将 format 视为注解，不对实例字符串执行格式断言。
     *
     * @group 10-application 应用 API
     */
    | Annotation
    /**
     * 对已经注册的格式执行断言；未知格式名称仍被忽略。
     *
     * @group 10-application 应用 API
     */
    | Assertion
}

/**
 * 模式构建与验证配置；构建模式时会分离资源和冻结格式名称映射，预算对象本身不可变。
 *
 * @group 10-application 应用 API
 * @tag schema
 */
public class JsonSchemaConfig {
    /**
     * 构建时解析外部模式资源的可选解析器；验证阶段不再调用它。
     *
     * @return 构造时保存的解析器；`None` 表示不解析外部资源。
     *
     * @group 10-application 应用 API
     * @tag schema
     */
    public let resolver: Option<UriResolver>
    /**
     * format 关键字作为注解或断言的求值策略。
     *
     * @return 构造时确定的格式求值策略。
     *
     * @group 10-application 应用 API
     * @tag schema
     */
    public let formatMode: JsonSchemaFormatMode
    /**
     * 可用的格式名称映射；构建模式时快照并冻结，格式实例可能被共享。
     *
     * @return 构造时保存的格式注册表对象；构建模式时会复制其名称映射。
     *
     * @group 10-application 应用 API
     * @tag schema
     */
    public let formats: JsonSchemaFormatRegistry
    /**
     * 模式编译和每次验证的工作预算。
     *
     * @return 构造时保存的预算对象，供模式编译与验证共用。
     *
     * @group 10-application 应用 API
     * @tag schema
     */
    public let limits: JsonSchemaLimits

    /**
     * 创建模式配置；默认把 format 当作注解，并使用内置核心格式和有限预算。
     *
     * @param resolver 外部资源解析器，默认 None。
     * @param formatMode 格式求值模式，默认 Annotation。
     * @param formats 格式名称注册表，默认包含核心格式。
     * @param limits 编译与验证预算，默认 JsonSchemaLimits.defaults。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let config = JsonSchemaConfig(formatMode: JsonSchemaFormatMode.Assertion,
     *     formats: JsonSchemaFormatRegistry.withCoreFormats(), limits: JsonSchemaLimits(maxErrors: 1))
     * let schema = JsonSchema.parse("{\"format\":\"date\"}", config: config)
     * println(schema.isValid(JsonNode.string("2026-10-26")))
     * ```
     * ```output
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public init(resolver!: Option<UriResolver> = None<UriResolver>,
        formatMode!: JsonSchemaFormatMode = JsonSchemaFormatMode.Annotation,
        formats!: JsonSchemaFormatRegistry = JsonSchemaFormatRegistry.withCoreFormats(),
        limits!: JsonSchemaLimits = JsonSchemaLimits.defaults) {
        this.resolver = resolver
        this.formatMode = formatMode
        this.formats = formats
        this.limits = limits
    }

    /**
     * 默认注解模式配置，使用已冻结的核心格式注册表和默认工作预算。
     *
     * @group 10-application 应用 API
     * @tag schema
     */
    public static let defaults = JsonSchemaConfig(
        formats: JsonSchemaFormatRegistry.withCoreFormats().frozenCopy())
}

/**
 * JSON Schema Draft 2020-12 的已编译快照；构建时复制模式、解析外部资源并编译正则，验证期间不再调用资源解析器。
 *
 * @group 10-application 应用 API
 * @tag schema
 */
public class JsonSchema {
    private let documentValue: JsonNode
    private let compiledResources: HashMap<String, JsonSchemaResource>
    private let compiledRegexes: HashMap<String, LinearRegex>
    /**
     * 模式使用的方言 URI；当前构造入口接受 Draft 2020-12 的标准 URI 及其 # 形式。
     *
     * @return 规范化保存的方言 URI 文本。
     *
     * @group 10-application 应用 API
     * @tag schema
     */
    public let draft: String
    /**
     * 构建后的配置快照；解析器引用已清除，格式名称映射已冻结，保留格式模式和预算。
     *
     * @return 该模式使用的配置快照对象。
     *
     * @group 10-application 应用 API
     * @tag schema
     */
    public let config: JsonSchemaConfig
    let resourcesWithoutValidation: ArrayList<JsonNode>
    // Resources whose own metaschema declares the format-assertion vocabulary,
    // keyed by the compiled resource node that declared it. Validation reads
    // this from the resource stack, so an asserting root cannot switch a
    // referenced stock-dialect resource into assertion mode (or the reverse).
    let assertingResources: ArrayList<JsonNode>

    /**
     * 返回原始模式的独立副本，修改返回树不会影响已编译模式。
     *
     * @return 可变且与编译快照分离的模式树。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let schema = JsonSchema.parse("{\"type\":\"integer\"}")
     * let copy = schema.document
     * copy.asObject().put("type", JsonNode.string("string"))
     * println(schema.document["type"].asString())
     * println(schema.isValid(JsonNode.int64(7)))
     * ```
     * ```output
     * integer
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public prop document: JsonNode {
        get() { documentValue.deepCopy() }
    }

    /**
     * 复制并编译模式及可达外部资源，创建可复用的验证快照。
     *
     * @param document 布尔模式或模式对象的只读视图。
     * @param draft 方言 URI，默认 Draft 2020-12。
     * @param config 资源解析器、格式模式、格式注册表及工作预算。
     * @throws JsonException 方言不受支持、模式关键字或正则无效、资源读取失败或超过编译预算。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let schema = JsonSchema(JsonNode.parse("{\"type\":\"integer\"}"))
     * println(schema.isValid(JsonNode.int64(7)))
     * println(schema.isValid(JsonNode.string("7")))
     * ```
     * ```output
     * true
     * false
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public init(document: JsonValueView, draft!: String = "https://json-schema.org/draft/2020-12/schema",
        config!: JsonSchemaConfig = JsonSchemaConfig.defaults) {
        if (draft != "https://json-schema.org/draft/2020-12/schema" &&
            draft != "https://json-schema.org/draft/2020-12/schema#") {
            throw JsonException("Unsupported JSON Schema dialect ${draft}",
                code: "unsupported_schema_dialect")
        }
        let frozenDocument = document.materialize()
        // Shape checks run before resource resolution, regex compilation and
        // dialect inspection so a malformed keyword is reported once, with its
        // schema path, instead of surfacing later during instance validation.
        validateJsonSchemaDocument(frozenDocument, "#")
        let externalRoots = ArrayList<(String, JsonNode)>()
        let resources = compileJsonSchemaResourceGraph(frozenDocument,
            config.resolver, config.limits, externalRoots)
        let regexes = compileJsonSchemaRegexes(frozenDocument, externalRoots, config.limits)
        this.documentValue = frozenDocument
        this.compiledResources = resources
        this.compiledRegexes = regexes
        this.draft = draft
        // Validation retains no resolver reference. All external resources are
        // detached above, so later registry mutation or I/O cannot affect it.
        let formats = config.formats.frozenCopy()
        this.config = JsonSchemaConfig(resolver: None<UriResolver>, formatMode: config.formatMode,
            formats: formats, limits: config.limits)
        let withoutValidation = ArrayList<JsonNode>()
        let asserting = ArrayList<JsonNode>()
        let dialects = JsonSchemaDialectAdmission(resources, formats, asserting, withoutValidation)
        dialects.visitRoot(frozenDocument, "", requireKnownDialect: true)
        for ((uri, resource) in externalRoots) {
            dialects.visitRoot(resource, uri)
        }
        this.resourcesWithoutValidation = withoutValidation
        this.assertingResources = asserting
    }

    /**
     * 解析 JSON 文本并编译模式快照。
     *
     * @param text 包含布尔模式或模式对象的完整 JSON 文本。
     * @param config 构建与验证配置，默认使用注解模式和有限预算。
     * @return 与输入资源分离的已编译模式。
     * @throws JsonException JSON、模式、方言或正则无效，或超过编译预算。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let schema = JsonSchema.parse("{\"minimum\":3}")
     * println(schema.isValid(JsonNode.int64(7)))
     * println(schema.isValid(JsonNode.int64(2)))
     * ```
     * ```output
     * true
     * false
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public static func parse(text: String, config!: JsonSchemaConfig = JsonSchemaConfig.defaults): JsonSchema {
        JsonSchema(JsonNode.parse(text), config: config)
    }

    /**
     * 从只读值视图复制并编译模式，不保留该视图的存储依赖。
     *
     * @param value 布尔模式或模式对象的视图。
     * @param config 构建与验证配置。
     * @return 与原始值分离的已编译模式。
     * @throws JsonException 模式、方言或正则无效，或超过编译预算。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let schema = JsonSchema.fromValue(JsonNode.parse("{\"type\":\"integer\"}"))
     * println(schema.isValid(JsonNode.int64(7)))
     * ```
     * ```output
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public static func fromValue(value: JsonValueView,
        config!: JsonSchemaConfig = JsonSchemaConfig.defaults): JsonSchema {
        JsonSchema(value, config: config)
    }

    /**
     * 创建共享当前模式快照的可复用验证器；每次验证使用独立计数器。
     *
     * @return 引用此编译快照的验证器。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let validator = JsonSchema.parse("{\"type\":\"integer\"}").validator()
     * println(validator.isValid(JsonNode.int64(7)))
     * println(validator.isValid(JsonNode.string("x")))
     * ```
     * ```output
     * true
     * false
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func validator(): JsonSchemaValidator {
        JsonSchemaValidator(this)
    }

    /**
     * 执行完整验证并收集诊断；普通不匹配记录在结果中。
     *
     * @param instance 要验证的只读实例视图。
     * @return 不可变验证结果；没有诊断表示通过。
     * @throws JsonException 验证或正则工作量超过预算，或读取实例视图失败；预算错误码为 work_limit_exceeded。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let schema = JsonSchema.parse("{\"type\":\"integer\"}")
     * let root = JsonNode.int64(7)
     * let document = Json.parseDocument("7")
     * println(schema.validate(root).valid)
     * println(schema.validate(document).valid)
     * ```
     * ```output
     * true
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func validate(instance: JsonValueView): JsonSchemaResult {
        validator().validate(instance)
    }

    /**
     * 执行完整验证并收集诊断；普通不匹配记录在结果中。
     *
     * @param document 提供待验证根视图的托管文档。
     * @return 不可变验证结果；没有诊断表示通过。
     * @throws JsonException 验证或正则工作量超过预算，或读取实例视图失败；预算错误码为 work_limit_exceeded。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let schema = JsonSchema.parse("{\"type\":\"integer\"}")
     * let root = JsonNode.int64(7)
     * let document = Json.parseDocument("7")
     * println(schema.validate(root).valid)
     * println(schema.validate(document).valid)
     * ```
     * ```output
     * true
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func validate(document: JsonDocument): JsonSchemaResult {
        validator().validate(document.root())
    }

    /**
     * 验证并在确认首个不匹配后停止；不会收集完整诊断列表。
     *
     * @param instance 要验证的只读实例视图。
     * @return 实例满足模式时为 true，不匹配时为 false。
     * @throws JsonException 验证或正则工作量超过预算，或读取实例视图失败；预算错误码为 work_limit_exceeded。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let schema = JsonSchema.parse("{\"type\":\"integer\"}")
     * let root = JsonNode.int64(7)
     * let document = Json.parseDocument("7")
     * println(schema.isValid(root))
     * println(schema.isValid(document))
     * ```
     * ```output
     * true
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func isValid(instance: JsonValueView): Bool { validator().isValid(instance) }

    /**
     * 验证并在确认首个不匹配后停止；不会收集完整诊断列表。
     *
     * @param document 提供待验证根视图的托管文档。
     * @return 实例满足模式时为 true，不匹配时为 false。
     * @throws JsonException 验证或正则工作量超过预算，或读取实例视图失败；预算错误码为 work_limit_exceeded。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let schema = JsonSchema.parse("{\"type\":\"integer\"}")
     * let root = JsonNode.int64(7)
     * let document = Json.parseDocument("7")
     * println(schema.isValid(root))
     * println(schema.isValid(document))
     * ```
     * ```output
     * true
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func isValid(document: JsonDocument): Bool { validator().isValid(document.root()) }

    func internalDocument(): JsonNode { documentValue }

    func compiledResource(uri: String): Option<JsonSchemaResource> {
        compiledResources.get(uri)
    }

    func compiledRegex(pattern: String): Option<LinearRegex> { compiledRegexes.get(pattern) }
}

private struct SchemaReferenceLocation {
    let jsonPath: String
    private let parentPath: String
    let keyword: String

    init(jsonPath: String, schemaPath: String, keyword: String) {
        this.jsonPath = jsonPath
        this.parentPath = schemaPath
        this.keyword = keyword
    }

    func keywordPath(): String { appendSchemaPath(parentPath, keyword) }
}

private struct SchemaRefVisit {
    let target: JsonSchemaResolvedRef
    let jsonPath: String
    let scopeSize: Int64

    init(target: JsonSchemaResolvedRef, jsonPath: String, scopeSize: Int64) {
        this.target = target
        this.jsonPath = jsonPath
        this.scopeSize = scopeSize
    }
}

private class ValidationContext {
    let baseUriStack = ArrayList<String>()
    let resourceStack = ArrayList<JsonNode>()
    private let resourceUris = HashSet<String>()
    private let grewDynamicScope = ArrayList<Bool>()

    prop dynamicScopeSize: Int64 { get() { resourceUris.size } }
    var evaluationCount: Int64 = 0
    var refResolutionCount: Int64 = 0
    var validationDepth: Int64 = 0
    var stopAtFirst: Bool = false
    var probeDepth: Int64 = 0
    let regexBudget: LinearRegexBudget
    // Only successful static pointers in the entry resource, never instance results.
    let rootPointers = HashMap<String, JsonSchemaResolvedRef>()

    init(limits: JsonSchemaLimits) {
        this.regexBudget = LinearRegexBudget(limits.maxRegexSteps, "JSON Schema regex steps")
    }

    func enterObjectScope(keywords: SchemaKeywords): Bool {
        if (let Some(idValue) <- keywords.get("$id")) {
            let resource = resourceStack[resourceStack.size - 1]
            // Entry points and resolved references already hold their resource's effective base.
            if (refEq(keywords.source, resource)) { return false }
            let base = baseUriStack[baseUriStack.size - 1]
            let id = idValue.asString()
            pushScope(resolveJsonSchemaUri(base, id), if (startsJsonSchemaResource(id)) { keywords.source } else { resource })
            return true
        }
        false
    }

    // An identical top frame cannot introduce a new dynamic anchor. The reference
    // visit and its budget charge still occur, even when no scope push is needed.
    func enterReferenceScope(target: JsonSchemaResolvedRef): Bool {
        let top = resourceStack.size - 1
        if (refEq(target.resource, resourceStack[top]) && target.baseUri == baseUriStack[top]) { return false }
        pushScope(target.baseUri, target.resource)
        true
    }

    func pushScope(base: String, resource: JsonNode): Unit {
        baseUriStack.add(base)
        resourceStack.add(resource)
        let uri = stripJsonSchemaFragment(base)
        let newResource = !resourceUris.contains(uri)
        if (newResource) { resourceUris.add(uri) }
        grewDynamicScope.add(newResource)
    }

    func popScope(): Unit {
        resourceStack.remove(at: resourceStack.size - 1)
        let base = baseUriStack.remove(at: baseUriStack.size - 1)
        if (grewDynamicScope.remove(at: grewDynamicScope.size - 1)) {
            resourceUris.remove(stripJsonSchemaFragment(base))
        }
    }
}

/**
 * 可复用的 JSON Schema 验证器；每次调用创建独立的验证上下文，已编译模式和格式实例可以共享。
 *
 * @group 10-application 应用 API
 * @tag schema
 */
public class JsonSchemaValidator {
    private let schema: JsonSchema

    /**
     * 以已编译模式创建验证器；不重新解析或编译模式。
     *
     * @param schema 要复用的模式快照。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let schema = JsonSchema.parse("{\"type\":\"integer\"}")
     * let validator = JsonSchemaValidator(schema)
     * println(validator.isValid(JsonNode.int64(7)))
     * ```
     * ```output
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public init(schema: JsonSchema) {
        this.schema = schema
    }

    /**
     * 完整验证实例并返回诊断；工作预算每次调用重新计数。
     *
     * @param instance 待验证的只读值视图。
     * @return 不可变诊断集合，没有诊断表示通过。
     * @throws JsonException 验证或正则工作量超过预算，或读取实例视图失败；预算错误码为 work_limit_exceeded。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let validator = JsonSchema.parse("{\"type\":\"integer\"}").validator()
     * let root = JsonNode.int64(7)
     * let document = Json.parseDocument("7")
     * println(validator.validate(root).valid)
     * println(validator.validate(document).valid)
     * ```
     * ```output
     * true
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func validate(instance: JsonValueView): JsonSchemaResult {
        JsonSchemaResult(runValidation(instance, false).toArray())
    }

    private func runValidation(instance: JsonValueView, firstOnly: Bool): ArrayList<JsonSchemaViolation> {
        let context = ValidationContext(schema.config.limits)
        let errors = ArrayList<JsonSchemaViolation>()
        context.stopAtFirst = firstOnly
        let document = schema.internalDocument()
        context.pushScope(jsonSchemaResourceBase(document, ""), document)
        try {
            validateSchemaValue(context, document, instance, "", "#", errors, ArrayList<SchemaRefVisit>())
        } finally {
            context.popScope()
        }
        errors
    }

    /**
     * 在首个不匹配处停止验证，避免构造完整诊断集合。
     *
     * @param instance 待验证的只读值视图。
     * @return 满足模式时为 true，不匹配时为 false。
     * @throws JsonException 验证或正则工作量超过预算，或读取实例视图失败；预算错误码为 work_limit_exceeded。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let validator = JsonSchema.parse("{\"type\":\"integer\"}").validator()
     * let root = JsonNode.int64(7)
     * let document = Json.parseDocument("7")
     * println(validator.isValid(root))
     * println(validator.isValid(document))
     * ```
     * ```output
     * true
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func isValid(instance: JsonValueView): Bool {
        try {
            let _ = runValidation(instance, true)
            true
        } catch (_: JsonSchemaMismatchSignal) {
            false
        }
    }

    /**
     * 完整验证实例并返回诊断；工作预算每次调用重新计数。
     *
     * @param document 提供待验证根视图的托管文档。
     * @return 不可变诊断集合，没有诊断表示通过。
     * @throws JsonException 验证或正则工作量超过预算，或读取实例视图失败；预算错误码为 work_limit_exceeded。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let validator = JsonSchema.parse("{\"type\":\"integer\"}").validator()
     * let root = JsonNode.int64(7)
     * let document = Json.parseDocument("7")
     * println(validator.validate(root).valid)
     * println(validator.validate(document).valid)
     * ```
     * ```output
     * true
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func validate(document: JsonDocument): JsonSchemaResult {
        validate(document.root())
    }

    /**
     * 在首个不匹配处停止验证，避免构造完整诊断集合。
     *
     * @param document 提供待验证根视图的托管文档。
     * @return 满足模式时为 true，不匹配时为 false。
     * @throws JsonException 验证或正则工作量超过预算，或读取实例视图失败；预算错误码为 work_limit_exceeded。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let validator = JsonSchema.parse("{\"type\":\"integer\"}").validator()
     * let root = JsonNode.int64(7)
     * let document = Json.parseDocument("7")
     * println(validator.isValid(root))
     * println(validator.isValid(document))
     * ```
     * ```output
     * true
     * true
     * ```
     * @group 10-application 应用 API
     * @tag schema
     */
    public func isValid(document: JsonDocument): Bool { isValid(document.root()) }
    private func validateSchemaValue(context: ValidationContext,
        schemaValue: JsonNode,
        instance: JsonValueView,
        jsonPath: String,
        schemaPath: String,
        errors: ArrayList<JsonSchemaViolation>,
        refStack: ArrayList<SchemaRefVisit>
    ): Unit {
        consumeEvaluation(context)
        enforceWorkLimit(context.validationDepth, schema.config.limits.maxDepth, "schema depth")
        context.validationDepth++
        try {
            match (schemaValue.kind()) {
                case JsonKind.Boolean =>
                    if (!schemaValue.asBool()) {
                        addError(context, errors, jsonPath, schemaPath, "boolean schema false rejects every value")
                    }
                    return
                case JsonKind.Object =>
                    validateObjectSchema(context, schemaValue.asObject(), instance, jsonPath, schemaPath, errors, refStack)
                case _ =>
                    addError(context, errors, jsonPath, schemaPath, "schema must be a boolean or object")
            }
        } finally {
            context.validationDepth--
        }
    }

    private func validateObjectSchema(context: ValidationContext,
        objectSchema: JsonObject,
        instance: JsonValueView,
        jsonPath: String,
        schemaPath: String,
        errors: ArrayList<JsonSchemaViolation>,
        refStack: ArrayList<SchemaRefVisit>
    ): Unit {
        let keywords = SchemaKeywords(objectSchema)
        // A sole type assertion cannot change scope or have sibling keywords.
        if (objectSchema.size() == 1 && let Some(typeSchema) <- keywords.get("type") &&
            resourceUsesValidation(context)) {
            validateType(context, typeSchema, instance, jsonPath, schemaPath, errors)
            return
        }
        let scoped = context.enterObjectScope(keywords)
        try {
            validateReferenceKeywords(context, keywords, instance, jsonPath, schemaPath, errors, refStack)
            validateValueKeywords(context, keywords, instance, jsonPath, schemaPath, errors)
            match (keywords.get("format")) {
                case Some(value) => validateFormat(context, value.asString(), instance, jsonPath,
                    appendSchemaPath(schemaPath, "format"), errors)
                case None => ()
            }
            validateObjectKeywords(context, keywords, instance, jsonPath, schemaPath, errors, refStack)
            validateArrayKeywords(context, keywords, instance, jsonPath, schemaPath, errors, refStack)
            validateApplicatorKeywords(context, keywords, instance, jsonPath, schemaPath, errors, refStack)
        } finally {
            if (scoped) { context.popScope() }
        }
    }

    private func validateReferenceKeywords(context: ValidationContext, objectSchema: SchemaKeywords,
        instance: JsonValueView, jsonPath: String, schemaPath: String,
        errors: ArrayList<JsonSchemaViolation>, refStack: ArrayList<SchemaRefVisit>): Unit {
        if (let Some(value) <- objectSchema.get("$ref")) {
            validateReference(context, value.asString(), instance, SchemaReferenceLocation(jsonPath, schemaPath, "$ref"),
                errors, refStack)
        }
        if (let Some(value) <- objectSchema.get("$dynamicRef")) {
            validateReference(context, value.asString(), instance,
                SchemaReferenceLocation(jsonPath, schemaPath, "$dynamicRef"), errors, refStack)
        }
    }

    private func validateReference(context: ValidationContext, text: String, instance: JsonValueView,
        location: SchemaReferenceLocation, errors: ArrayList<JsonSchemaViolation>,
        refStack: ArrayList<SchemaRefVisit>): Unit {
        let dynamic = location.keyword == "$dynamicRef"
        let absolute = resolveJsonSchemaUri(context.baseUriStack[context.baseUriStack.size - 1], text)
        if (!dynamic && (absolute == "https://json-schema.org/draft/2020-12/schema" ||
            absolute == "https://json-schema.org/draft/2020-12/schema#")) {
            // Preserve closed or failed backend reads instead of treating them as a schema mismatch.
            let detached = instance.materialize()
            try { validateJsonSchemaDocument(detached, "#") }
            catch (error: JsonException) {
                addError(context, errors, location.jsonPath, location.keywordPath(), error.message)
            }
            return
        }
        let resolved = resolveReference(context, absolute, dynamic: dynamic)
        match (resolved) {
            case Some(target) =>
                let scoped = context.enterReferenceScope(target)
                try {
                    let scopeSize = context.dynamicScopeSize
                    if (hasActiveReference(refStack, target, location.jsonPath, scopeSize)) {
                        if (!dynamic) {
                            addError(context, errors, location.jsonPath, location.keywordPath(), "cyclic $ref ${text}")
                        }
                        return
                    }
                    refStack.add(SchemaRefVisit(target, location.jsonPath, scopeSize))
                    try {
                        validateSchemaValue(context, target.value, instance, location.jsonPath, target.schemaPath,
                            errors, refStack)
                    } finally {
                        refStack.remove(at: refStack.size - 1)
                    }
                } finally {
                    if (scoped) { context.popScope() }
                }
            case None =>
                let description = if (dynamic) { "unresolved $dynamicRef" }
                    else if (text.startsWith("#")) { "unresolved local $ref" } else { "unresolved $ref" }
                addError(context, errors, location.jsonPath, location.keywordPath(), "${description} ${text}")
        }
    }

    private func validateValueKeywords(context: ValidationContext, objectSchema: SchemaKeywords,
        instance: JsonValueView, jsonPath: String, schemaPath: String,
        errors: ArrayList<JsonSchemaViolation>): Unit {
        if (!resourceUsesValidation(context)) { return }
        match (objectSchema.get("type")) {
            case Some(typeSchema) => validateType(context, typeSchema, instance, jsonPath, schemaPath, errors)
            case None => ()
        }

        match (objectSchema.get("enum")) {
            case Some(enumSchema) => validateEnum(context, enumSchema, instance, jsonPath, appendSchemaPath(schemaPath, "enum"), errors)
            case None => ()
        }

        match (objectSchema.get("const")) {
            case Some(constSchema) =>
                if (!nodesEquivalent(context, constSchema, instance)) {
                    addError(context, errors, jsonPath, appendSchemaPath(schemaPath, "const"), "value must equal const")
                }
            case None => ()
        }

        match (objectSchema.get("minimum")) {
            case Some(minimumSchema) => validateNumericLimit(context, minimumSchema, instance, jsonPath, appendSchemaPath(schemaPath, "minimum"), true, errors)
            case None => ()
        }
        match (objectSchema.get("maximum")) {
            case Some(maximumSchema) => validateNumericLimit(context, maximumSchema, instance, jsonPath, appendSchemaPath(schemaPath, "maximum"), false, errors)
            case None => ()
        }
        validateExtendedNumericKeywords(context, objectSchema, instance, jsonPath, schemaPath, errors)

        validateStringKeywords(context, objectSchema, instance, jsonPath, schemaPath, errors)
    }

    private func validateApplicatorKeywords(context: ValidationContext, objectSchema: SchemaKeywords,
        instance: JsonValueView, jsonPath: String, schemaPath: String,
        errors: ArrayList<JsonSchemaViolation>, refStack: ArrayList<SchemaRefVisit>): Unit {
        match (objectSchema.get("allOf")) {
            case Some(combinatorSchema) => validateAllOf(context, combinatorSchema, instance, jsonPath, appendSchemaPath(schemaPath, "allOf"), errors, refStack)
            case None => ()
        }

        match (objectSchema.get("anyOf")) {
            case Some(combinatorSchema) => validateAnyOf(context, combinatorSchema, instance, jsonPath, appendSchemaPath(schemaPath, "anyOf"), errors, refStack)
            case None => ()
        }

        match (objectSchema.get("oneOf")) {
            case Some(combinatorSchema) => validateOneOf(context, combinatorSchema, instance, jsonPath, appendSchemaPath(schemaPath, "oneOf"), errors, refStack)
            case None => ()
        }

        match (objectSchema.get("not")) {
            case Some(notSchema) => validateNot(context, notSchema, instance, jsonPath, appendSchemaPath(schemaPath, "not"), errors, refStack)
            case None => ()
        }

        match (objectSchema.get("if")) {
            case Some(ifSchema) =>
                let conditionMatches = probeSchemaValue(context, ifSchema, instance, jsonPath,
                    appendSchemaPath(schemaPath, "if"), refStack)
                let branch = if (conditionMatches) { "then" } else { "else" }
                match (objectSchema.get(branch)) {
                    case Some(branchSchema) => validateSchemaValue(context, branchSchema, instance, jsonPath,
                        appendSchemaPath(schemaPath, branch), errors, refStack)
                    case None => ()
                }
            case None => ()
        }
    }

    private func validateExtendedNumericKeywords(context: ValidationContext, objectSchema: SchemaKeywords,
        instance: JsonValueView,
        jsonPath: String, schemaPath: String, errors: ArrayList<JsonSchemaViolation>): Unit {
        // A schema without these keywords must not even look at the instance
        // number, let alone convert it; `{}` validates any admitted view.
        if (objectSchema.get("exclusiveMinimum").isNone() &&
            objectSchema.get("exclusiveMaximum").isNone() &&
            objectSchema.get("multipleOf").isNone()) { return }
        match (jsonExactNumber(instance)) {
            case Some(number) =>
                match (objectSchema.get("exclusiveMinimum")) {
                    case Some(limitValue) =>
                        let limit = requireSchemaNumber(limitValue, appendSchemaPath(schemaPath, "exclusiveMinimum"))
                        if (number.compare(limit) != Ordering.GT) { addError(context, errors, jsonPath,
                            appendSchemaPath(schemaPath, "exclusiveMinimum"), "number must be > ${limit.numberText}") }
                    case None => ()
                }
                match (objectSchema.get("exclusiveMaximum")) {
                    case Some(limitValue) =>
                        let limit = requireSchemaNumber(limitValue, appendSchemaPath(schemaPath, "exclusiveMaximum"))
                        if (number.compare(limit) != Ordering.LT) { addError(context, errors, jsonPath,
                            appendSchemaPath(schemaPath, "exclusiveMaximum"), "number must be < ${limit.numberText}") }
                    case None => ()
                }
                match (objectSchema.get("multipleOf")) {
                    case Some(divisorValue) =>
                        let divisor = requireSchemaNumber(divisorValue, appendSchemaPath(schemaPath, "multipleOf"))
                        if (!number.isMultipleOf(divisor)) { addError(context, errors, jsonPath,
                            appendSchemaPath(schemaPath, "multipleOf"), "number must be a multiple of ${divisor.numberText}") }
                    case None => ()
                }
            case None => ()
        }
    }

    private func validateStringKeywords(context: ValidationContext, objectSchema: SchemaKeywords, instance: JsonValueView,
        jsonPath: String, schemaPath: String, errors: ArrayList<JsonSchemaViolation>): Unit {
        if (instance.kind() != JsonKind.String) { return }
        let minimum = objectSchema.get("minLength")
        let maximum = objectSchema.get("maxLength")
        let pattern = objectSchema.get("pattern")
        if (minimum.isNone() && maximum.isNone() && pattern.isNone()) { return }
        let text = instance.asString()
        if (minimum.isSome() || maximum.isSome()) {
            let lower = match (minimum) {
                case Some(node) => requireSchemaNonNegativeInt(node, appendSchemaPath(schemaPath, "minLength"))
                case None => 0
            }
            let upper = match (maximum) {
                case Some(node) => requireSchemaNonNegativeInt(node, appendSchemaPath(schemaPath, "maxLength"))
                case None => Int64.Max
            }
            let count = boundedScalarCount(text, lower, upper)
            if (count < lower) {
                addError(context, errors, jsonPath, appendSchemaPath(schemaPath, "minLength"),
                    "string length must be >= ${lower}")
            }
            if (count > upper) {
                addError(context, errors, jsonPath, appendSchemaPath(schemaPath, "maxLength"),
                    "string length must be <= ${upper}")
            }
        }
        if (let Some(node) <- pattern && !regexFind(context, node.asString(), text)) {
            addError(context, errors, jsonPath, appendSchemaPath(schemaPath, "pattern"),
                "string must match pattern ${node.asString()}")
        }
    }

    private func schemaObjectContains(value: JsonValueView, name: String): Bool {
        value.member(name).isSome()
    }

    private func validateObjectKeywords(context: ValidationContext, objectSchema: SchemaKeywords, instance: JsonValueView,
        jsonPath: String, schemaPath: String, errors: ArrayList<JsonSchemaViolation>,
        refStack: ArrayList<SchemaRefVisit>): Unit {
        if (resourceUsesValidation(context)) {
            match (objectSchema.get("required")) {
                case Some(value) => validateRequired(context, value, instance, jsonPath,
                    appendSchemaPath(schemaPath, "required"), errors)
                case None => ()
            }
        }

        let named = match (objectSchema.get("properties")) {
            case Some(propertiesSchema) => validateProperties(context, propertiesSchema, instance, jsonPath,
                appendSchemaPath(schemaPath, "properties"), errors, refStack)
            case None => 0
        }

        if (instance.kind() != JsonKind.Object) { return }
        let objectValue = instance
        if (resourceUsesValidation(context)) {
            validateObjectSizeKeyword(context, objectSchema, objectValue, jsonPath, schemaPath, "minProperties", true,
                errors)
            validateObjectSizeKeyword(context, objectSchema, objectValue, jsonPath, schemaPath, "maxProperties", false,
                errors)
        }
        let matched = validatePatternProperties(context, objectSchema, objectValue, jsonPath, schemaPath, errors, refStack)
        validatePropertyNames(context, objectSchema, objectValue, jsonPath, schemaPath, errors, refStack)
        validatePropertyDependencies(context, objectSchema, objectValue, jsonPath, schemaPath, errors, refStack)
        // Distinct declared names cover the entire DOM object. Keep the regular
        // traversal for other views and for unevaluatedProperties annotations.
        if (let value: JsonObject <- objectValue && named == value.size() &&
            objectSchema.get("additionalProperties").isSome()) { return }
        validateRemainingProperties(context, objectSchema, objectValue, jsonPath, schemaPath, errors, refStack, matched)
    }

    private func validatePatternProperties(context: ValidationContext, objectSchema: SchemaKeywords,
        objectValue: JsonValueView, jsonPath: String, schemaPath: String, errors: ArrayList<JsonSchemaViolation>,
        refStack: ArrayList<SchemaRefVisit>): Option<HashSet<String>> {
        let patterns = match (objectSchema.get("patternProperties")) {
            case Some(value) => value.asObject()
            case None => return None
        }
        // Only additionalProperties needs the union of pattern hits. Annotation
        // collection for unevaluatedProperties has its own conditional traversal.
        let matched = if (objectSchema.get("additionalProperties").isSome()) {
            Some(HashSet<String>())
        } else { None<HashSet<String>> }
        for (patternIndex in 0..patterns.size()) {
            let pattern = patterns.nameAt(patternIndex)
            let childSchema = patterns.valueAt(patternIndex)
            for (memberIndex in 0..objectValue.size()) {
                let name = objectValue.memberName(memberIndex)
                let child = objectValue.memberValue(memberIndex)
                if (regexFind(context, pattern, name)) {
                    if (let Some(names) <- matched) { names.add(name) }
                    validateSchemaValue(context, childSchema, child, appendJsonPath(jsonPath, name),
                        appendSchemaPath(appendSchemaPath(schemaPath, "patternProperties"), pattern), errors, refStack)
                }
            }
        }
        matched
    }

    private func validatePropertyNames(context: ValidationContext, objectSchema: SchemaKeywords, objectValue: JsonValueView,
        jsonPath: String, schemaPath: String, errors: ArrayList<JsonSchemaViolation>,
        refStack: ArrayList<SchemaRefVisit>): Unit {
        match (objectSchema.get("propertyNames")) {
            case Some(nameSchema) => for (index in 0..objectValue.size()) {
                        let name = objectValue.memberName(index)
                        validateSchemaValue(context, nameSchema, JsonNode.string(name), appendJsonPath(jsonPath, name),
                            appendSchemaPath(schemaPath, "propertyNames"), errors, refStack)
                    }
            case None => ()
        }
    }

    private func validatePropertyDependencies(context: ValidationContext, objectSchema: SchemaKeywords,
        objectValue: JsonValueView,
        jsonPath: String, schemaPath: String, errors: ArrayList<JsonSchemaViolation>,
        refStack: ArrayList<SchemaRefVisit>): Unit {
        if (resourceUsesValidation(context)) {
            validateDependentRequired(context, objectSchema, objectValue, jsonPath, schemaPath, errors)
        }
        match (objectSchema.get("dependentSchemas")) {
            case Some(value) =>
                let dependencies = value.asObject()
                for (index in 0..dependencies.size()) {
                    let trigger = dependencies.nameAt(index)
                    let childSchema = dependencies.valueAt(index)
                        if (schemaObjectContains(objectValue, trigger)) { validateSchemaValue(context, childSchema, objectValue, jsonPath,
                            appendSchemaPath(appendSchemaPath(schemaPath, "dependentSchemas"), trigger), errors, refStack) }
                }
            case None => ()
        }
    }

    private func validateDependentRequired(context: ValidationContext, objectSchema: SchemaKeywords,
        instance: JsonValueView, jsonPath: String, schemaPath: String, errors: ArrayList<JsonSchemaViolation>): Unit {
        if (let Some(value) <- objectSchema.get("dependentRequired")) {
            let dependencies = value.asObject()
            for (index in 0..dependencies.size()) {
                let trigger = dependencies.nameAt(index)
                if (!schemaObjectContains(instance, trigger)) { continue }
                let names = dependencies.valueAt(index).asArray()
                for (nameIndex in 0..names.size()) {
                    let required = names[nameIndex].asString()
                    if (!schemaObjectContains(instance, required)) {
                        addError(context, errors, jsonPath,
                            appendSchemaPath(appendSchemaPath(schemaPath, "dependentRequired"), trigger),
                            "property ${trigger} requires property ${required}")
                    }
                }
            }
        }
    }

    private func validateRemainingProperties(context: ValidationContext, objectSchema: SchemaKeywords,
        objectValue: JsonValueView, jsonPath: String, schemaPath: String, errors: ArrayList<JsonSchemaViolation>,
        refStack: ArrayList<SchemaRefVisit>, matched: Option<HashSet<String>>): Unit {
        if (let Some(childSchema) <- objectSchema.get("additionalProperties")) {
            // The frozen properties map already indexes every explicitly covered name.
            let properties = match (objectSchema.get("properties")) {
                case Some(value) => Some(value.asObject())
                case None => None<JsonObject>
            }
            for (index in 0..objectValue.size()) {
                let name = objectValue.memberName(index)
                let child = objectValue.memberValue(index)
                if (let Some(named) <- properties && named.contains(name)) { continue }
                if (let Some(names) <- matched && names.contains(name)) { continue }
                validateSchemaValue(context, childSchema, child, appendJsonPath(jsonPath, name),
                    appendSchemaPath(schemaPath, "additionalProperties"), errors, refStack)
            }
        } else if (let Some(childSchema) <- objectSchema.get("unevaluatedProperties")) {
            let evaluated = collectEvaluatedProperties(context, objectSchema.source, objectValue, jsonPath, refStack, true)
            for (index in 0..objectValue.size()) {
                let name = objectValue.memberName(index)
                let child = objectValue.memberValue(index)
                if (evaluated.contains(name)) { continue }
                validateSchemaValue(context, childSchema, child, appendJsonPath(jsonPath, name),
                    appendSchemaPath(schemaPath, "unevaluatedProperties"), errors, refStack)
            }
        }
    }

    private func schemaValueIsValid(context: ValidationContext, value: JsonNode, instance: JsonValueView,
        jsonPath: String, refStack: ArrayList<SchemaRefVisit>): Bool {
        probeSchemaValue(context, value, instance, jsonPath, "#", refStack)
    }

    private func probeSchemaValue(context: ValidationContext, value: JsonNode, instance: JsonValueView,
        jsonPath: String, schemaPath: String, refStack: ArrayList<SchemaRefVisit>): Bool {
        let nested = ArrayList<JsonSchemaViolation>()
        context.probeDepth++
        try {
            validateSchemaValue(context, value, instance, jsonPath, schemaPath, nested, refStack)
            nested.isEmpty()
        } finally {
            context.probeDepth--
        }
    }

    private func addEvaluatedPropertiesFromSchema(context: ValidationContext, result: HashSet<String>, value: JsonNode,
        instance: JsonValueView, jsonPath: String, refStack: ArrayList<SchemaRefVisit>): Unit {
        if (let objectSchema: JsonObject <- value) {
            let scoped = context.enterObjectScope(SchemaKeywords(objectSchema))
            try {
                for (name in collectEvaluatedProperties(context, objectSchema, instance, jsonPath, refStack, false)) {
                    result.add(name)
                }
            } finally {
                if (scoped) { context.popScope() }
            }
        }
    }

    private func collectEvaluatedProperties(context: ValidationContext, objectSchema: JsonObject, instance: JsonValueView,
        jsonPath: String, refStack: ArrayList<SchemaRefVisit>, ignoreOwnUnevaluated: Bool): HashSet<String> {
        let result = HashSet<String>()
        match (objectSchema.get("properties")) {
            case Some(value) =>
                let properties = value.asObject()
                for (index in 0..properties.size()) {
                    let name = properties.nameAt(index)
                    if (schemaObjectContains(instance, name)) { result.add(name) }
                }
            case None => ()
        }
        match (objectSchema.get("patternProperties")) {
            case Some(value) =>
                let patterns = value.asObject()
                for (patternIndex in 0..patterns.size()) {
                    let pattern = patterns.nameAt(patternIndex)
                    for (index in 0..instance.size()) {
                        let name = instance.memberName(index)
                        if (regexFind(context, pattern, name)) { result.add(name) }
                    }
                }
            case None => ()
        }
        match (objectSchema.get("additionalProperties")) {
            case Some(value) => for (index in 0..instance.size()) {
                let name = instance.memberName(index)
                let child = instance.memberValue(index)
                if (!result.contains(name) &&
                    schemaValueIsValid(context, value, child, appendJsonPath(jsonPath, name), refStack)) {
                    result.add(name)
                }
            }
            case None => ()
        }
        match (objectSchema.get("dependentSchemas")) {
            case Some(value) =>
                let dependencies = value.asObject()
                for (index in 0..dependencies.size()) {
                    let trigger = dependencies.nameAt(index)
                    let childSchema = dependencies.valueAt(index)
                if (schemaObjectContains(instance, trigger) &&
                    schemaValueIsValid(context, childSchema, instance, jsonPath, refStack)) {
                    addEvaluatedPropertiesFromSchema(context, result, childSchema, instance, jsonPath, refStack)
                }
            }
            case None => ()
        }
        for (keyword in ["allOf", "anyOf", "oneOf"]) {
            match (objectSchema.get(keyword)) {
                case Some(value) => for (index in 0..value.asArray().size()) {
                    let childSchema = value.asArray()[index]
                    if (schemaValueIsValid(context, childSchema, instance, jsonPath, refStack)) {
                        addEvaluatedPropertiesFromSchema(context, result, childSchema, instance, jsonPath, refStack)
                    }
                }
                case None => ()
            }
        }
        match (objectSchema.get("if")) {
            case Some(condition) =>
                let conditionMatches = schemaValueIsValid(context, condition, instance, jsonPath, refStack)
                if (conditionMatches) {
                    addEvaluatedPropertiesFromSchema(context, result, condition, instance, jsonPath, refStack)
                }
                let branch = if (conditionMatches) { "then" } else { "else" }
                match (objectSchema.get(branch)) {
                    case Some(value) => if (schemaValueIsValid(context, value, instance, jsonPath, refStack)) {
                        addEvaluatedPropertiesFromSchema(context, result, value, instance, jsonPath, refStack)
                    }
                    case None => ()
                }
            case None => ()
        }
        visitAnnotationReferences(context, objectSchema, instance, jsonPath, refStack, {
            value => addEvaluatedPropertiesFromSchema(context, result, value, instance, jsonPath, refStack)
        })
        if (!ignoreOwnUnevaluated) {
            match (objectSchema.get("unevaluatedProperties")) {
                case Some(value) => for (index in 0..instance.size()) {
                    let name = instance.memberName(index)
                    let child = instance.memberValue(index)
                    if (!result.contains(name) &&
                        schemaValueIsValid(context, value, child, appendJsonPath(jsonPath, name), refStack)) {
                        result.add(name)
                    }
                }
                case None => ()
            }
        }
        result
    }

    private func validateObjectSizeKeyword(context: ValidationContext, objectSchema: SchemaKeywords, instance: JsonValueView,
        jsonPath: String, schemaPath: String, keyword: String, minimum: Bool,
        errors: ArrayList<JsonSchemaViolation>): Unit {
        match (objectSchema.get(keyword)) {
            case Some(value) =>
                let limit = requireSchemaNonNegativeInt(value, appendSchemaPath(schemaPath, keyword))
                if ((minimum && instance.size() < limit) || (!minimum && instance.size() > limit)) {
                    addError(context, errors, jsonPath, appendSchemaPath(schemaPath, keyword),
                        "object property count must be ${if (minimum) { ">=" } else { "<=" }} ${limit}")
                }
            case None => ()
        }
    }

    private func validateArrayKeywords(context: ValidationContext, objectSchema: SchemaKeywords, instance: JsonValueView,
        jsonPath: String, schemaPath: String, errors: ArrayList<JsonSchemaViolation>,
        refStack: ArrayList<SchemaRefVisit>): Unit {
        if (objectSchema.get("prefixItems").isNone()) {
            match (objectSchema.get("items")) {
                case Some(itemsSchema) => validateItems(context, itemsSchema, instance, jsonPath, appendSchemaPath(schemaPath, "items"), errors, refStack)
                case None => ()
            }
        }

        if (instance.kind() == JsonKind.Array) {
                let arrayValue = instance
                if (resourceUsesValidation(context)) {
                    validateArraySizeKeyword(context, objectSchema, arrayValue, jsonPath, schemaPath, "minItems", true,
                        errors)
                    validateArraySizeKeyword(context, objectSchema, arrayValue, jsonPath, schemaPath, "maxItems", false,
                        errors)
                    if (hasDuplicateItems(context, objectSchema, arrayValue)) {
                        addError(context, errors, jsonPath, appendSchemaPath(schemaPath, "uniqueItems"),
                            "array items must be unique")
                        return
                    }
                }
                var prefixCount: Int64 = 0
                match (objectSchema.get("prefixItems")) {
                    case Some(value) =>
                        let schemas = value.asArray(); prefixCount = schemas.size()
                        let limit = if (arrayValue.size() < schemas.size()) { arrayValue.size() } else { schemas.size() }
                        for (index in 0..limit) { validateSchemaValue(context, schemas[index], arrayValue.element(index).getOrThrow(),
                            appendJsonPath(jsonPath, index.toString()),
                            appendSchemaPath(appendSchemaPath(schemaPath, "prefixItems"), index.toString()),
                            errors, refStack) }
                    case None => ()
                }
                match (objectSchema.get("items")) {
                    case Some(itemSchema) => if (objectSchema.get("prefixItems").isSome()) {
                        for (index in prefixCount..arrayValue.size()) { validateSchemaValue(context, itemSchema,
                            arrayValue.element(index).getOrThrow(),
                            appendJsonPath(jsonPath, index.toString()),
                            appendSchemaPath(schemaPath, "items"), errors, refStack) }
                    }
                    case None => ()
                }
                if (objectSchema.get("items").isNone()) {
                    match (objectSchema.get("unevaluatedItems")) {
                        case Some(childSchema) =>
                            let evaluated = collectEvaluatedItems(context, objectSchema.source, arrayValue, jsonPath, refStack,
                                true)
                            for (index in 0..arrayValue.size()) {
                                if (!evaluated.contains(index)) { validateSchemaValue(context, childSchema,
                                    arrayValue.element(index).getOrThrow(),
                                    appendJsonPath(jsonPath, index.toString()),
                                    appendSchemaPath(schemaPath, "unevaluatedItems"),
                                    errors, refStack) }
                            }
                        case None => ()
                    }
                }
                match (objectSchema.get("contains")) {
                    case Some(containsSchema) =>
                        var count: Int64 = 0
                        for (index in 0..arrayValue.size()) {
                            if (probeSchemaValue(context, containsSchema, arrayValue.element(index).getOrThrow(),
                                appendJsonPath(jsonPath, index.toString()),
                                appendSchemaPath(schemaPath, "contains"), refStack)) { count++ }
                        }
                        let (minimum, maximum) = containsBounds(context, objectSchema, schemaPath)
                        if (count < minimum || (maximum.isSome() && count > maximum.getOrThrow())) {
                            addError(context, errors, jsonPath, appendSchemaPath(schemaPath, "contains"),
                                "array contains match count ${count} is outside configured bounds")
                        }
                    case None => ()
                }
        }
    }

    private func hasDuplicateItems(context: ValidationContext, objectSchema: SchemaKeywords, array: JsonValueView): Bool {
        if (let Some(unique) <- objectSchema.get("uniqueItems") && unique.asBool()) {
            for (i in 0..array.size()) {
                for (j in i + 1..array.size()) {
                    consumeEvaluation(context)
                    if (nodesEquivalent(context, array.element(i).getOrThrow(), array.element(j).getOrThrow(),
                        childDepth: 1)) { return true }
                }
            }
        }
        false
    }

    private func containsBounds(context: ValidationContext, objectSchema: SchemaKeywords,
        schemaPath: String): (Int64, Option<Int64>) {
        if (!resourceUsesValidation(context)) { return (1, None<Int64>) }
        let minimum = match (objectSchema.get("minContains")) {
            case Some(value) => requireSchemaNonNegativeInt(value, appendSchemaPath(schemaPath, "minContains"))
            case None => 1
        }
        let maximum = match (objectSchema.get("maxContains")) {
            case Some(value) => Some(requireSchemaNonNegativeInt(value, appendSchemaPath(schemaPath, "maxContains")))
            case None => None<Int64>
        }
        (minimum, maximum)
    }

    private func addEvaluatedItemsFromSchema(context: ValidationContext, result: HashSet<Int64>, value: JsonNode,
        instance: JsonValueView, jsonPath: String, refStack: ArrayList<SchemaRefVisit>): Unit {
        if (let objectSchema: JsonObject <- value) {
            let scoped = context.enterObjectScope(SchemaKeywords(objectSchema))
            try {
                for (index in collectEvaluatedItems(context, objectSchema, instance, jsonPath, refStack, false)) {
                    result.add(index)
                }
            } finally {
                if (scoped) { context.popScope() }
            }
        }
    }

    private func collectEvaluatedItems(context: ValidationContext, objectSchema: JsonObject, instance: JsonValueView,
        jsonPath: String, refStack: ArrayList<SchemaRefVisit>, ignoreOwnUnevaluated: Bool): HashSet<Int64> {
        let result = HashSet<Int64>()
        var prefixCount: Int64 = 0
        match (objectSchema.get("prefixItems")) {
            case Some(value) =>
                prefixCount = value.asArray().size()
                let limit = if (prefixCount < instance.size()) { prefixCount } else { instance.size() }
                for (index in 0..limit) { result.add(index) }
            case None => ()
        }
        match (objectSchema.get("items")) {
            case Some(_) => for (index in prefixCount..instance.size()) { result.add(index) }
            case None => ()
        }
        match (objectSchema.get("contains")) {
            case Some(value) => for (index in 0..instance.size()) {
                if (schemaValueIsValid(context, value, instance.element(index).getOrThrow(),
                    appendJsonPath(jsonPath, index.toString()), refStack)) { result.add(index) }
            }
            case None => ()
        }
        for (keyword in ["allOf", "anyOf", "oneOf"]) {
            match (objectSchema.get(keyword)) {
                case Some(value) => for (index in 0..value.asArray().size()) {
                    let childSchema = value.asArray()[index]
                    if (schemaValueIsValid(context, childSchema, instance, jsonPath, refStack)) {
                        addEvaluatedItemsFromSchema(context, result, childSchema, instance, jsonPath, refStack)
                    }
                }
                case None => ()
            }
        }
        match (objectSchema.get("if")) {
            case Some(condition) =>
                let conditionMatches = schemaValueIsValid(context, condition, instance, jsonPath, refStack)
                if (conditionMatches) {
                    addEvaluatedItemsFromSchema(context, result, condition, instance, jsonPath, refStack)
                }
                let branch = if (conditionMatches) { "then" } else { "else" }
                match (objectSchema.get(branch)) {
                    case Some(value) => if (schemaValueIsValid(context, value, instance, jsonPath, refStack)) {
                        addEvaluatedItemsFromSchema(context, result, value, instance, jsonPath, refStack)
                    }
                    case None => ()
                }
            case None => ()
        }
        visitAnnotationReferences(context, objectSchema, instance, jsonPath, refStack, {
            value => addEvaluatedItemsFromSchema(context, result, value, instance, jsonPath, refStack)
        })
        if (!ignoreOwnUnevaluated) {
            match (objectSchema.get("unevaluatedItems")) {
                case Some(value) => for (index in 0..instance.size()) {
                    if (!result.contains(index) && schemaValueIsValid(context, value,
                        instance.element(index).getOrThrow(), appendJsonPath(jsonPath, index.toString()), refStack)) {
                        result.add(index)
                    }
                }
                case None => ()
            }
        }
        result
    }

    private func visitAnnotationReferences(context: ValidationContext, objectSchema: JsonObject, instance: JsonValueView,
        jsonPath: String, refStack: ArrayList<SchemaRefVisit>, collect: (JsonNode) -> Unit): Unit {
        for (keyword in ["$ref", "$dynamicRef"]) {
            if (let Some(value) <- objectSchema.get(keyword)) {
                let base = context.baseUriStack[context.baseUriStack.size - 1]
                let absolute = resolveJsonSchemaUri(base, value.asString())
                let resolved = resolveReference(context, absolute, dynamic: keyword == "$dynamicRef")
                if (let Some(target) <- resolved) {
                    collectReferenceAnnotations(context, target, instance, jsonPath, refStack, collect)
                }
            }
        }
    }

    private func collectReferenceAnnotations(context: ValidationContext, target: JsonSchemaResolvedRef,
        instance: JsonValueView, jsonPath: String, refStack: ArrayList<SchemaRefVisit>, collect: (JsonNode) -> Unit): Unit {
        let scoped = context.enterReferenceScope(target)
        try {
            let scopeSize = context.dynamicScopeSize
            if (hasActiveReference(refStack, target, jsonPath, scopeSize)) { return }
            refStack.add(SchemaRefVisit(target, jsonPath, scopeSize))
            try {
                if (schemaValueIsValid(context, target.value, instance, jsonPath, refStack)) { collect(target.value) }
            } finally {
                refStack.remove(at: refStack.size - 1)
            }
        } finally {
            if (scoped) { context.popScope() }
        }
    }

    private func resourceUsesValidation(context: ValidationContext): Bool {
        if (schema.resourcesWithoutValidation.isEmpty()) { return true }
        let resource = context.resourceStack[context.resourceStack.size - 1]
        for (disabled in schema.resourcesWithoutValidation) {
            if (refEq(disabled, resource)) { return false }
        }
        true
    }

    private func validateArraySizeKeyword(context: ValidationContext, objectSchema: SchemaKeywords, instance: JsonValueView,
        jsonPath: String, schemaPath: String, keyword: String, minimum: Bool,
        errors: ArrayList<JsonSchemaViolation>): Unit {
        match (objectSchema.get(keyword)) {
            case Some(value) =>
                let limit = requireSchemaNonNegativeInt(value, appendSchemaPath(schemaPath, keyword))
                if ((minimum && instance.size() < limit) || (!minimum && instance.size() > limit)) {
                    addError(context, errors, jsonPath, appendSchemaPath(schemaPath, keyword),
                        "array length must be ${if (minimum) { ">=" } else { "<=" }} ${limit}")
                }
            case None => ()
        }
    }

    private func resolveReference(context: ValidationContext, absolute: String,
        dynamic!: Bool): Option<JsonSchemaResolvedRef> {
        context.refResolutionCount++
        enforceWorkLimit(context.refResolutionCount, schema.config.limits.maxRefResolutions, "reference resolutions")
        // Only the entry resource has a fixed identity here. Nested and dynamic
        // references must continue to resolve against the current scope.
        let resource = context.resourceStack[context.resourceStack.size - 1]
        if (dynamic || absolute.size > 4096 || !refEq(resource, schema.internalDocument())) {
            return resolveUncached(context, absolute, dynamic)
        }
        let base = stripJsonSchemaFragment(context.baseUriStack[context.baseUriStack.size - 1])
        if (!absolute.startsWith(base + "#/")) { return resolveUncached(context, absolute, false) }
        if (let Some(hit) <- context.rootPointers.get(absolute)) { return Some(hit) }
        let resolved = resolveUncached(context, absolute, false)
        // At most 256 successful targets and 1 MiB of URI keys per validation.
        if (context.rootPointers.size < 256 && let Some(target) <- resolved) {
            context.rootPointers[absolute] = target
        }
        resolved
    }

    private func resolveUncached(context: ValidationContext, absolute: String,
        dynamic: Bool): Option<JsonSchemaResolvedRef> {
        let (resourceUri, fragment) = if (let Some(index) <- absolute.indexOf("#")) {
            let decoded = try { decodeJsonUriFragment(absolute[index + 1..absolute.size], absolute) }
                catch (_: JsonException) { return None<JsonSchemaResolvedRef> }
            (absolute[0..index], decoded)
        } else {
            (absolute, "")
        }
        let resolved = resolveStaticReference(context, resourceUri, fragment, absolute)
        if (!dynamic || fragment.isEmpty() || fragment.startsWith("/")) { return resolved }
        if (let Some(target) <- resolved && jsonSchemaNodeHasDynamicAnchor(target.value, fragment)) {
            return Some(resolveDynamicAnchor(context, fragment) ?? target)
        }
        resolved
    }

    private func resolveStaticReference(context: ValidationContext, resourceUri: String, fragment: String,
        absolute: String): Option<JsonSchemaResolvedRef> {
        let base = context.baseUriStack[context.baseUriStack.size - 1]
        let currentBase = stripJsonSchemaFragment(base)
        if (resourceUri == currentBase || (resourceUri.isEmpty() && currentBase.isEmpty())) {
            let resource = context.resourceStack[context.resourceStack.size - 1]
            return resolveSchemaFragment(resource, currentBase, fragment, absolute)
        }
        let currentResource = context.resourceStack[context.resourceStack.size - 1]
        match (findJsonSchemaResource(currentResource, currentBase, resourceUri, baseIsResolved: true)) {
            case Some(found) => return resolveSchemaFragment(found.resource, found.baseUri, fragment, absolute)
            case None => ()
        }
        match (findJsonSchemaResource(schema.internalDocument(), "", resourceUri)) {
            case Some(found) => return resolveSchemaFragment(found.resource, found.baseUri, fragment, absolute)
            case None => ()
        }
        match (schema.compiledResource(resourceUri)) {
            case Some(found) => resolveSchemaFragment(found.resource, found.baseUri, fragment, absolute)
            case None => None<JsonSchemaResolvedRef>
        }
    }

    private func resolveDynamicAnchor(context: ValidationContext, anchor: String): Option<JsonSchemaResolvedRef> {
        let visited = HashSet<String>()
        for (index in 0..context.resourceStack.size) {
            let resource = context.resourceStack[index]
            let base = stripJsonSchemaFragment(context.baseUriStack[index])
            if (visited.contains(base)) { continue }
            visited.add(base)
            match (findJsonSchemaDynamicAnchor(resource, anchor, base)) {
                case Some(found) => return Some(found)
                case None => ()
            }
        }
        None<JsonSchemaResolvedRef>
    }

    // Assertion scope is a property of the resource being evaluated, not of the
    // entry-point schema. A referenced resource that uses the stock dialect
    // keeps annotation semantics even under an asserting root.
    private func resourceAssertsFormat(context: ValidationContext): Bool {
        let resource = context.resourceStack[context.resourceStack.size - 1]
        for (asserting in schema.assertingResources) {
            if (refEq(asserting, resource)) { return true }
        }
        false
    }

    private func validateFormat(context: ValidationContext, format: String, instance: JsonValueView, jsonPath: String,
        schemaPath: String, errors: ArrayList<JsonSchemaViolation>): Unit {
        // Stock annotation semantics stay in force unless the metaschema of the
        // resource currently being evaluated declares the format-assertion
        // vocabulary; that explicit opt-in is the only way a default-annotation
        // caller gets assertions. Reading it per resource keeps a root from
        // changing how a referenced stock-dialect resource treats `format`.
        if (let Annotation <- schema.config.formatMode) {
            if (!resourceAssertsFormat(context)) { return }
        }
        if (instance.kind() == JsonKind.String) {
                match (schema.config.formats.resolve(format)) {
                    case Some(assertion: CoreJsonSchemaFormat) =>
                        if (!assertion.validateWithBudget(instance.asString(), context.regexBudget)) {
                            addError(context, errors, jsonPath, schemaPath, "string does not satisfy format ${format}")
                        }
                    case Some(assertion) => if (!assertion.validate(instance.asString())) {
                        addError(context, errors, jsonPath, schemaPath, "string does not satisfy format ${format}")
                    }
                    case None => ()
                }
        }
    }

    private func regexFind(context: ValidationContext, pattern: String, value: String): Bool {
        match (schema.compiledRegex(pattern)) {
            case Some(regex) => regex.find(value, context.regexBudget)
            case None => throw JsonException("Schema regex was not compiled: ${pattern}",
                code: "invalid_regex")
        }
    }

    private func validateType(context: ValidationContext,
        typeSchema: JsonNode,
        instance: JsonValueView,
        jsonPath: String,
        schemaPath: String,
        errors: ArrayList<JsonSchemaViolation>
    ): Unit {
        match (typeSchema.kind()) {
            case JsonKind.String =>
                let typeName = typeSchema.asString()
                if (!jsonSchemaMatchesType(instance, typeName)) {
                    addError(context, errors, jsonPath, appendSchemaPath(schemaPath, "type"),
                        "expected type ${typeName}, got ${jsonSchemaInstanceType(instance)}")
                }
            case JsonKind.Array =>
                let typeNames = typeSchema.asArray()
                var matched = false
                let expected = ArrayList<String>()
                for (index in 0..typeNames.size()) {
                    let name = typeNames[index].asString()
                    expected.add(name)
                    if (jsonSchemaMatchesType(instance, name)) {
                        matched = true
                    }
                }
                if (!matched) {
                    addError(context, errors, jsonPath, appendSchemaPath(schemaPath, "type"),
                        "expected one of ${joinStrings(expected, ", ")}, got ${jsonSchemaInstanceType(instance)}")
                }
            case _ => throw JsonException("${schemaPath}/type: type must be a string or string array")
        }
    }

    private func validateEnum(context: ValidationContext,
        enumSchema: JsonNode,
        instance: JsonValueView,
        jsonPath: String,
        schemaPath: String,
        errors: ArrayList<JsonSchemaViolation>
    ): Unit {
        let values = enumSchema.asArray()
        for (index in 0..values.size()) {
            if (nodesEquivalent(context, values[index], instance)) {
                return
            }
        }
        addError(context, errors, jsonPath, schemaPath, "value must match one enum entry")
    }

    private func validateNumericLimit(context: ValidationContext,
        limitSchema: JsonNode,
        instance: JsonValueView,
        jsonPath: String,
        schemaPath: String,
        minimum: Bool,
        errors: ArrayList<JsonSchemaViolation>
    ): Unit {
        match (jsonExactNumber(instance)) {
            case Some(instanceNumber) =>
                let limit = requireSchemaNumber(limitSchema, schemaPath)
                let order = instanceNumber.compare(limit)
                if (minimum && order == Ordering.LT) {
                    addError(context, errors, jsonPath, schemaPath, "number must be >= ${limit.numberText}")
                }
                if (!minimum && order == Ordering.GT) {
                    addError(context, errors, jsonPath, schemaPath, "number must be <= ${limit.numberText}")
                }
            case None => ()
        }
    }

    private func validateRequired(context: ValidationContext,
        requiredSchema: JsonNode,
        instance: JsonValueView,
        jsonPath: String,
        schemaPath: String,
        errors: ArrayList<JsonSchemaViolation>
    ): Unit {
        if (instance.kind() == JsonKind.Object) {
                let required = requiredSchema.asArray()
                for (index in 0..required.size()) {
                    let field = required[index].asString()
                    if (instance.member(field).isNone()) {
                        addError(context, errors, jsonPath, appendSchemaPath(schemaPath, index.toString()), "missing required property ${field}")
                    }
                }
        }
    }

    private func validateProperties(context: ValidationContext,
        propertiesSchema: JsonNode,
        instance: JsonValueView,
        jsonPath: String,
        schemaPath: String,
        errors: ArrayList<JsonSchemaViolation>,
        refStack: ArrayList<SchemaRefVisit>
    ): Int64 {
        let properties = propertiesSchema.asObject()
        if (instance.kind() != JsonKind.Object) { return 0 }
        var named: Int64 = 0
        for (index in 0..properties.size()) {
            let field = properties.nameAt(index)
            if (let Some(child) <- instance.member(field)) {
                named++
                // nameAt yielded this key from the same frozen schema map.
                let rule = properties.get(field).getOrThrow()
                validateSchemaValue(context, rule, child, appendJsonPath(jsonPath, field),
                    appendSchemaPath(schemaPath, field), errors, refStack)
            }
        }
        named
    }

    private func validateItems(context: ValidationContext,
        itemsSchema: JsonNode,
        instance: JsonValueView,
        jsonPath: String,
        schemaPath: String,
        errors: ArrayList<JsonSchemaViolation>,
        refStack: ArrayList<SchemaRefVisit>
    ): Unit {
        if (instance.kind() == JsonKind.Array) {
                for (index in 0..instance.size()) {
                    validateSchemaValue(context, itemsSchema, instance.element(index).getOrThrow(),
                        appendJsonPath(jsonPath, index.toString()), schemaPath, errors, refStack)
                }
        }
    }

    private func validateAllOf(context: ValidationContext,
        combinatorSchema: JsonNode,
        instance: JsonValueView,
        jsonPath: String,
        schemaPath: String,
        errors: ArrayList<JsonSchemaViolation>,
        refStack: ArrayList<SchemaRefVisit>
    ): Unit {
        let schemas = combinatorSchema.asArray()
        for (index in 0..schemas.size()) {
            validateSchemaValue(context, schemas[index], instance, jsonPath, appendSchemaPath(schemaPath, index.toString()), errors, refStack)
        }
    }

    private func validateAnyOf(context: ValidationContext,
        combinatorSchema: JsonNode,
        instance: JsonValueView,
        jsonPath: String,
        schemaPath: String,
        errors: ArrayList<JsonSchemaViolation>,
        refStack: ArrayList<SchemaRefVisit>
    ): Unit {
        let schemas = combinatorSchema.asArray()
        for (index in 0..schemas.size()) {
            if (probeSchemaValue(context, schemas[index], instance, jsonPath,
                appendSchemaPath(schemaPath, index.toString()), refStack)) {
                return
            }
        }
        addError(context, errors, jsonPath, schemaPath, "value must match at least one anyOf schema")
    }

    private func validateOneOf(context: ValidationContext,
        combinatorSchema: JsonNode,
        instance: JsonValueView,
        jsonPath: String,
        schemaPath: String,
        errors: ArrayList<JsonSchemaViolation>,
        refStack: ArrayList<SchemaRefVisit>
    ): Unit {
        let schemas = combinatorSchema.asArray()
        var matches = 0
        for (index in 0..schemas.size()) {
            if (probeSchemaValue(context, schemas[index], instance, jsonPath,
                appendSchemaPath(schemaPath, index.toString()), refStack)) {
                matches++
            }
        }
        if (matches != 1) {
            addError(context, errors, jsonPath, schemaPath, "value must match exactly one oneOf schema, matched ${matches}")
        }
    }

    private func validateNot(context: ValidationContext,
        notSchema: JsonNode,
        instance: JsonValueView,
        jsonPath: String,
        schemaPath: String,
        errors: ArrayList<JsonSchemaViolation>,
        refStack: ArrayList<SchemaRefVisit>
    ): Unit {
        if (probeSchemaValue(context, notSchema, instance, jsonPath, schemaPath, refStack)) {
            addError(context, errors, jsonPath, schemaPath, "value must not match this schema")
        }
    }

    private func consumeEvaluation(context: ValidationContext): Unit {
        context.evaluationCount++
        enforceWorkLimit(context.evaluationCount, schema.config.limits.maxEvaluations, "schema evaluations")
    }

    // Structural equality is charged through the same evaluation counter the
    // caller already uses to bound schema work; compared nodes are real work.
    private func nodesEquivalent(context: ValidationContext, left: JsonValueView,
        right: JsonValueView, childDepth!: Int64 = 0): Bool {
        // Comparison depth continues from the validation path already walked,
        // so a nested `const` cannot consume a fresh depth allowance per level.
        let work = JsonValueComparisonWork(maxDepth: schema.config.limits.maxDepth,
            baseDepth: context.validationDepth - 1 + childDepth, charge: { => consumeEvaluation(context) })
        jsonNodesEquivalent(left, right, work)
    }

    private func addError(context: ValidationContext, errors: ArrayList<JsonSchemaViolation>, jsonPath: String,
        schemaPath: String, message: String, code!: String = "schema_validation"): Unit {
        if (context.stopAtFirst && context.probeDepth == 0) { throw JsonSchemaMismatchSignal() }
        enforceWorkLimit(errors.size + 1, schema.config.limits.maxErrors, "schema errors")
        errors.add(JsonSchemaViolation(jsonPath, schemaPath, message, code: code))
    }
}

// Draft 2020-12 §7.2.2: an incomplete registry cannot implement the
// vocabulary. It must refuse `true`; `false` can proceed without assertion
// (Core §8.1.2). With a complete registry the marker does not change behavior.
private class JsonSchemaDialectAdmission {
    private let resources: HashMap<String, JsonSchemaResource>
    private let formats: JsonSchemaFormatRegistry
    private let asserting: ArrayList<JsonNode>
    private let withoutValidation: ArrayList<JsonNode>
    private let missing: Option<String>

    init(resources: HashMap<String, JsonSchemaResource>, formats: JsonSchemaFormatRegistry, asserting: ArrayList<JsonNode>,
        withoutValidation: ArrayList<JsonNode>) {
        this.resources = resources
        this.formats = formats
        this.asserting = asserting
        this.withoutValidation = withoutValidation
        this.missing = firstMissingStandardFormat(formats)
    }

    func visitRoot(value: JsonNode, base: String, requireKnownDialect!: Bool = false): Unit {
        visit(value, base, (false, true), true, requireKnownDialect)
    }

    private func visit(value: JsonNode, base: String, inherited: (Bool, Bool),
        isRoot: Bool, requireKnownDialect: Bool): Unit {
        if (let objectValue: JsonObject <- value) {
            let id = objectValue.get("$id")
            let effectiveBase = match (id) {
                case Some(name) => stripJsonSchemaFragment(resolveJsonSchemaUri(base, name.asString()))
                case None => base
            }
            let isResource = isRoot || match (id) {
                case Some(name) => startsJsonSchemaResource(name.asString())
                case None => false
            }
            let policy = if (isResource) { resolvePolicy(objectValue, effectiveBase, inherited, requireKnownDialect) }
                else { inherited }
            let (asserts, validates) = policy
            if (isResource && !validates) { withoutValidation.add(value) }
            if (asserts) {
                if (isResource) { asserting.add(value) }
                checkFormat(objectValue)
            }
            var children = SchemaChildCursor(objectValue)
            while (let Some(child) <- children.next()) {
                visit(child, effectiveBase, policy, false, false)
            }
        }
    }

    private func resolvePolicy(value: JsonObject, base: String, inherited: (Bool, Bool),
        requireKnownDialect: Bool): (Bool, Bool) {
        if (let Some(dialect) <- value.get("$schema")) {
            let name = dialect.asString()
            let uri = stripJsonSchemaFragment(resolveJsonSchemaUri(base, name))
            if (uri == "https://json-schema.org/draft/2020-12/schema") { return (false, true) }
            if (let Some(found) <- resources.get(uri)) {
                return metaPolicy(found.resource)
            }
            if (requireKnownDialect) {
                throw JsonException("Unsupported JSON Schema dialect ${name}", code: "unsupported_schema_dialect")
            }
            return (false, true)
        }
        inherited
    }

    private func metaPolicy(meta: JsonNode): (Bool, Bool) {
        if (let objectMeta: JsonObject <- meta) {
            if (let Some(value) <- objectMeta.get("$vocabulary")) {
                let vocabularies = value.asObject()
                rejectUnknownRequiredVocabularies(vocabularies)
                return (metaAsserts(vocabularies), vocabularies.contains(ValidationVocabulary))
            }
        }
        (false, true)
    }

    private func metaAsserts(vocabularies: JsonObject): Bool {
        match (vocabularies.get(FormatAssertionVocabulary)) {
            case Some(marker) =>
                let required = marker.asBool()
                match (missing) {
                    case None => true
                    case Some(name) =>
                        if (required) {
                            throw JsonException(
                                "Required format-assertion vocabulary is unsupported: no validator registered for '${name}'",
                                code: "unsupported_schema_vocabulary")
                        }
                        false
                }
            case None => false
        }
    }

    private func checkFormat(schema: JsonObject): Unit {
        if (let Some(format) <- schema.get("format")) {
            let name = format.asString()
            if (formats.resolve(name).isNone()) {
                throw JsonException("Format-assertion vocabulary does not recognize '${name}'",
                    code: "unsupported_schema_format")
            }
        }
    }
}

private func rejectUnknownRequiredVocabularies(vocabularies: JsonObject): Unit {
    for (index in 0..vocabularies.size()) {
        let name = vocabularies.nameAt(index)
        if (name == FormatAssertionVocabulary || name == ValidationVocabulary ||
            OtherSupportedVocabularies.contains(name)) { continue }
        if (vocabularies.valueAt(index).asBool()) {
            throw JsonException("Required JSON Schema vocabulary is unsupported: ${name}",
                code: "unsupported_schema_vocabulary")
        }
    }
}

private func firstMissingStandardFormat(formats: JsonSchemaFormatRegistry): Option<String> {
    for (name in JSON_SCHEMA_STANDARD_FORMATS) {
        if (formats.resolve(name).isNone()) { return Some(name) }
    }
    None<String>
}

private class JsonSchemaResolvedRef {
    public let value: JsonNode
    public let schemaPath: String
    public let baseUri: String
    public let resource: JsonNode

    public init(value: JsonNode, schemaPath: String, baseUri!: String = "",
        resource!: JsonNode = JsonNode.nullValue) {
        this.value = value
        this.schemaPath = schemaPath
        this.baseUri = baseUri
        this.resource = resource
    }
}

private func resolveSchemaFragment(resource: JsonNode, base: String, fragment: String,
    displayPath: String): Option<JsonSchemaResolvedRef> {
    if (fragment.isEmpty()) {
        return Some(JsonSchemaResolvedRef(resource, displayPath, baseUri: base, resource: resource))
    }
    if (fragment.startsWith("/")) {
        let pointer = try { JsonPointer.parse(fragment) }
            catch (_: JsonException) { return None }
        return resolveSchemaPointer(resource, base, pointer, displayPath)
    }
    if (let Some(found) <- findJsonSchemaAnchor(resource, fragment, displayPath)) {
        return Some(JsonSchemaResolvedRef(found.value, found.schemaPath, baseUri: base, resource: resource))
    }
    None
}

private func resolveSchemaPointer(root: JsonNode, rootBase: String, pointer: JsonPointer,
    displayPath: String): Option<JsonSchemaResolvedRef> {
    var current = root
    var owner = root
    var base = rootBase
    var isSchema = true
    var childrenAreSchemas = false
    for (token in pointer.rawTokens()) {
        let nextIsSchema = childrenAreSchemas ||
            (isSchema && isSchemaKeyword(JSON_SCHEMA_SINGLE_CHILD_KEYWORDS, token))
        childrenAreSchemas = isSchema && (isSchemaKeyword(JSON_SCHEMA_MAP_CHILD_KEYWORDS, token) ||
            isSchemaKeyword(JSON_SCHEMA_ARRAY_CHILD_KEYWORDS, token))
        isSchema = nextIsSchema
        let next = match (current) {
            case objectValue: JsonObject => objectValue.get(token)
            case arrayValue: JsonArray =>
                match (parseJsonPointerArrayIndex(token, arrayValue.size(), false)) {
                    case Some(index) => arrayValue.get(index)
                    case None => None<JsonNode>
                }
            case _ => None<JsonNode>
        }
        match (next) {
            case Some(value) => current = value
            case None => return None
        }
        if (isSchema) {
            if (let objectValue: JsonObject <- current) {
                if (let Some(id) <- objectValue.get("$id")) {
                    let text = id.asString()
                    base = stripJsonSchemaFragment(resolveJsonSchemaUri(base, text))
                    if (startsJsonSchemaResource(text)) { owner = current }
                }
            }
        }
    }
    // Both nodes are in the detached graph. Keeping identity preserves the
    // owning resource's dialect and relative-reference base through the cache.
    Some(JsonSchemaResolvedRef(current, displayPath, baseUri: base, resource: owner))
}

private func isSchemaKeyword(keywords: Array<String>, token: String): Bool {
    for (keyword in keywords) { if (keyword == token) { return true } }
    false
}

private func findJsonSchemaAnchor(node: JsonNode, anchor: String,
    schemaPath: String): Option<JsonSchemaResolvedRef> {
    findJsonSchemaAnchorInResource(node, anchor, schemaPath, true)
}

private func findJsonSchemaAnchorInResource(node: JsonNode, anchor: String,
    schemaPath: String, resourceRoot: Bool): Option<JsonSchemaResolvedRef> {
    match (node) {
        case objectValue: JsonObject =>
            if (!resourceRoot && objectValue.contains("$id")) { return None<JsonSchemaResolvedRef> }
            for (keyword in ["$anchor", "$dynamicAnchor"]) {
                match (objectValue.get(keyword)) {
                    case Some(value) => if (value.asString() == anchor) {
                        return Some(JsonSchemaResolvedRef(node, schemaPath + "#" + anchor))
                    }
                    case None => ()
                }
            }
            var children = SchemaChildCursor(objectValue)
            while (let Some(child) <- children.next()) {
                match (findJsonSchemaAnchorInResource(child, anchor, schemaPath, false)) {
                    case Some(found) => return Some(found)
                    case None => ()
                }
            }
        case _ => ()
    }
    None<JsonSchemaResolvedRef>
}


private func jsonSchemaNodeHasDynamicAnchor(node: JsonNode, anchor: String): Bool {
    match (node) {
        case objectValue: JsonObject => match (objectValue.get("$dynamicAnchor")) {
            case Some(value) => value.asString() == anchor
            case None => false
        }
        case _ => false
    }
}

private func findJsonSchemaDynamicAnchor(node: JsonNode, anchor: String,
    baseUri: String): Option<JsonSchemaResolvedRef> {
    findJsonSchemaDynamicAnchorInResource(node, anchor, baseUri, true)
}

private func findJsonSchemaDynamicAnchorInResource(node: JsonNode, anchor: String,
    baseUri: String, resourceRoot: Bool): Option<JsonSchemaResolvedRef> {
    match (node) {
        case objectValue: JsonObject =>
            if (!resourceRoot && objectValue.contains("$id")) { return None<JsonSchemaResolvedRef> }
            match (objectValue.get("$dynamicAnchor")) {
                case Some(value) => if (value.asString() == anchor) {
                    return Some(JsonSchemaResolvedRef(node, baseUri + "#" + anchor,
                        baseUri: baseUri, resource: if (resourceRoot) { node } else { node }))
                }
                case None => ()
            }
            var children = SchemaChildCursor(objectValue)
            while (let Some(child) <- children.next()) {
                match (findJsonSchemaDynamicAnchorInResource(child, anchor, baseUri, false)) {
                    case Some(found) => return Some(JsonSchemaResolvedRef(found.value, found.schemaPath,
                        baseUri: baseUri, resource: node))
                    case None => ()
                }
            }
        case _ => ()
    }
    None<JsonSchemaResolvedRef>
}



func splitJsonSchemaAscii(value: String, separator: Byte): ArrayList<String> {
    let result = ArrayList<String>(); var start: Int64 = 0; var index: Int64 = 0
    while (index < value.size) {
        if (value[index] == separator) { result.add(value[start..index]); start = index + 1 }
        index++
    }
    result.add(value[start..value.size]); result
}

private let JSON_SCHEMA_NUMERIC_LIMIT_KEYWORDS: Array<String> = [
    "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum"]

private let JSON_SCHEMA_NON_NEGATIVE_INT_KEYWORDS: Array<String> = [
    "minLength", "maxLength", "minItems", "maxItems", "minProperties", "maxProperties",
    "minContains", "maxContains"]

private let JSON_SCHEMA_STRING_REFERENCE_KEYWORDS: Array<String> = [
    "$ref", "$dynamicRef", "$id", "$schema", "$anchor", "$dynamicAnchor"]

/**
 * Rejects malformed schemas at construction time, before any instance exists.
 *
 * Every keyword the validator reads is checked here with the same shape and
 * value constraints the validator would otherwise rely on, including keywords
 * in child schemas that a particular instance never reaches. Keywords Oros JSON
 * does not interpret (`$comment`, `deprecated`, `readOnly`, extensions such as
 * `x-*`) are deliberately left untouched.
 */
func validateJsonSchemaDocument(schemaValue: JsonNode, schemaPath: String): Unit {
    match (schemaValue.kind()) {
        case JsonKind.Boolean => ()
        case JsonKind.Object =>
            let objectValue = SchemaKeywords(schemaValue.asObject())
            validateJsonSchemaDocumentKeywords(objectValue, schemaPath)
            validateJsonSchemaDocumentValueKeywords(objectValue, schemaPath)
            validateJsonSchemaDocumentObjectKeywords(objectValue, schemaPath)
            validateJsonSchemaDocumentReferenceKeywords(objectValue, schemaPath)
            // `$comment`, `title`, `description`, `default`, `deprecated`,
            // `readOnly`, `writeOnly`, `contentMediaType`, `contentEncoding` and
            // unknown extensions are annotations: Oros JSON never interprets them,
            // so no shape is enforced and they stay accepted verbatim.
            // Recognized child-schema locations are traversed through the same
            // groups compilation and anchor lookup use, so a location can never
            // be recognized in one place and skipped in another.
            for (keyword in JSON_SCHEMA_SINGLE_CHILD_KEYWORDS) {
                validateJsonSchemaDocumentChild(objectValue, keyword, schemaPath)
            }
            for (keyword in JSON_SCHEMA_ARRAY_CHILD_KEYWORDS) {
                validateJsonSchemaDocumentArray(objectValue, keyword, schemaPath)
            }
            for (keyword in JSON_SCHEMA_MAP_CHILD_KEYWORDS) {
                validateJsonSchemaDocumentMap(objectValue, keyword, schemaPath)
            }
        case _ => throw JsonException("${schemaPath}: schema must be a boolean or object")
    }
}

private func validateJsonSchemaDocumentChild(objectValue: SchemaKeywords, keyword: String, schemaPath: String): Unit {
    match (objectValue.get(keyword)) {
        case Some(childSchema) => validateJsonSchemaDocument(childSchema, appendSchemaPath(schemaPath, keyword))
        case None => ()
    }
}

private func validateJsonSchemaDocumentKeywords(objectValue: SchemaKeywords, schemaPath: String): Unit {
    match (objectValue.get("type")) {
        case Some(typeSchema) => validateJsonSchemaTypeKeyword(typeSchema, appendSchemaPath(schemaPath, "type"))
        case None => ()
    }
    match (objectValue.get("enum")) {
        case Some(enumSchema) =>
            let _ = requireSchemaArray(enumSchema, appendSchemaPath(schemaPath, "enum"))
        case None => ()
    }
    match (objectValue.get("required")) {
        case Some(requiredSchema) => validateJsonSchemaStringArray(requiredSchema, appendSchemaPath(schemaPath, "required"))
        case None => ()
    }
    match (objectValue.get("format")) {
        case Some(formatValue) =>
            validateJsonSchemaDocumentString(formatValue, appendSchemaPath(schemaPath, "format"))
        case None => ()
    }
    match (objectValue.get("pattern")) {
        case Some(patternValue) =>
            validateJsonSchemaDocumentString(patternValue, appendSchemaPath(schemaPath, "pattern"))
        case None => ()
    }
}

private func validateJsonSchemaDocumentString(value: JsonNode, schemaPath: String): Unit {
    if (value.kind() != JsonKind.String) {
        throw JsonException("${schemaPath}: expected string schema value")
    }
}

private func requireSchemaObject(value: JsonNode, schemaPath: String): JsonObject {
    match (value.kind()) {
        case JsonKind.Object => value.asObject()
        case _ => throw JsonException("${schemaPath}: expected object schema value")
    }
}

private func requireSchemaArray(value: JsonNode, schemaPath: String): JsonArray {
    match (value.kind()) {
        case JsonKind.Array => value.asArray()
        case _ => throw JsonException("${schemaPath}: expected array schema value")
    }
}

private func validateJsonSchemaDocumentValueKeywords(objectValue: SchemaKeywords, schemaPath: String): Unit {
    for (keyword in JSON_SCHEMA_NUMERIC_LIMIT_KEYWORDS) {
        match (objectValue.get(keyword)) {
            case Some(limitSchema) =>
                let _ = requireSchemaNumber(limitSchema, appendSchemaPath(schemaPath, keyword))
            case None => ()
        }
    }
    match (objectValue.get("multipleOf")) {
        case Some(divisorSchema) =>
            let divisor = requireSchemaNumber(divisorSchema, appendSchemaPath(schemaPath, "multipleOf"))
            if (divisor.compare(ExactNumber("0")) != Ordering.GT) {
                throw JsonException("${appendSchemaPath(schemaPath, "multipleOf")}: expected a positive number")
            }
        case None => ()
    }
    for (keyword in JSON_SCHEMA_NON_NEGATIVE_INT_KEYWORDS) {
        match (objectValue.get(keyword)) {
            case Some(sizeSchema) =>
                let _ = requireSchemaNonNegativeInt(sizeSchema, appendSchemaPath(schemaPath, keyword))
            case None => ()
        }
    }
    match (objectValue.get("uniqueItems")) {
        case Some(uniqueSchema) =>
            if (uniqueSchema.kind() != JsonKind.Boolean) {
                throw JsonException("${appendSchemaPath(schemaPath, "uniqueItems")}: expected boolean schema value")
            }
        case None => ()
    }
}

private func validateJsonSchemaDocumentReferenceKeywords(objectValue: SchemaKeywords, schemaPath: String): Unit {
    for (keyword in JSON_SCHEMA_STRING_REFERENCE_KEYWORDS) {
        match (objectValue.get(keyword)) {
            case Some(referenceValue) =>
                validateJsonSchemaDocumentString(referenceValue, appendSchemaPath(schemaPath, keyword))
            case None => ()
        }
    }
    // `$vocabulary` is interpreted when a resolved resource is used as a metaschema.
}

private func validateJsonSchemaDocumentObjectKeywords(objectValue: SchemaKeywords, schemaPath: String): Unit {
    match (objectValue.get("dependentRequired")) {
        case Some(dependenciesSchema) =>
            let keywordPath = appendSchemaPath(schemaPath, "dependentRequired")
            let dependencies = requireSchemaObject(dependenciesSchema, keywordPath)
            for (index in 0..dependencies.size()) {
                validateJsonSchemaStringArray(dependencies.valueAt(index),
                    appendSchemaPath(keywordPath, dependencies.nameAt(index)))
            }
        case None => ()
    }
}

private func validateJsonSchemaDocumentMap(objectValue: SchemaKeywords, keyword: String, schemaPath: String): Unit {
    match (objectValue.get(keyword)) {
        case Some(value) =>
            let keywordPath = appendSchemaPath(schemaPath, keyword)
            let schemas = requireSchemaObject(value, keywordPath)
            for (index in 0..schemas.size()) {
                let name = schemas.nameAt(index)
                let childSchema = schemas.valueAt(index)
                validateJsonSchemaDocument(childSchema, appendSchemaPath(keywordPath, name))
            }
        case None => ()
    }
}

private func validateJsonSchemaDocumentArray(objectValue: SchemaKeywords, keyword: String, schemaPath: String): Unit {
    match (objectValue.get(keyword)) {
        case Some(value) =>
            let keywordPath = appendSchemaPath(schemaPath, keyword)
            let schemas = requireSchemaArray(value, keywordPath)
            if (schemas.size() == 0) {
                throw JsonException("${keywordPath}: expected a non-empty schema array")
            }
            for (index in 0..schemas.size()) {
                validateJsonSchemaDocument(schemas[index], appendSchemaPath(keywordPath, index.toString()))
            }
        case None => ()
    }
}


private func validateJsonSchemaTypeKeyword(typeSchema: JsonNode, schemaPath: String): Unit {
    match (typeSchema.kind()) {
        case JsonKind.String => validateJsonSchemaTypeName(typeSchema.asString(), schemaPath)
        case JsonKind.Array =>
            let typeNames = requireSchemaArray(typeSchema, schemaPath)
            if (typeNames.size() == 0) {
                throw JsonException("${schemaPath}: expected a non-empty type array")
            }
            let names = HashSet<String>()
            for (index in 0..typeNames.size()) {
                let childPath = appendSchemaPath(schemaPath, index.toString())
                validateJsonSchemaDocumentString(typeNames[index], childPath)
                validateJsonSchemaTypeName(typeNames[index].asString(), childPath)
                if (!names.add(typeNames[index].asString())) {
                    throw JsonException("${childPath}: duplicate schema type")
                }
            }
        case _ => throw JsonException("${schemaPath}: type must be a string or string array")
    }
}

private func validateJsonSchemaStringArray(value: JsonNode, schemaPath: String): Unit {
    let array = requireSchemaArray(value, schemaPath)
    let names = HashSet<String>()
    for (index in 0..array.size()) {
        if (array[index].kind() != JsonKind.String) {
            throw JsonException("${appendSchemaPath(schemaPath, index.toString())}: expected string")
        }
        if (!names.add(array[index].asString())) {
            throw JsonException("${appendSchemaPath(schemaPath, index.toString())}: duplicate string")
        }
    }
}

private func validateJsonSchemaTypeName(name: String, schemaPath: String): Unit {
    if (
        name != "null" &&
        name != "boolean" &&
        name != "object" &&
        name != "array" &&
        name != "number" &&
        name != "integer" &&
        name != "string"
    ) {
        throw JsonException("${schemaPath}: unsupported JSON Schema type ${name}")
    }
}

private func jsonSchemaMatchesType(value: JsonValueView, typeName: String): Bool {
    match (typeName) {
        case "null" => value.kind() == JsonKind.Null
        case "boolean" => value.kind() == JsonKind.Boolean
        case "object" => value.kind() == JsonKind.Object
        case "array" => value.kind() == JsonKind.Array
        case "string" => value.kind() == JsonKind.String
        // A number is a number regardless of whether a host double can hold it.
        case "number" => value.kind() == JsonKind.Number
        case "integer" => jsonSchemaIsInteger(value)
        case _ => false
    }
}

private func jsonSchemaInstanceType(value: JsonValueView): String {
    match (value.kind()) {
        case JsonKind.Null => "null"
        case JsonKind.Boolean => "boolean"
        case JsonKind.Object => "object"
        case JsonKind.Array => "array"
        case JsonKind.String => "string"
        case JsonKind.Number =>
            if (jsonSchemaIsInteger(value)) {
                "integer"
            } else {
                "number"
            }
    }
}

private func jsonSchemaIsInteger(value: JsonValueView): Bool {
    match (jsonExactNumber(value)) { case Some(number) => number.isIntegral; case None => false }
}

private func requireSchemaNumber(value: JsonNode, schemaPath: String): ExactNumber {
    match (jsonExactNumber(value)) {
        case Some(number) => number
        case None => throw JsonException("${schemaPath}: expected numeric schema value")
    }
}

private func requireSchemaNonNegativeInt(value: JsonNode, schemaPath: String): Int64 {
    let number = requireSchemaNumber(value, schemaPath)
    if (!number.isIntegral) {
        throw JsonException("${schemaPath}: expected non-negative integer schema value")
    }
    let decoded = try {
        number.toInt64Exact()
    } catch (_: OverflowException) {
        throw JsonException("${schemaPath}: integer schema value is outside Int64 range")
    }
    if (decoded < 0) {
        throw JsonException("${schemaPath}: expected non-negative integer schema value")
    }
    decoded
}

private func hasActiveReference(visits: ArrayList<SchemaRefVisit>, target: JsonSchemaResolvedRef,
    jsonPath: String, scopeSize: Int64): Bool {
    for (visit in visits) {
        // An active ancestor sees a prefix of the current dynamic scope.
        // Re-entering without adding a resource cannot change anchor bindings.
        if (visit.jsonPath == jsonPath && visit.scopeSize == scopeSize && visit.target.baseUri == target.baseUri &&
            refEq(visit.target.resource, target.resource) && refEq(visit.target.value, target.value)) {
            return true
        }
    }
    false
}

private func joinStrings(values: ArrayList<String>, separator: String): String {
    if (values.isEmpty()) {
        return ""
    }
    let builder = StringBuilder()
    builder.append(values[0])
    for (index in 1..values.size) {
        builder.append(separator)
        builder.append(values[index])
    }
    builder.toString()
}

// UTF-8 byte length bounds the scalar count. Stop only when both comparisons
// are decided, including schemas with contradictory bounds.
private func boundedScalarCount(text: String, lower: Int64, upper: Int64): Int64 {
    if (lower == 0 && text.size <= upper) { return 0 }
    var count: Int64 = 0
    for (_ in text.runes()) {
        count++
        if (count >= lower && (text.size <= upper || count > upper)) { break }
    }
    count
}
