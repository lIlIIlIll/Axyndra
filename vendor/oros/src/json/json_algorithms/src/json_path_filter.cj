/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_algorithms

import oros.json.*

import std.collection.*

/**
 * Compile-time budget shared by every filter expression validated while
 * parsing one JSONPath (including nested queries inside function
 * arguments). Counts are per whole expression, matching the semantics of
 * JsonPathLimits.maxFilter* fields.
 */
class JsonPathFilterBudget {
    let maxBytes: Int64
    let maxOperators: Int64
    let maxDepth: Int64
    var operators: Int64 = 0
    var depth: Int64 = 0

    init(limits: JsonPathLimits) {
        maxBytes = limits.maxFilterExpressionBytes
        maxOperators = limits.maxFilterOperators
        maxDepth = limits.maxFilterDepth
    }

    func enterExpression(input: JsonPathSourceSpan): Unit {
        let size = input.text.size
        if (maxBytes > 0 && size > maxBytes) {
            throw input.error("JSONPath filter expression exceeds the ${maxBytes}-byte parse budget (got ${size})")
        }
    }

    func enterDepth(input: JsonPathSourceSpan): Unit {
        depth++
        if (maxDepth > 0 && depth > maxDepth) {
            throw input.error("JSONPath filter expression exceeds the ${maxDepth}-level parse depth budget")
        }
    }

    func exitDepth(): Unit { depth-- }

    func consumeOperator(input: JsonPathSourceSpan): Unit {
        operators++
        if (maxOperators > 0 && operators > maxOperators) {
            throw input.error("JSONPath filter expression exceeds the ${maxOperators}-operator parse budget")
        }
    }
}

func validateJsonPathFilterSyntax(expression: JsonPathSourceSpan, budget: JsonPathFilterBudget): Unit {
    budget.enterExpression(expression)
    budget.enterDepth(expression)
    let span = stripJsonPathParentheses(expression)
    let text = span.text
    match (findJsonPathTopLevelOperator(text, "||")) {
        case Some(index) =>
            budget.consumeOperator(expression)
            validateJsonPathFilterSyntax(span.slice(0, index), budget)
            validateJsonPathFilterSyntax(span.slice(index + 2, text.size), budget)
            budget.exitDepth()
            return
        case None => ()
    }
    match (findJsonPathTopLevelOperator(text, "&&")) {
        case Some(index) =>
            budget.consumeOperator(expression)
            validateJsonPathFilterSyntax(span.slice(0, index), budget)
            validateJsonPathFilterSyntax(span.slice(index + 2, text.size), budget)
            budget.exitDepth()
            return
        case None => ()
    }
    if (text.startsWith("!")) {
        budget.consumeOperator(expression)
        validateJsonPathFilterSyntax(span.slice(1, text.size), budget)
        budget.exitDepth()
        return
    }
    for (op in ["==", "!=", "<=", ">=", "<", ">"]) {
        match (findJsonPathTopLevelOperator(text, op)) {
            case Some(index) =>
                validateJsonPathValue(span.slice(0, index), budget)
                validateJsonPathValue(span.slice(index + op.size, text.size), budget)
                budget.exitDepth()
                return
            case None => ()
        }
    }
    validateJsonPathLogicalAtom(span, budget)
    budget.exitDepth()
}

private func validateJsonPathLogicalAtom(input: JsonPathSourceSpan, budget: JsonPathFilterBudget): Unit {
    let value = input.text
    if (isJsonPathSubquery(value)) {
        // F2: a logical atom is an existence test over a query; the query
        // itself must be syntactically valid at parse time, not only when
        // execution happens to evaluate it.
        parseJsonPathSubquery(input, budget)
        return
    }
    if (value.startsWith("match(") || value.startsWith("search(")) {
        validateJsonPathFunctionCall(input, true, budget)
        return
    }
    throw input.error("Filter literals and value-returning functions must be compared")
}

