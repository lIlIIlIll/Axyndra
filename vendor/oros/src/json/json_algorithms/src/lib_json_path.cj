/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_algorithms

import oros.json.*

import std.collection.*
import oros.text.parse.integer

func jsonPathError(message: String, expression: String,
    expressionOffset!: Int64 = -1): JsonException {
    let _ = expression
    JsonException(message, code: "invalid_json_path",
        location: if (expressionOffset < 0) { None<JsonLocation> } else {
            Some(JsonLocation(expressionOffset, 1, expressionOffset + 1))
        })
}

/**
 * JSONPath 的一次匹配，包含值视图和 RFC 9535 规范路径；值视图保留输入的存储依赖。
 *
 * @group 10-application 应用 API
 * @tag jsonpath
 */
public class JsonPathMatch {
    /**
     * 本次匹配的只读视图；不会物化为独立树，输入为原生文档时必须保持文档打开。
     *
     * @return 匹配位置的只读视图；有效期受输入存储约束。
     *
     * @group 10-application 应用 API
     * @tag jsonpath
     */
    public let value: JsonValueView
    /**
     * 以 `$` 为根的 RFC 9535 规范路径；使用单引号成员选择器和规范数组下标。
     *
     * @return 该匹配的规范化路径文本，可直接作为下一次查询的位置描述。
     *
     * @group 10-application 应用 API
     * @tag jsonpath
     */
    public let normalizedPath: String

    /**
     * 组合值视图和路径文本；不检查路径是否真的指向该值。
     *
     * @param value 匹配的值视图，不复制底层 JSON 数据。
     * @param normalizedPath 与值关联的规范路径。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let matched = JsonPathMatch(JsonNode.int64(7), "$[0]")
     * println(matched.value.asInt64())
     * println(matched.normalizedPath)
     * ```
     * ```output
     * 7
     * $[0]
     * ```
     * @group 10-application 应用 API
     * @tag jsonpath
     */
    public init(value: JsonValueView, normalizedPath: String) {
        this.value = value
        this.normalizedPath = normalizedPath
    }
}

/**
 * 已经解析的 JSONPath 表达式。可以复用解析结果，每次查询创建独立工作预算；结果视图依赖输入存储。
 *
 * @group 10-application 应用 API
 * @tag jsonpath
 */
public class JsonPath {
    /**
     * 解析时的原始 JSONPath 表达式文本。
     *
     * @return 解析时保存的表达式原文，不含后续规范化结果。
     *
     * @group 10-application 应用 API
     * @tag jsonpath
     */
    public let expression: String
    private let segments: Array<JsonPathSegment>

    init(expression: String, segments: Array<JsonPathSegment>) {
        this.expression = expression
        this.segments = segments
    }

    /**
     * 解析 JSONPath；使用默认编译期过滤预算。
     *
     * @param expression 以 `$` 开头的 JSONPath 表达式。
     * @return 可复用的已解析路径。
     * @throws JsonException 表达式无效或超过编译预算，错误码为 `invalid_json_path`。
     * 子查询诊断的 `location.byteOffset` 仍以原表达式起点为 0，按 UTF-8 字节计。
     *
     * @example 使用默认与显式解析预算（profile: algorithms） {run}
     * ```cangjie
     * let root = JsonNode.parse("[7]")
     * let defaultPath = JsonPath.parse("$[0]")
     * let boundedPath = JsonPath.parse("$[0]", limits: JsonPathLimits(maxFilterDepth: 8))
     * println(defaultPath.first(root).getOrThrow().value.asInt64())
     * println(boundedPath.first(root).getOrThrow().value.asInt64())
     * ```
     * ```output
     * 7
     * 7
     * ```
     * @group 10-application 应用 API
     * @tag jsonpath
     */
    public static func parse(expression: String): JsonPath {
        parse(expression, limits: JsonPathLimits.defaults)
    }

    /**
     * 解析 JSONPath；使用指定配置中的编译期过滤预算。
     *
     * @param expression 以 `$` 开头的 JSONPath 表达式。
     * @param limits 编译时的过滤表达式字节数、逻辑运算符数与嵌套深度预算；运行时预算由查询方法单独接收。
     * @return 可复用的已解析路径。
     * @throws JsonException 表达式无效或超过编译预算，错误码为 `invalid_json_path`。
     * 子查询诊断的 `location.byteOffset` 仍以原表达式起点为 0，按 UTF-8 字节计。
     *
     * @example 使用默认与显式解析预算（profile: algorithms） {run}
     * ```cangjie
     * let root = JsonNode.parse("[7]")
     * let defaultPath = JsonPath.parse("$[0]")
     * let boundedPath = JsonPath.parse("$[0]", limits: JsonPathLimits(maxFilterDepth: 8))
     * println(defaultPath.first(root).getOrThrow().value.asInt64())
     * println(boundedPath.first(root).getOrThrow().value.asInt64())
     * ```
     * ```output
     * 7
     * 7
     * ```
     * @group 10-application 应用 API
     * @tag jsonpath
     */
    public static func parse(expression: String, limits!: JsonPathLimits): JsonPath {
        JsonPathParser(JsonPathSourceSpan(expression), JsonPathFilterBudget(limits)).parse()
    }

    /**
     * 创建单线程惰性游标，调用 `next` 前不访问候选节点。
     *
     * @param root 查询起点，查询结果不改变其内容。
     * @param limits 此次查询独立使用的运行时工作预算。
     * @return 逐个产生匹配的游标；源存储需保持可读直到游标使用结束。
     * @throws JsonException 求值超过预算，错误码为 `work_limit_exceeded`。异常延迟至游标的 `next` 调用。
     *
     * @example 查询树与文档（profile: algorithms） {run}
     * ```cangjie
     * let path = JsonPath.parse("$[*]")
     * let root = JsonNode.parse("[7,8]")
     * let document = Json.parseDocument("[7,8]")
     * println(path.matches(root).next().getOrThrow().value.asInt64())
     * println(path.matches(document).next().getOrThrow().value.asInt64())
     * ```
     * ```output
     * 7
     * 7
     * ```
     * @group 10-application 应用 API
     * @tag jsonpath
     */
    public func matches(root: JsonValueView,
        limits!: JsonPathLimits = JsonPathLimits.defaults): JsonPathCursor {
        JsonPathCursor(root, root, segments, JsonPathWork(limits))
    }

    /**
     * 创建单线程惰性游标，调用 `next` 前不访问候选节点。
     *
     * @param document 提供查询起点的托管文档。
     * @param limits 此次查询独立使用的运行时工作预算。
     * @return 逐个产生匹配的游标；源存储需保持可读直到游标使用结束。
     * @throws JsonException 求值超过预算，错误码为 `work_limit_exceeded`。异常延迟至游标的 `next` 调用。
     *
     * @example 查询树与文档（profile: algorithms） {run}
     * ```cangjie
     * let path = JsonPath.parse("$[*]")
     * let root = JsonNode.parse("[7,8]")
     * let document = Json.parseDocument("[7,8]")
     * println(path.matches(root).next().getOrThrow().value.asInt64())
     * println(path.matches(document).next().getOrThrow().value.asInt64())
     * ```
     * ```output
     * 7
     * 7
     * ```
     * @group 10-application 应用 API
     * @tag jsonpath
     */
    public func matches(document: JsonDocument,
        limits!: JsonPathLimits = JsonPathLimits.defaults): JsonPathCursor {
        matches(document.root(), limits: limits)
    }

    /**
     * 执行查询并收集全部匹配值及其规范路径。
     *
     * @param root 查询起点，查询结果不改变其内容。
     * @param limits 此次查询独立使用的运行时工作预算。
     * @return 保持查询顺序的匹配列表；值视图仍依赖输入存储。
     * @throws JsonException 求值超过预算，错误码为 `work_limit_exceeded`。
     *
     * @example 查询树与文档（profile: algorithms） {run}
     * ```cangjie
     * let path = JsonPath.parse("$[*]")
     * let root = JsonNode.parse("[7,8]")
     * let document = Json.parseDocument("[7,8]")
     * println(path.collect(root).size)
     * println(path.collect(document).size)
     * ```
     * ```output
     * 2
     * 2
     * ```
     * @group 10-application 应用 API
     * @tag jsonpath
     */
    public func collect(root: JsonValueView,
        limits!: JsonPathLimits = JsonPathLimits.defaults): ArrayList<JsonPathMatch> {
        collectWithWork(root, JsonPathWork(limits))
    }

    /**
     * 执行查询并收集全部匹配值及其规范路径。
     *
     * @param document 提供查询起点的托管文档。
     * @param limits 此次查询独立使用的运行时工作预算。
     * @return 保持查询顺序的匹配列表；值视图仍依赖输入存储。
     * @throws JsonException 求值超过预算，错误码为 `work_limit_exceeded`。
     *
     * @example 查询树与文档（profile: algorithms） {run}
     * ```cangjie
     * let path = JsonPath.parse("$[*]")
     * let root = JsonNode.parse("[7,8]")
     * let document = Json.parseDocument("[7,8]")
     * println(path.collect(root).size)
     * println(path.collect(document).size)
     * ```
     * ```output
     * 2
     * 2
     * ```
     * @group 10-application 应用 API
     * @tag jsonpath
     */
    public func collect(document: JsonDocument,
        limits!: JsonPathLimits = JsonPathLimits.defaults): ArrayList<JsonPathMatch> {
        collect(document.root(), limits: limits)
    }

    func collectWithWork(root: JsonValueView, work: JsonPathWork): ArrayList<JsonPathMatch> {
        let result = ArrayList<JsonPathMatch>()
        let cursor = JsonPathCursor(root, root, segments, work)
        while (let Some(matched) <- cursor.next()) { result.add(matched) }
        result
    }

    /**
     * 执行查询并收集全部值视图，不返回匹配路径。
     *
     * @param root 查询起点，查询结果不改变其内容。
     * @param limits 此次查询独立使用的运行时工作预算。
     * @return 保持查询顺序的值视图列表；不会复制为独立树。
     * @throws JsonException 求值超过预算，错误码为 `work_limit_exceeded`。
     *
     * @example 查询树与文档（profile: algorithms） {run}
     * ```cangjie
     * let path = JsonPath.parse("$[*]")
     * let root = JsonNode.parse("[7,8]")
     * let document = Json.parseDocument("[7,8]")
     * println(path.collectValues(root)[1].asInt64())
     * println(path.collectValues(document)[1].asInt64())
     * ```
     * ```output
     * 8
     * 8
     * ```
     * @group 10-application 应用 API
     * @tag jsonpath
     */
    public func collectValues(root: JsonValueView,
        limits!: JsonPathLimits = JsonPathLimits.defaults): ArrayList<JsonValueView> {
        collectValuesWithWork(root, root, JsonPathWork(limits))
    }