private func validateJsonPathValue(input: JsonPathSourceSpan, budget: JsonPathFilterBudget,
    functionArgument!: Bool = false): Unit {
    let operand = input.trimmed()
    let value = operand.text
    if (isJsonPathSubquery(value)) {
        if (!parseJsonPathSubquery(operand, budget).isSingular()) {
            throw operand.error("A query used as a value must be singular")
        }
        return
    }
    for (name in ["length", "count", "value"]) {
        if (value.startsWith(name + "(")) {
            // Count recursion through function arguments without charging a leaf operand.
            if (functionArgument) { budget.enterDepth(operand) }
            try {
                validateJsonPathFunctionCall(operand, false, budget)
            } finally {
                if (functionArgument) { budget.exitDepth() }
            }
            return
        }
    }
    if (value.startsWith("match(") || value.startsWith("search(")) {
        throw operand.error("Logical function results cannot be used as values")
    }
    try {
        let _ = parseJsonPathFilterLiteral(operand)
    } catch (_: JsonException) {
        throw operand.error("Invalid filter literal '${value}'")
    }
}

private func validateJsonPathFunctionCall(input: JsonPathSourceSpan, logical: Bool,
    budget: JsonPathFilterBudget): Unit {
    let text = input.text
    let open = text.indexOf("(").getOrThrow({ => input.error("Invalid function") })
    if (!text.endsWith(")")) { throw input.error("Unterminated function") }
    let name = text[0..open]
    let args = splitJsonPathArguments(input.slice(open + 1, text.size - 1))
    let expected = if (name == "match" || name == "search") { 2 } else { 1 }
    if (args.size != expected || (args.size == 1 && args[0].text.isEmpty())) {
        throw input.error("${name}() expects ${expected} argument(s)")
    }
    if (logical != (name == "match" || name == "search")) {
        throw input.error("Function ${name} has the wrong result type here")
    }
    if (name == "count" || name == "value") {
        let argument = args[0]
        if (!isJsonPathSubquery(argument.text)) {
            throw argument.error("${name}() requires a query argument")
        }
        // F2: function arguments carrying queries must be syntactically
        // valid at parse time as well.
        parseJsonPathSubquery(argument, budget)
        return
    }
    for (argument in args) {
        validateJsonPathValue(argument, budget, functionArgument: true)
    }
}

private func isJsonPathSubquery(text: String): Bool {
    text.startsWith("@") || text.startsWith("$")
}

private func parseJsonPathSubquery(input: JsonPathSourceSpan, budget: JsonPathFilterBudget): JsonPath {
    JsonPathParser(input, budget).parse(allowRelativeRoot: true)
}

private func requireCompleteJsonPathLiteral(input: JsonPathSourceSpan): Unit {
    if (let Some(end) <- jsonPathQuotedEnd(input.text, 0) && end == input.text.size) { return }
    throw input.error("Expected one complete quoted filter literal")
}

private func parseJsonPathFilterLiteral(input: JsonPathSourceSpan): JsonNode {
    let text = input.text
    if (text.startsWith("'")) {
        requireCompleteJsonPathLiteral(input)
        return JsonNode.string(decodeJsonPathQuoted(text))
    }
    JsonNode.parse(text, config: JsonReadOptions())
}

func evaluateJsonPathFilter(expression: JsonPathSourceSpan, current: JsonValueView, root: JsonValueView,
    work: JsonPathWork): Bool {
    // F1: every logical unit of work (operator, comparison, or atom) is
    // accounted against the run-time operation budget, independent of the
    // per-candidate-node filter step counter.
    work.filterOperation()
    let span = stripJsonPathParentheses(expression)
    let text = span.text
    match (findJsonPathTopLevelOperator(text, "||")) {
        case Some(index) => return evaluateJsonPathFilter(span.slice(0, index), current, root, work) ||
            evaluateJsonPathFilter(span.slice(index + 2, text.size), current, root, work)
        case None => ()
    }
    match (findJsonPathTopLevelOperator(text, "&&")) {
        case Some(index) => return evaluateJsonPathFilter(span.slice(0, index), current, root, work) &&
            evaluateJsonPathFilter(span.slice(index + 2, text.size), current, root, work)
        case None => ()
    }
    if (text.startsWith("!")) {
        return !evaluateJsonPathFilter(span.slice(1, text.size), current, root, work)
    }
    for (op in ["==", "!=", "<=", ">=", "<", ">"]) {
        match (findJsonPathTopLevelOperator(text, op)) {
            case Some(index) =>
                let left = evaluateJsonPathOperand(span.slice(0, index), current, root, work)
                let right = evaluateJsonPathOperand(span.slice(index + op.size, text.size), current, root, work)
                return compareJsonPathOperands(left, right, op, work)
            case None => ()
        }
    }
    let value = evaluateJsonPathOperand(span, current, root, work)
    if (text.startsWith("match(") || text.startsWith("search(")) {
        return value.size == 1 && value[0].asBool()
    }
    !value.isEmpty()
}