    /**
     * 执行查询并收集全部值视图，不返回匹配路径。
     *
     * @param document 提供查询起点的托管文档。
     * @param limits 此次查询独立使用的运行时工作预算。
     * @return 保持查询顺序的值视图列表；不会复制为独立树。
     * @throws JsonException 求值超过预算，错误码为 `work_limit_exceeded`。
     *
     * @example 查询树与文档（profile: algorithms） {run}
     * ```cangjie
     * let path = JsonPath.parse("$[*]")
     * let root = JsonNode.parse("[7,8]")
     * let document = Json.parseDocument("[7,8]")
     * println(path.collectValues(root)[1].asInt64())
     * println(path.collectValues(document)[1].asInt64())
     * ```
     * ```output
     * 8
     * 8
     * ```
     * @group 10-application 应用 API
     * @tag jsonpath
     */
    public func collectValues(document: JsonDocument,
        limits!: JsonPathLimits = JsonPathLimits.defaults): ArrayList<JsonValueView> {
        collectValues(document.root(), limits: limits)
    }

    func collectValuesWithWork(start: JsonValueView, root: JsonValueView, work: JsonPathWork): ArrayList<JsonValueView> {
        let result = ArrayList<JsonValueView>()
        let cursor = JsonPathCursor(start, root, segments, work)
        while (let Some(matched) <- cursor.next()) { result.add(matched.value) }
        result
    }

    /**
     * 只取得首个匹配，找到后停止遍历。
     *
     * @param root 查询起点，查询结果不改变其内容。
     * @param limits 此次查询独立使用的运行时工作预算。
     * @return 首个匹配；没有结果时为 `None`。
     * @throws JsonException 求值超过预算，错误码为 `work_limit_exceeded`。
     *
     * @example 查询树与文档（profile: algorithms） {run}
     * ```cangjie
     * let path = JsonPath.parse("$[*]")
     * let root = JsonNode.parse("[7,8]")
     * let document = Json.parseDocument("[7,8]")
     * println(path.first(root).getOrThrow().value.asInt64())
     * println(path.first(document).getOrThrow().value.asInt64())
     * ```
     * ```output
     * 7
     * 7
     * ```
     * @group 10-application 应用 API
     * @tag jsonpath
     */
    public func first(root: JsonValueView, limits!: JsonPathLimits = JsonPathLimits.defaults): Option<JsonPathMatch> {
        matches(root, limits: limits).next()
    }

    /**
     * 只取得首个匹配，找到后停止遍历。
     *
     * @param document 提供查询起点的托管文档。
     * @param limits 此次查询独立使用的运行时工作预算。
     * @return 首个匹配；没有结果时为 `None`。
     * @throws JsonException 求值超过预算，错误码为 `work_limit_exceeded`。
     *
     * @example 查询树与文档（profile: algorithms） {run}
     * ```cangjie
     * let path = JsonPath.parse("$[*]")
     * let root = JsonNode.parse("[7,8]")
     * let document = Json.parseDocument("[7,8]")
     * println(path.first(root).getOrThrow().value.asInt64())
     * println(path.first(document).getOrThrow().value.asInt64())
     * ```
     * ```output
     * 7
     * 7
     * ```
     * @group 10-application 应用 API
     * @tag jsonpath
     */
    public func first(document: JsonDocument,
        limits!: JsonPathLimits = JsonPathLimits.defaults): Option<JsonPathMatch> {
        first(document.root(), limits: limits)
    }

    func isSingular(): Bool {
        for (segment in segments) {
            if (segment.descendant || segment.selectors.size != 1) { return false }
            match (segment.selectors[0].kind) {
                case JsonPathSelectorKind.Name | JsonPathSelectorKind.Index => ()
                case _ => return false
            }
        }
        true
    }
}

class JsonPathWork {
    let limits: JsonPathLimits
    let regexBudget: LinearRegexBudget
    private let regexes = HashMap<String, LinearRegex>()
    var visited: Int64 = 0
    var filterSteps: Int64 = 0
    var filterOperations: Int64 = 0
    var emitted: Int64 = 0
    private var subqueryDepthCount: Int64 = 0
    init(limits: JsonPathLimits) {
        this.limits = limits
        this.regexBudget = LinearRegexBudget(limits.maxRegexSteps, "JSONPath regex steps")
    }
    func visit(depth: Int64): Unit {
        visited++
        enforceWorkLimit(visited, limits.maxVisitedNodes, "visited nodes")
        enforceWorkLimit(depth, limits.maxDepth, "depth")
    }
    func filter(): Unit {
        filterSteps++
        enforceWorkLimit(filterSteps, limits.maxFilterSteps, "filter steps")
    }
    func filterOperation(): Unit {
        filterOperations++
        enforceWorkLimit(filterOperations, limits.maxFilterOperations, "filter operations")
    }
    // Nested filter queries (`@...`, `count(@...)`, ...) run inside an
    // already filter-charged evaluation. Their matches are intermediate
    // filter work, not results returned to the caller, so they must not spend
    // the caller's maxMatches slots.
    func enterSubquery(): Unit { subqueryDepthCount++ }
    func leaveSubquery(): Unit { subqueryDepthCount-- }
    prop subqueryDepth: Int64 { get() { subqueryDepthCount } }
    func emit(): Unit {
        if (subqueryDepthCount > 0) { return }
        emitted++
        enforceWorkLimit(emitted, limits.maxMatches, "matches")
    }
    func regex(pattern: String): Option<LinearRegex> {
        match (regexes.get(pattern)) {
            case Some(compiled) => Some(compiled)
            case None =>
                try {
                    let compiled = LinearRegex.compile(pattern, regexBudget, iRegexp: true)
                    regexes[pattern] = compiled
                    Some(compiled)
                } catch (error: JsonException) {
                    if (error.code == "invalid_regex") { None<LinearRegex> } else { throw error }
                }
        }
    }
}

/**
 * 单线程使用的惰性 JSONPath 结果游标；持续持有根视图，调用期间保持底层后端文档打开。游标没有单独的关闭操作。
 *
 * @group 10-application 应用 API
 * @tag jsonpath
 */
public class JsonPathCursor <: Iterator<JsonPathMatch> {
    private let start: JsonValueView
    private let root: JsonValueView
    private let segments: Array<JsonPathSegment>
    private let work: JsonPathWork
    private let frames = ArrayList<JsonPathEvaluationFrame>()
    private var started: Bool = false
    private var rootPending: Bool = false
    private var finished: Bool = false

    init(start: JsonValueView, root: JsonValueView, segments: Array<JsonPathSegment>, work: JsonPathWork) {
        this.start = start
        this.root = root
        this.segments = segments
        this.work = work
    }

    /**
     * 推进查询并取得下一个匹配；预算在推进时累计，耗尽后持续返回 `None`。
     *
     * @return 下一个匹配，遍历结束后为 `None`。
     * @throws JsonException 推进过程中超过工作预算，错误码为 `work_limit_exceeded`；读取关闭的后端视图也可能失败。
     *
     * @example 用法（profile: algorithms） {run}
     * ```cangjie
     * let cursor = JsonPath.parse("$[*]").matches(JsonNode.parse("[7]"))
     * println(cursor.next().getOrThrow().value.asInt64())
     * println(cursor.next().isNone())
     * println(cursor.next().isNone())
     * ```
     * ```output
     * 7
     * true
     * true
     * ```
     * @group 10-application 应用 API
     * @tag jsonpath
     */
    public func next(): Option<JsonPathMatch> {
        if (finished) { return None<JsonPathMatch> }
        if (!started) {
            started = true
            if (segments.isEmpty()) {
                rootPending = true
            } else {
                frames.add(JsonPathEvaluationFrame(0, JsonPathMatch(start, "$"),
                    segments, root, work))
            }
        }
        if (rootPending) {
            rootPending = false
            work.emit()
            return Some(JsonPathMatch(start, "$"))
        }
        while (!frames.isEmpty()) {
            let last = frames.size - 1
            let frame = frames[last]
            match (frame.next()) {
                case Some(candidate) =>
                    let nextSegment = frame.segmentIndex + 1
                    if (nextSegment == segments.size) {
                        work.emit()
                        return Some(candidate)
                    }
                    frames.add(JsonPathEvaluationFrame(nextSegment, candidate,
                        segments, root, work))
                case None => frames.remove(at: last)
            }
        }
        finished = true
        None<JsonPathMatch>
    }
}

private class JsonPathEvaluationFrame {
    let segmentIndex: Int64
    private let cursor: JsonPathSegmentCursor

    init(segmentIndex: Int64, candidate: JsonPathMatch,
        segments: Array<JsonPathSegment>, root: JsonValueView, work: JsonPathWork) {
        this.segmentIndex = segmentIndex
        cursor = JsonPathSegmentCursor(segments[segmentIndex], candidate, root, work)
    }

    func next(): Option<JsonPathMatch> { cursor.next() }
}

private class JsonPathTraversalCandidate {
    let matched: JsonPathMatch
    let depth: Int64

    init(matched: JsonPathMatch, depth: Int64) {
        this.matched = matched
        this.depth = depth
    }
}

// Descendant traversal keeps one frame per container on the active path and
// yields children one at a time. Nothing beyond the child about to be visited
// is read, so a wide container cannot be constructed before the visit budget
// that would have rejected it has been charged. Kind and child count are read
// once per frame: view access may cross an FFI boundary.
private class JsonPathDescendantFrame {
    let value: JsonValueView
    let normalizedPath: String
    let depth: Int64
    let isObject: Bool
    let childCount: Int64
    var nextChild: Int64 = 0

    init(value: JsonValueView, normalizedPath: String, depth: Int64) {
        this.value = value
        this.normalizedPath = normalizedPath
        this.depth = depth
        this.isObject = value.kind() == JsonKind.Object
        this.childCount = value.size()
    }
}

private class JsonPathSegmentCursor {
    private let segment: JsonPathSegment
    private let root: JsonValueView
    private let work: JsonPathWork
    // A segment walks exactly one candidate at a time; only descendant
    // segments keep a stack of open containers, allocated on first descent.
    private var starting: Option<JsonPathTraversalCandidate>
    private var expansions: Option<ArrayList<JsonPathDescendantFrame>> = None
    private var active: Option<JsonPathTraversalCandidate> = None<JsonPathTraversalCandidate>
    private var selectors: Option<JsonPathSelectorCursor> = None<JsonPathSelectorCursor>

    init(segment: JsonPathSegment, candidate: JsonPathMatch,
        root: JsonValueView, work: JsonPathWork) {
        this.segment = segment
        this.root = root
        this.work = work
        this.starting = Some(JsonPathTraversalCandidate(candidate, 0))
    }