private func evaluateJsonPathOperand(expression: JsonPathSourceSpan, current: JsonValueView,
    root: JsonValueView, work: JsonPathWork): ArrayList<JsonValueView> {
    let span = expression.trimmed()
    let text = span.text
    if (isJsonPathSubquery(text)) {
        let start = if (text.startsWith("@")) { current } else { root }
        work.enterSubquery()
        try {
            return parseJsonPathSubquery(span, JsonPathFilterBudget(work.limits)).collectValuesWithWork(start, root, work)
        } finally {
            work.leaveSubquery()
        }
    }
    for (functionName in ["length", "count", "value", "match", "search"]) {
        if (text.startsWith(functionName + "(") && text.endsWith(")")) {
            return evaluateJsonPathFunction(functionName,
                span.slice(functionName.size + 1, text.size - 1), current, root, work)
        }
    }
    let result = ArrayList<JsonValueView>()
    try {
        result.add(parseJsonPathFilterLiteral(span))
    } catch (_: JsonException) {
        throw span.error("Invalid filter operand '${text}'")
    }
    result
}

private func evaluateJsonPathFunction(name: String, arguments: JsonPathSourceSpan,
    current: JsonValueView, root: JsonValueView, work: JsonPathWork): ArrayList<JsonValueView> {
    let result = ArrayList<JsonValueView>()
    let args = splitJsonPathArguments(arguments)
    match (name) {
        case "length" =>
            if (args.size != 1) { throw arguments.error("length() expects one argument") }
            let values = evaluateJsonPathOperand(args[0], current, root, work)
            if (values.size == 1) {
                match (values[0].kind()) {
                    case JsonKind.String => result.add(JsonNode.int64(values[0].asString().toRuneArray().size))
                    case JsonKind.Array | JsonKind.Object => result.add(JsonNode.int64(values[0].size()))
                    case _ => ()
                }
            }
        case "count" =>
            if (args.size != 1) { throw arguments.error("count() expects one argument") }
            result.add(JsonNode.int64(evaluateJsonPathOperand(args[0], current, root, work).size))
        case "value" =>
            if (args.size != 1) { throw arguments.error("value() expects one argument") }
            let values = evaluateJsonPathOperand(args[0], current, root, work)
            if (values.size == 1) { result.add(values[0]) }
        case "match" | "search" =>
            if (args.size != 2) { throw arguments.error("${name}() expects two arguments") }
            let values = evaluateJsonPathOperand(args[0], current, root, work)
            let patterns = evaluateJsonPathOperand(args[1], current, root, work)
            var matched = false
            if (values.size == 1 && patterns.size == 1) {
                if (values[0].kind() == JsonKind.String && patterns[0].kind() == JsonKind.String) {
                    matched = jsonPathRegexMatches(patterns[0].asString(), values[0].asString(),
                        name == "match", work)
                }
            }
            result.add(JsonNode.boolean(matched))
        case _ => ()
    }
    result
}

private func jsonPathRegexMatches(pattern: String, value: String,
    full: Bool, work: JsonPathWork): Bool {
    match (work.regex(pattern)) {
        case Some(regex) => regex.find(value, work.regexBudget, full: full)
        case None => false
    }
}

// Structural equality is charged from the same filter-operation budget that
// already bounds this evaluation, so one comparison cannot walk an unbounded
// subtree for one operator charge. `JsonPathLimits.unlimited` disables every
// Path budget, so the comparator's depth policy must follow the caller's
// maxDepth instead of imposing a default cap; unlimited traversal is
// stack-safe because the comparator walks explicit frames.
private func jsonPathNodesEquivalent(left: JsonValueView, right: JsonValueView,
    work: JsonPathWork): Bool {
    jsonNodesEquivalent(left, right, JsonValueComparisonWork(maxDepth: work.limits.maxDepth,
        depthCode: "work_limit_exceeded", charge: { => work.filterOperation() }))
}