    func next(): Option<JsonPathMatch> {
        while (true) {
            match (selectors) {
                case Some(cursor) => match (cursor.next()) {
                    case Some(matched) => return Some(matched)
                    case None =>
                        selectors = None<JsonPathSelectorCursor>
                        if (segment.descendant) {
                            match (active) {
                                case Some(candidate) =>
                                    let value = candidate.matched.value
                                    let kind = value.kind()
                                    if (kind == JsonKind.Array || kind == JsonKind.Object) {
                                        openFrame(JsonPathDescendantFrame(value,
                                            candidate.matched.normalizedPath, candidate.depth))
                                    }
                                case None => ()
                            }
                        }
                        active = None<JsonPathTraversalCandidate>
                }
                case None => ()
            }
            match (nextCandidate()) {
                case Some(candidate) =>
                    active = Some(candidate)
                    selectors = Some(JsonPathSelectorCursor(segment, candidate.matched, root, work))
                case None => return None<JsonPathMatch>
            }
        }
        None<JsonPathMatch>
    }

    private func openFrame(frame: JsonPathDescendantFrame): Unit {
        match (expansions) {
            case Some(stack) => stack.add(frame)
            case None =>
                let stack = ArrayList<JsonPathDescendantFrame>()
                stack.add(frame)
                expansions = Some(stack)
        }
    }

    private func nextCandidate(): Option<JsonPathTraversalCandidate> {
        match (starting) {
            case Some(candidate) =>
                starting = None<JsonPathTraversalCandidate>
                work.visit(candidate.depth)
                return Some(candidate)
            case None => ()
        }
        match (expansions) {
            case Some(stack) => expandFrom(stack)
            case None => None<JsonPathTraversalCandidate>
        }
    }

    private func expandFrom(stack: ArrayList<JsonPathDescendantFrame>): Option<JsonPathTraversalCandidate> {
        while (!stack.isEmpty()) {
            let frame = stack[stack.size - 1]
            if (frame.nextChild < frame.childCount) {
                // Charge before reading or constructing the child, so the
                // budget rejects an over-wide container on its prefix.
                work.visit(frame.depth + 1)
                let index = frame.nextChild
                frame.nextChild++
                let matched = if (frame.isObject) {
                    JsonPathMatch(frame.value.memberValue(index),
                        appendNormalizedJsonPathName(frame.normalizedPath, frame.value.memberName(index)))
                } else {
                    JsonPathMatch(frame.value.element(index).getOrThrow(),
                        "${frame.normalizedPath}[${index}]")
                }
                return Some(JsonPathTraversalCandidate(matched, frame.depth + 1))
            }
            stack.remove(at: stack.size - 1)
        }
        None<JsonPathTraversalCandidate>
    }
}

private class JsonPathSelectorCursor {
    private let segment: JsonPathSegment
    private let candidate: JsonPathMatch
    private let root: JsonValueView
    private let work: JsonPathWork
    private var selectorIndex: Int64 = 0
    private var childIndex: Int64 = 0
    private var sliceInitialized: Bool = false
    private var sliceIndex: Int64 = 0
    private var sliceEnd: Int64 = 0

    init(segment: JsonPathSegment, candidate: JsonPathMatch,
        root: JsonValueView, work: JsonPathWork) {
        this.segment = segment
        this.candidate = candidate
        this.root = root
        this.work = work
    }

    func next(): Option<JsonPathMatch> {
        while (selectorIndex < segment.selectors.size) {
            let selector = segment.selectors[selectorIndex]
            match (selector.kind) {
                case Name =>
                    advanceSelector()
                    if (candidate.value.kind() == JsonKind.Object) {
                        // Inside a filter subquery a named lookup is the only
                        // per-result charge left, so it must consume the visit
                        // budget before the read. Outer queries keep their
                        // established budget (the root candidate is the visit).
                        if (work.subqueryDepth > 0) { work.visit(0) }
                        match (candidate.value.member(selector.name)) {
                            case Some(value) => return Some(JsonPathMatch(value,
                                appendNormalizedJsonPathName(candidate.normalizedPath, selector.name)))
                            case None => ()
                        }
                    }
                case Index =>
                    advanceSelector()
                    if (candidate.value.kind() == JsonKind.Array) {
                        let size = candidate.value.size()
                        let index = normalizeJsonPathIndex(selector.index, size)
                        if (index >= 0 && index < size) {
                            // Charged before the element read, so a union of
                            // repeated indexes inside a subquery cannot scale
                            // reads for free.
                            if (work.subqueryDepth > 0) { work.visit(0) }
                            return Some(JsonPathMatch(candidate.value.element(index).getOrThrow(),
                                "${candidate.normalizedPath}[${index}]"))
                        }
                    }
                case Wildcard => match (nextChild()) {
                    case Some(child) => return Some(child)
                    case None => advanceSelector()
                }
                case Filter => match (nextChild()) {
                    case Some(child) =>
                        work.filter()
                        if (evaluateJsonPathFilter(selector.filter, child.value, root, work)) {
                            return Some(child)
                        }
                    case None => advanceSelector()
                }
                case Slice => match (nextSlice(selector)) {
                    case Some(child) => return Some(child)
                    case None => advanceSelector()
                }
            }
        }
        None<JsonPathMatch>
    }

    private func nextChild(): Option<JsonPathMatch> {
        let size = candidate.value.size()
        if (childIndex >= size) { return None<JsonPathMatch> }
        let index = childIndex
        childIndex++
        work.visit(0)
        match (candidate.value.kind()) {
            case JsonKind.Object =>
                let name = candidate.value.memberName(index)
                Some(JsonPathMatch(candidate.value.memberValue(index),
                    appendNormalizedJsonPathName(candidate.normalizedPath, name)))
            case JsonKind.Array => Some(JsonPathMatch(candidate.value.element(index).getOrThrow(),
                "${candidate.normalizedPath}[${index}]"))
            case _ => None<JsonPathMatch>
        }
    }

    private func nextSlice(selector: JsonPathSelector): Option<JsonPathMatch> {
        if (candidate.value.kind() != JsonKind.Array || selector.step == 0) {
            return None<JsonPathMatch>
        }
        let size = candidate.value.size()
        if (!sliceInitialized) {
            sliceInitialized = true
            sliceIndex = normalizeJsonPathSliceEndpoint(selector.start, size, selector.step, true)
            sliceEnd = normalizeJsonPathSliceEndpoint(selector.end, size, selector.step, false)
        }
        while ((selector.step > 0 && sliceIndex < sliceEnd && sliceIndex < size) ||
            (selector.step < 0 && sliceIndex > sliceEnd && sliceIndex >= 0)) {
            let index = sliceIndex
            sliceIndex += selector.step
            if (index >= 0 && index < size) {
                work.visit(0)
                return Some(JsonPathMatch(candidate.value.element(index).getOrThrow(),
                    "${candidate.normalizedPath}[${index}]"))
            }
        }
        None<JsonPathMatch>
    }

    private func advanceSelector(): Unit {
        selectorIndex++
        childIndex = 0
        sliceInitialized = false
    }
}

enum JsonPathSelectorKind { Name | Index | Wildcard | Slice | Filter }

class JsonPathSelector {
    let kind: JsonPathSelectorKind
    let name: String
    let index: Int64
    let start: Option<Int64>
    let end: Option<Int64>
    let step: Int64
    let filter: JsonPathSourceSpan

    init(kind: JsonPathSelectorKind, name!: String = "", index!: Int64 = 0,
        start!: Option<Int64> = None<Int64>, end!: Option<Int64> = None<Int64>, step!: Int64 = 1,
        filter!: JsonPathSourceSpan = JsonPathSourceSpan("")) {
        this.kind = kind; this.name = name; this.index = index
        this.start = start; this.end = end; this.step = step
        this.filter = filter
    }
}

class JsonPathSegment {
    let selectors: Array<JsonPathSelector>
    let descendant: Bool
    init(selectors: Array<JsonPathSelector>, descendant!: Bool = false) {
        this.selectors = selectors; this.descendant = descendant
    }
}


// A contiguous piece of an expression, located in the original input's UTF-8 bytes.
struct JsonPathSourceSpan {
    let text: String
    let byteOffset: Int64

    init(text: String, byteOffset!: Int64 = 0) {
        this.text = text
        this.byteOffset = byteOffset
    }

    func slice(start: Int64, end: Int64): JsonPathSourceSpan {
        JsonPathSourceSpan(text[start..end], byteOffset: byteOffset + start)
    }

    func trimmed(): JsonPathSourceSpan {
        var start: Int64 = 0
        var end = text.size
        while (start < end && isJsonPathWhitespace(text[start])) { start++ }
        while (end > start && isJsonPathWhitespace(text[end - 1])) { end-- }
        if (start == 0 && end == text.size) { return this }
        slice(start, end)
    }

    func error(message: String): JsonException {
        jsonPathError(message, text, expressionOffset: byteOffset)
    }
}

class JsonPathParser {
    let source: String
    let budget: JsonPathFilterBudget
    private let sourceOffset: Int64
    var offset: Int64 = 0

    init(input: JsonPathSourceSpan, budget: JsonPathFilterBudget) {
        this.source = input.text
        this.sourceOffset = input.byteOffset
        this.budget = budget
    }

    func parse(allowRelativeRoot!: Bool = false): JsonPath {
        if (source.isEmpty() || (source[0] != b'$' && !(allowRelativeRoot && source[0] == b'@'))) {
            fail("JSONPath must start with '$'")
        }
        offset = 1
        let segments = ArrayList<JsonPathSegment>()
        while (offset < source.size) {
            let beforeWhitespace = offset
            skipWhitespace()
            if (offset >= source.size) {
                if (offset != beforeWhitespace) { fail("Trailing whitespace is not allowed") }
                break
            }
            if (source[offset] == b'.') {
                let descendant = offset + 1 < source.size && source[offset + 1] == b'.'
                offset += if (descendant) { 2 } else { 1 }
                if (offset >= source.size) { fail("Expected selector after '.'") }
                if (source[offset] == b'*') {
                    offset++
                    segments.add(JsonPathSegment([JsonPathSelector(JsonPathSelectorKind.Wildcard)], descendant: descendant))
                } else if (source[offset] == b'[') {
                    if (!descendant) { fail("A bracketed selection cannot follow a single dot") }
                    segments.add(parseBracketSegment(descendant))
                } else {
                    let start = offset
                    while (offset < source.size && source[offset] != b'.' && source[offset] != b'[' &&
                        !isJsonPathWhitespace(source[offset])) { offset++ }
                    if (start == offset) { fail("Expected member name") }
                    validateJsonPathShorthandName(source[start..offset], sourceOffset + start)
                    segments.add(JsonPathSegment([
                        JsonPathSelector(JsonPathSelectorKind.Name, name: source[start..offset])
                    ], descendant: descendant))
                }
            } else if (source[offset] == b'[') {
                segments.add(parseBracketSegment(false))
            } else {
                fail("Expected '.' or '['")
            }
        }
        JsonPath(source, segments.toArray())
    }