private func compareJsonPathOperands(left: ArrayList<JsonValueView>, right: ArrayList<JsonValueView>,
    op: String, work: JsonPathWork): Bool {
    if (left.size != 1 || right.size != 1) {
        if (left.isEmpty() && right.isEmpty()) { return op == "==" || op == "<=" || op == ">=" }
        return op == "!="
    }
    let a = left[0]; let b = right[0]
    if (op == "==") { return jsonPathNodesEquivalent(a, b, work) }
    if (op == "!=") { return !jsonPathNodesEquivalent(a, b, work) }
    let kind = a.kind()
    if (kind != b.kind()) { return false }
    if (kind == JsonKind.Number) { return compareJsonPathOrdering(compareJsonNumberViews(a, b), op) }
    // Strict ordering only exists for numbers and strings. The non-strict
    // operators include equality, including structurally equal containers.
    if (kind != JsonKind.String) {
        return (op == "<=" || op == ">=") && jsonPathNodesEquivalent(a, b, work)
    }
    let x = a.asString()
    let y = b.asString()
    if (op == "<") { x < y }
    else if (op == ">") { x > y }
    else if (op == "<=") { x <= y }
    else { x >= y }
}

private func compareJsonPathOrdering(ordering: Ordering, op: String): Bool {
    match (ordering) {
        case Ordering.LT => op == "<" || op == "<="
        case Ordering.EQ => op == "<=" || op == ">="
        case Ordering.GT => op == ">" || op == ">="
    }
}

private func findJsonPathTopLevelOperator(text: String, op: String): Option<Int64> {
    var depth: Int64 = 0; var quoteByte: Byte = 0; var escaped = false; var index: Int64 = 0
    let lastStart = text.size - op.size
    while (index <= lastStart) {
        let current = text[index]
        if (quoteByte != 0) {
            if (!escaped && current == quoteByte) { quoteByte = 0 }
            if (!escaped && current == b'\\') { escaped = true } else { escaped = false }
        } else if (current == b'\'' || current == b'\"') { quoteByte = current
        } else if (current == b'(' || current == b'[') { depth++
        } else if (current == b')' || current == b']') { depth--
        } else if (depth == 0 && current == op[0]) {
            // Compare bytes: a mismatching operator candidate can end inside a code point.
            var length: Int64 = 1
            while (length < op.size && text[index + length] == op[length]) { length++ }
            if (length == op.size) { return Some(index) }
        }
        index++
    }
    None<Int64>
}

private func stripJsonPathParentheses(input: JsonPathSourceSpan): JsonPathSourceSpan {
    var result = input.trimmed()
    while (result.text.size >= 2 && result.text.startsWith("(") && result.text.endsWith(")") &&
        jsonPathParenthesesEncloseWhole(result.text)) {
        result = result.slice(1, result.text.size - 1).trimmed()
    }
    result
}

private func jsonPathParenthesesEncloseWhole(text: String): Bool {
    var depth: Int64 = 0; var quoteByte: Byte = 0; var escaped = false
    for (index in 0..text.size) {
        let current = text[index]
        if (quoteByte != 0) {
            if (!escaped && current == quoteByte) { quoteByte = 0 }
            if (!escaped && current == b'\\') { escaped = true } else { escaped = false }
        } else if (current == b'\'' || current == b'\"') { quoteByte = current
        } else if (current == b'(') { depth++
        } else if (current == b')') { depth--; if (depth == 0 && index != text.size - 1) { return false } }
    }
    depth == 0
}

private func splitJsonPathArguments(input: JsonPathSourceSpan): ArrayList<JsonPathSourceSpan> {
    let text = input.text
    let result = ArrayList<JsonPathSourceSpan>()
    var depth: Int64 = 0; var quoteByte: Byte = 0
    var escaped = false; var start: Int64 = 0; var index: Int64 = 0
    while (index < text.size) {
        let current = text[index]
        if (quoteByte != 0) {
            if (!escaped && current == quoteByte) { quoteByte = 0 }
            if (!escaped && current == b'\\') { escaped = true } else { escaped = false }
        } else if (current == b'\'' || current == b'\"') { quoteByte = current
        } else if (current == b'(' || current == b'[') { depth++
        } else if (current == b')' || current == b']') { depth--
        } else if (current == b',' && depth == 0) {
            result.add(input.slice(start, index).trimmed())
            start = index + 1
        }
        index++
    }
    result.add(input.slice(start, text.size).trimmed())
    result
}