    private func parseBracketSegment(descendant: Bool): JsonPathSegment {
        offset++
        let selectors = ArrayList<JsonPathSelector>()
        skipWhitespace()
        while (offset < source.size && source[offset] != b']') {
            selectors.add(parseSelector())
            skipWhitespace()
            if (offset < source.size && source[offset] == b',') {
                offset++; skipWhitespace()
                if (offset >= source.size || source[offset] == b']') { fail("Trailing comma in child segment") }
            } else { break }
        }
        if (offset >= source.size || source[offset] != b']') { fail("Unterminated bracket selector") }
        if (selectors.isEmpty()) { fail("A child segment must contain at least one selector") }
        offset++
        JsonPathSegment(selectors.toArray(), descendant: descendant)
    }

    private func parseSelector(): JsonPathSelector {
        if (source[offset] == b'?') {
            offset++
            let start = offset
            var parentheses: Int64 = 0
            var brackets: Int64 = 0
            var quoteByte: Byte = 0
            var escaped = false
            while (offset < source.size) {
                let current = source[offset]
                if (quoteByte != 0) {
                    if (!escaped && current == quoteByte) { quoteByte = 0 }
                    if (!escaped && current == b'\\') { escaped = true } else { escaped = false }
                } else if (current == b'\'' || current == b'\"') { quoteByte = current
                } else if (current == b'(') { parentheses++
                } else if (current == b')') { parentheses--
                } else if (current == b'[') { brackets++
                } else if (current == b']' && brackets > 0) { brackets--
                } else if (parentheses == 0 && brackets == 0 && (current == b',' || current == b']')) { break }
                offset++
            }
            let expression = JsonPathSourceSpan(source[start..offset], byteOffset: sourceOffset + start).trimmed()
            if (expression.text.isEmpty()) { failAt("Filter selector requires an expression", start) }
            validateJsonPathFilterSyntax(expression, budget)
            return JsonPathSelector(JsonPathSelectorKind.Filter, filter: expression)
        }
        if (source[offset] == b'*') { offset++; return JsonPathSelector(JsonPathSelectorKind.Wildcard) }
        if (source[offset] == b'\'' || source[offset] == b'\"') {
            return JsonPathSelector(JsonPathSelectorKind.Name, name: parseQuotedName())
        }
        let start = offset
        while (offset < source.size && source[offset] != b',' && source[offset] != b']') { offset++ }
        let span = JsonPathSourceSpan(source[start..offset], byteOffset: sourceOffset + start).trimmed()
        let raw = span.text
        if (raw.contains(":")) { return parseSlice(span, start) }
        try {
            JsonPathSelector(JsonPathSelectorKind.Index, index: parseJsonPathInteger(raw, start))
        } catch (_: Exception) {
            failAt("Invalid array index selector '${raw}'", start)
        }
    }

    private func parseQuotedName(): String {
        let start = offset
        if (let Some(end) <- jsonPathQuotedEnd(source, start)) {
            offset = end
            try {
                return decodeJsonPathQuoted(source[start..end])
            } catch (error: JsonException) {
                failAt("Invalid quoted member name: ${error.message}", start)
            }
        }
        failAt("Unterminated quoted member name", start)
    }

    private func parseSlice(span: JsonPathSourceSpan, startOffset: Int64): JsonPathSelector {
        let pieces = splitJsonPathSpans(span, b':')
        if (pieces.size < 2 || pieces.size > 3) { failAt("Invalid array slice", startOffset) }
        let start = parseOptionalInteger(pieces[0])
        let end = parseOptionalInteger(pieces[1])
        let step = if (pieces.size == 3) {
            match (parseOptionalInteger(pieces[2])) { case Some(value) => value; case None => 1 }
        } else { 1 }
        JsonPathSelector(JsonPathSelectorKind.Slice, start: start, end: end, step: step)
    }

    private func parseOptionalInteger(span: JsonPathSourceSpan): Option<Int64> {
        let token = span.trimmed()
        if (token.text.isEmpty()) { return None<Int64> }
        try { Some(parseJsonPathInteger(token.text, token.byteOffset)) }
        catch (_: Exception) { throw token.error("Invalid slice integer '${token.text}'") }
    }

    private func skipWhitespace(): Unit {
        while (offset < source.size && isJsonPathWhitespace(source[offset])) { offset++ }
    }

    private func fail(message: String): Nothing { failAt(message, offset) }
    private func failAt(message: String, position: Int64): Nothing {
        throw jsonPathError(message, source, expressionOffset: sourceOffset + position)
    }
}

private let JSON_PATH_EXACT_INTEGER_MAX: Int64 = 9007199254740991

private func parseJsonPathInteger(text: String, position: Int64): Int64 {
    if (text.isEmpty() || text.startsWith("+") || text == "-0" ||
        (text.size > 1 && text.startsWith("0")) || (text.size > 2 && text.startsWith("-0"))) {
        throw jsonPathError("Invalid integer '${text}'", text, expressionOffset: position)
    }
    let parsed = integer(text)
    if (parsed.next != text.size || parsed.value < -JSON_PATH_EXACT_INTEGER_MAX ||
        parsed.value > JSON_PATH_EXACT_INTEGER_MAX) {
        throw jsonPathError("Integer '${text}' exceeds the interoperable exact range", text,
            expressionOffset: position)
    }
    parsed.value
}



private func normalizeJsonPathIndex(index: Int64, size: Int64): Int64 { if (index < 0) { size + index } else { index } }
private func normalizeJsonPathSliceEndpoint(value: Option<Int64>, size: Int64,
    step: Int64, isStart: Bool): Int64 {
    match (value) {
        case None => if (step > 0) { if (isStart) { 0 } else { size } }
            else { if (isStart) { size - 1 } else { -1 } }
        case Some(raw) =>
            let resolved = if (raw < 0) { size + raw } else { raw }
            if (step > 0) {
                if (resolved < 0) { 0 } else if (resolved > size) { size } else { resolved }
            } else {
                if (resolved < 0) { -1 } else if (resolved >= size) { size - 1 } else { resolved }
            }
    }
}

private func appendNormalizedJsonPathName(base: String, name: String): String {
    "${base}[${jsonPathSingleQuotedName(name)}]"
}

// RFC 9535 section 2.7: member names are single-quoted, and control
// characters U+0000..U+001F cannot appear literally. They are written with the
// short escapes where one exists and \u00XX otherwise, so the emitted path
// parses back to the same member name.
private func jsonPathSingleQuotedName(name: String): String {
    let builder = StringBuilder("'")
    for (rune in name.toRuneArray()) {
        match (rune) {
            case r'\'' => builder.append("\\'")
            case r'\\' => builder.append("\\\\")
            case r'\b' => builder.append("\\b")
            case r'\u{000C}' => builder.append("\\f")
            case r'\n' => builder.append("\\n")
            case r'\r' => builder.append("\\r")
            case r'\t' => builder.append("\\t")
            case _ =>
                let code = UInt32(rune)
                if (code < 0x20u32) {
                    builder.append("\\u00")
                    builder.append(jsonPathHexDigit((code >> 4) & 0xFu32))
                    builder.append(jsonPathHexDigit(code & 0xFu32))
                } else { builder.append(rune) }
        }
    }
    builder.append("'")
    builder.toString()
}

private func jsonPathHexDigit(value: UInt32): String {
    match (value) {
        case 0u32 => "0"
        case 1u32 => "1"
        case 2u32 => "2"
        case 3u32 => "3"
        case 4u32 => "4"
        case 5u32 => "5"
        case 6u32 => "6"
        case 7u32 => "7"
        case 8u32 => "8"
        case 9u32 => "9"
        case 10u32 => "a"
        case 11u32 => "b"
        case 12u32 => "c"
        case 13u32 => "d"
        case 14u32 => "e"
        case _ => "f"
    }
}

// The returned byte position is just after the matching, unescaped quote.
func jsonPathQuotedEnd(source: String, start: Int64): Option<Int64> {
    let quoteByte = source[start]
    var escaped = false
    for (index in start + 1..source.size) {
        let current = source[index]
        if (!escaped && current == quoteByte) { return Some(index + 1) }
        escaped = !escaped && current == b'\\'
    }
    None<Int64>
}

func decodeJsonPathQuoted(raw: String): String {
    if (raw[0] == b'\"') { return JsonNode.parse(raw).asString() }
    let builder = StringBuilder("\"")
    let end = raw.size - 1
    var start: Int64 = 1
    var index = start
    // Copy untouched UTF-8 runs; the ASCII replacement bytes are code point boundaries.
    while (index < end) {
        let current = raw[index]
        let apostropheEscape = current == b'\\' && index + 1 < end && raw[index + 1] == b'\''
        if (current != b'\"' && !apostropheEscape) {
            index++
            continue
        }
        builder.append(raw[start..index])
        if (apostropheEscape) {
            builder.append("'")
            index += 2
        } else {
            builder.append("\\\"")
            index++
        }
        start = index
    }
    builder.append(raw[start..end])
    builder.append("\"")
    JsonNode.parse(builder.toString()).asString()
}

private func isJsonPathWhitespace(byte: Byte): Bool {
    byte == b' ' || byte == b'\t' || byte == b'\r' || byte == b'\n'
}


private func splitJsonPathSpans(span: JsonPathSourceSpan, separator: Byte): ArrayList<JsonPathSourceSpan> {
    let result = ArrayList<JsonPathSourceSpan>()
    var start: Int64 = 0
    var index: Int64 = 0
    while (index < span.text.size) {
        if (span.text[index] == separator) {
            result.add(span.slice(start, index))
            start = index + 1
        }
        index++
    }
    result.add(span.slice(start, span.text.size))
    result
}


private func validateJsonPathShorthandName(name: String, position: Int64): Unit {
    if (name.isEmpty()) { throw jsonPathError("Empty shorthand member name", name, expressionOffset: position) }
    let first = name[0]
    if (!((first >= b'A' && first <= b'Z') || (first >= b'a' && first <= b'z') || first == b'_' || first >= 0x80u8)) {
        throw jsonPathError("Invalid shorthand member name '${name}'", name, expressionOffset: position)
    }
    for (byte in unsafe { name.rawData() }) {
        if (!((byte >= b'A' && byte <= b'Z') || (byte >= b'a' && byte <= b'z') ||
            (byte >= b'0' && byte <= b'9') || byte == b'_' || byte >= 0x80u8)) {
            throw jsonPathError("Invalid shorthand member name '${name}'", name, expressionOffset: position)
        }
    }
}

