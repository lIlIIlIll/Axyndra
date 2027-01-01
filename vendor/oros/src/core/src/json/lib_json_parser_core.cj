/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros.json

import oros.io.Reader
import oros.serialization.LimitError
import oros.serialization.number_lexing.{NumberStep, NumberSyntax}
import std.collection.ArrayList

// Empty literal denotes an in-range integer; an empty token cannot parse.
struct ScannedNumber {
    ScannedNumber(let integer: Int64, let literal: String) {}
}

struct JsonCaptureBudget {
    JsonCaptureBudget(let start: Int64, let limit: Int64) {}

    func remaining(position: Int64): Int64 { limit - (position - start) }
}

class ValueSourceError <: Exception {
    ValueSourceError(let original: JsonException) { super(original.message) }
}

private struct IntegerWindow {
    IntegerWindow(let value: Int64, let width: Int64) {}
}

// Opportunistic integer prefix: no cursor movement unless the entire token
// fits and its delimiter (or real EOF) is visible. All other cases are left
// to NumberSyntax, which owns diagnostics and fragmented-token handling.
@OverflowWrapping
private func tryIntegerWindow(data: Array<Byte>, begin: Int64, end: Int64, eof: Bool,
    maxBytes: Int64, accumulate!: Bool = true): Option<IntegerWindow> {
    if (begin == end) { return None }
    let negative = data[begin] == b'-'
    let start = if (negative) { begin + 1 } else { begin }
    if (start == end || maxBytes <= start - begin) { return None }
    let available = min(end - start, maxBytes - (start - begin))
    let first = data[start]
    if (first < b'0' || first > b'9') { return None }
    var position = start + 1
    var value = -Int64(first - b'0')
    if (first != b'0') {
        if (accumulate) {
            // All 18-digit magnitudes fit Int64. Only the 19th digit needs
            // a range check; a wider coefficient goes through NumberSyntax.
            let shortEnd = start + min(available, 18)
            while (position < shortEnd) {
                let byte = data[position]
                if (byte < b'0' || byte > b'9') { break }
                value = value * 10 - Int64(byte - b'0')
                position++
            }
            if (position - start == 18 && position < start + available) {
                let byte = data[position]
                if (byte >= b'0' && byte <= b'9') {
                    let digit = Int64(byte - b'0')
                    let lastDigit: Int64 = if (negative) { 8 } else { 7 }
                    if (value < -922337203685477580 || (value == -922337203685477580 && digit > lastDigit)) {
                        return None
                    }
                    value = value * 10 - digit
                    position++
                }
            }
        } else {
            let limit = start + available
            while (position < limit) {
                let byte = data[position]
                if (byte < b'0' || byte > b'9') { break }
                position++
            }
        }
    }
    if (position == end) {
        if (!eof) { return None }
    } else {
        let next = data[position]
        if ((next >= b'0' && next <= b'9') || next == b'.' || next == b'e' || next == b'E') { return None }
    }
    Some(IntegerWindow(if (negative) { value } else { -value }, position - begin))
}

private func min(a: Int64, b: Int64): Int64 { if (a < b) { a } else { b } }

// Grammar operations inspect a concrete byte window. Only refill calls the
// borrowed Reader; memory input never uses virtual cursor dispatch.
class InputCursor {
    private let data: Array<Byte>
    private let size: Int64
    private let sourceText: Option<String>
    private let readConfig: JsonReadOptions
    private let boundedValueDocument: Bool
    private let input: Option<Reader>
    let streaming: Bool
    private var index: Int64 = 0
    private var end: Int64
    private var windowOffset: Int64 = 0
    private var reachedEnd: Bool
    private var line: Int64 = 1
    private var lineStart: Int64 = 0
    private var previousLineStart: Int64 = 0
    private var valueBudgetStart: Int64 = -1
    private var valueBudgetLimit: Int64 = 0
    private var valueBudgetActive: Bool = false
    private var captureBudget: Option<JsonCaptureBudget> = None

    init(data: Array<Byte>, config!: JsonReadOptions = JsonReadOptions.defaults, preflight!: Bool = true,
        start!: Int64 = 0) {
        this.data = data
        size = data.size
        index = start
        end = size
        sourceText = None
        readConfig = config
        boundedValueDocument = false
        input = None
        streaming = false
        reachedEnd = true
        if (preflight) { validateJsonResourceLimits(data, config) }
    }

    init(text: String, config!: JsonReadOptions = JsonReadOptions.defaults, valueDocument!: Bool = false) {
        data = unsafe { text.rawData() }
        size = data.size
        end = if (valueDocument) { min(size, config.maxInputBytes) } else { size }
        sourceText = Some(text)
        readConfig = config
        boundedValueDocument = valueDocument
        input = None
        streaming = false
        reachedEnd = end == size
        if (!valueDocument) { validateJsonResourceLimits(data, config) }
    }

    init(input: Reader, bufferSize!: Int64 = 4096, config!: JsonReadOptions = JsonReadOptions.defaults,
        valueDocument!: Bool = false) {
        data = Array<Byte>(bufferSize, repeat: 0)
        size = data.size
        end = 0
        sourceText = None
        readConfig = config
        boundedValueDocument = valueDocument
        this.input = Some(input)
        streaming = true
        reachedEnd = false
    }

    func hasMore(): Bool {
        if (index < end) { return true }
        if (reachedEnd) { return false }
        if (let Some(reader) <- input) { return refill(reader) }
        throw LimitError("input", "JSON document exceeds ${readConfig.maxInputBytes} bytes")
    }

    func peek(): Byte { data[index] }

    func peekOrEnd(): Int16 {
        if (index >= end && !hasMore()) { return -1 }
        Int16(data[index])
    }

    func consume(): Byte {
        let value = data[index]
        index++
        if (value == b'\n' && streaming) {
            previousLineStart = lineStart
            lineStart = position()
            line++
        }
        value
    }

    func position(): Int64 { windowOffset + index }
    func config(): JsonReadOptions { readConfig }
    func valueProfile(): Bool { boundedValueDocument }

    func lineAt(offset: Int64): Int64 {
        if (!streaming) { return jsonLineFromUtf8Bytes(data, offset) }
        let current = position()
        if (offset < previousLineStart || offset > windowOffset + end) { return -1 }
        if (offset < lineStart) { return line - 1 }
        var result = line
        if (offset > current) {
            for (i in index..offset - windowOffset) {
                if (data[i] == b'\n') { result++ }
            }
        }
        result
    }

    func columnAt(offset: Int64): Int64 {
        if (!streaming) { return jsonColumnFromUtf8Bytes(data, offset) }
        let current = position()
        if (offset < previousLineStart || offset > windowOffset + end) { return -1 }
        if (offset < lineStart) { return offset - previousLineStart + 1 }
        var column = offset - lineStart + 1
        if (offset > current) {
            for (i in index..offset - windowOffset) {
                if (data[i] == b'\n') { column = offset - windowOffset - i }
            }
        }
        column
    }

    private func readIntegerWindow(maxBytes: Int64, accumulate!: Bool = true): Option<Int64> {
        if (let Some(token) <- tryIntegerWindow(data, index, end, reachedEnd, maxBytes, accumulate: accumulate)) {
            index += token.width
            return Some(token.value)
        }
        None
    }

    // The reader has checked the comma and charged the item. Never refill or
    // advance on a miss: the ordinary reader still owns the entire prefix.
    func tryValueArrayInteger(first: Bool, maxBytes: Int64): Option<Int64> {
        let start = if (first) { index } else { index + 1 }
        if (let Some(token) <- tryIntegerWindow(data, start, end, reachedEnd, maxBytes)) {
            let after = start + token.width
            if (after < end && (data[after] == b',' || data[after] == b']')) {
                index = after
                return Some(token.value)
            }
        }
        None
    }

    public func beginValueBudget(limit: Int64): Unit {
        valueBudgetStart = position()
        valueBudgetLimit = limit
        valueBudgetActive = limit > 0
    }

    public func endValueBudget(): Unit {
        valueBudgetActive = false
    }

    public func isValueBudgetActive(): Bool {
        valueBudgetActive
    }

    func setCaptureBudget(budget: Option<JsonCaptureBudget>): Option<JsonCaptureBudget> {
        let previous = captureBudget
        captureBudget = budget
        previous
    }

    func hasByteBudget(): Bool { valueBudgetActive || captureBudget.isSome() }

    private func bufferedRoom(): Int64 {
        let offset = position()
        let room = if (valueBudgetActive) { valueBudgetLimit - (offset - valueBudgetStart) } else { Int64.Max }
        if (let Some(budget) <- captureBudget) { return min(room, budget.remaining(offset)) }
        room
    }

    public func consumeJsonByte(): Byte {
        if (let Some(budget) <- captureBudget) {
            if (budget.remaining(position()) <= 0) {
                throw jsonResourceLimitException(this,
                    "JSON value exceeds ${budget.limit} bytes",
                    "buffered_value_too_large", position())
            }
        }
        let value = consume()
        if (valueBudgetActive && position() - valueBudgetStart > valueBudgetLimit) {
            throw jsonResourceLimitException(this,
                "JSON value exceeds ${valueBudgetLimit} bytes",
                "buffered_value_too_large", valueBudgetStart + valueBudgetLimit)
        }
        value
    }

    public func skipJsonWhitespace(): Unit {
        if (!hasByteBudget() && !boundedValueDocument && !streaming) {
            skipSpacesFast()
            return
        }
        while (hasMore()) {
            match (peek()) {
                case b' ' | b'\n' | b'\r' | b'\t' => consumeJsonByte()
                case _ => return
            }
        }
    }

    // Only commit entries with a visible array separator. The ordinary
    // walker handles the first unproven entry at its original byte offset.
    func consumeMemoryIntegerArrayPrefix(items: Option<ArrayList<JsonNode>>): Bool {
        if (streaming || hasByteBudget()) { return false }
        let accumulate = items.isSome()
        var position = index
        while (position < end) {
            if (let Some(token) <- tryIntegerWindow(data, position, end, reachedEnd, Int64.Max,
                accumulate: accumulate)) {
                let after = position + token.width
                if (after == end) { break }
                let separator = data[after]
                if (separator != b']' && separator != b',') { break }
                if (let Some(array) <- items) { array.add(JsonIntValue(token.value)) }
                position = after + 1
                if (separator == b']') { index = position; return true }
            } else { break }
        }
        if (position != index) {
            index = position
            skipJsonWhitespace()
        }
        false
    }

    public func readJsonNumberLiteral(): String {
        scanNumber(literalOnly: true).literal
    }

    public func skipJsonNumberLiteral(): Unit {
        if (!streaming) {
            if (readIntegerWindow(bufferedRoom(), accumulate: false).isSome()) { return }
        }
        var syntax = NumberSyntax()
        while (hasMore()) {
            match (syntax.accept(peek())) {
                case NumberStep.End => break
                case NumberStep.Invalid => failJson("Invalid JSON number")
                case NumberStep.Accepted => let _ = consumeJsonByte()
            }
        }
        if (!syntax.isComplete) { failJson("Incomplete JSON number") }
    }

    // Accumulate plain integers in negative space through the final delimiter,
    // including across refills. Expose text only if requested, fractional or wide.
    public func scanNumber(maxBytes!: Int64 = Int64.Max, literalOnly!: Bool = false,
        preserveNegativeZero!: Bool = false): ScannedNumber {
        if (!literalOnly && !hasByteBudget()) {
            let start = index
            if (let Some(value) <- readIntegerWindow(maxBytes)) {
                return ScannedNumber(value,
                    if (preserveNegativeZero && value == 0 && data[start] == b'-') { "-0" } else { "" })
            }
        }
        var syntax = NumberSyntax()
        var literal = if (literalOnly) { Some(StringBuilder()) } else { None<StringBuilder> }
        var count: Int64 = 0
        var intValue: Int64 = 0
        var negative = false
        while (hasMore()) {
            let byte = peek()
            match (syntax.accept(byte)) {
                case NumberStep.End => break
                case NumberStep.Invalid => failJson("Invalid JSON number")
                case NumberStep.Accepted => ()
            }
            if (count == maxBytes) { throw LimitError("number", "JSON number exceeds ${maxBytes} bytes") }
            consumeJsonByte()
            if (let Some(builder) <- literal) {
                builder.append(Rune(byte))
            } else if (count == 0 && byte == b'-') {
                negative = true
            } else {
                let digit = Int64(byte) - Int64(b'0')
                let lower = if (negative) { Int64.Min } else { -Int64.Max }
                if (digit < 0 || digit > 9 || intValue < (lower + digit) / 10) {
                    let builder = StringBuilder()
                    if (negative) {
                        builder.append(if (intValue == 0) { "-0" } else { intValue.toString() })
                    } else {
                        builder.append((-intValue).toString())
                    }
                    builder.append(Rune(byte))
                    literal = Some(builder)
                } else {
                    intValue = intValue * 10 - digit
                }
            }
            count++
        }
        if (!syntax.isComplete) { failJson("Incomplete JSON number") }
        match (literal) {
            case Some(builder) => ScannedNumber(0, builder.toString())
            case None =>
                ScannedNumber(if (negative) { intValue } else { -intValue },
                    if (preserveNegativeZero && negative && intValue == 0) { "-0" } else { "" })
        }
    }

    public func readJsonString(valueTextLimit!: Int64 = Int64.Max): String {
        let configLimit = readConfig.maxStringBytes
        let usesConfigLimit = valueTextLimit == Int64.Max || (configLimit > 0 && valueTextLimit >= configLimit)
        if (!hasByteBudget() && !valueProfile() && usesConfigLimit) {
            let simple = if (streaming) { tryParseSimpleAsciiStringWindow() } else { tryParseSimpleString() }
            if (let Some(value) <- simple) { return value }
        }
        let builder = StringBuilder()
        scanJsonString(Some(builder), valueTextLimit: valueTextLimit)
        builder.toString()
    }

    public func skipJsonString(): Unit { scanJsonString(None) }

    private func scanJsonString(builder: Option<StringBuilder>, valueTextLimit!: Int64 = Int64.Max): Unit {
        expectJsonByte(b'"')
        var decodedBytes: Int64 = 0
        if (builder.isNone() && !streaming && !boundedValueDocument && !hasByteBudget()) {
            // Leave the first over-limit byte to the normal error and offset checks.
            let start = index
            index = jsonPlainAsciiEnd(data, start, start + min(end - start, readConfig.maxStringBytes))
            decodedBytes = index - start
        }
        while (hasMore()) {
            let start = position()
            let current = consumeJsonByte()
            if (current == b'"') { return }
            let (rune, width) = if (current == b'\\') {
                readEscapedRune(start)
            } else if (current < 0x80) {
                if (current < 0x20) { failJsonAt("Unescaped control character in string literal", start) }
                (Rune(current), 1)
            } else {
                let rune = decodeJsonUtf8Rune(current, start, used: decodedBytes, valueTextLimit: valueTextLimit)
                (rune, position() - start)
            }
            requireDecodedRoom(decodedBytes, width, start, valueTextLimit: valueTextLimit)
            if (let Some(out) <- builder) { out.append(rune) }
            decodedBytes += width
        }
        failJson(if (valueProfile()) { "unterminated string" } else { "Unterminated string literal" })
    }

    private func readEscapedRune(start: Int64): (Rune, Int64) {
        if (!hasMore()) { failJson("Unexpected end of escape sequence") }
        let escaped = consumeJsonByte()
        match (escaped) {
            case b'"' => (r'"', 1)
            case b'\\' => (r'\\', 1)
            case b'/' => (r'/', 1)
            case b'b' => (r'\b', 1)
            case b'f' => (r'\f', 1)
            case b'n' => (r'\n', 1)
            case b'r' => (r'\r', 1)
            case b't' => (r'\t', 1)
            case b'u' => readJsonUnicodeEscape()
            case _ => failJsonAt("Unsupported escape sequence", if (valueProfile()) { start + 1 } else { start })
        }
    }

    private func requireDecodedRoom(used: Int64, width: Int64, start: Int64,
        valueTextLimit!: Int64 = Int64.Max): Unit {
        let maximum = config().maxStringBytes
        if (valueTextLimit < maximum && width > valueTextLimit - used) {
            throw LimitError("text", "string longer than ${valueTextLimit} bytes")
        }
        if (width > maximum - used) {
            throw jsonResourceLimitException(this,
                "JSON string exceeds ${maximum} decoded UTF-8 bytes", "string_too_large", start)
        }
    }

    public func readJsonUnicodeEscape(): (Rune, Int64) {
        let start = position()
        let value = readJsonUnicodeEscapeValue(start)
        if (isJsonHighSurrogate(value)) {
            let pair = position()
            if (!hasMore() || peek() != b'\\') { failSurrogate(start, pair) }
            consumeJsonByte()
            if (!hasMore() || peek() != b'u') { failSurrogate(start, pair) }
            consumeJsonByte()
            let low = readJsonUnicodeEscapeValue(position(), lowSurrogate: valueProfile())
            if (!isJsonLowSurrogate(low)) { failSurrogate(start, pair) }
            return (Rune(combineJsonSurrogates(value, low)), 4)
        }
        if (isJsonLowSurrogate(value)) {
            failSurrogate(start, position())
        }
        (Rune(UInt32(value)), jsonUtf8ByteCount(value))
    }

    private func failSurrogate(start: Int64, current: Int64): Nothing {
        failJsonAt("Invalid unicode surrogate pair", if (valueProfile()) { current } else { start })
    }

    public func decodeJsonUtf8Rune(first: Byte, start: Int64, used!: Int64 = 0,
        valueTextLimit!: Int64 = Int64.Max): Rune {
        let (width, minSecond, maxSecond) = match {
            case first == 0xE0 => (3, 0xA0u8, 0xBFu8)
            case first == 0xED => (3, 0x80u8, 0x9Fu8)
            case first == 0xF0 => (4, 0x90u8, 0xBFu8)
            case first == 0xF4 => (4, 0x80u8, 0x8Fu8)
            case first >= 0xC2 && first <= 0xDF => (2, 0x80u8, 0xBFu8)
            case first >= 0xE1 && first <= 0xEF => (3, 0x80u8, 0xBFu8)
            case first >= 0xF1 && first <= 0xF3 => (4, 0x80u8, 0xBFu8)
            case _ => failJsonAt("Invalid UTF-8 lead byte", start)
        }
        requireDecodedRoom(used, width, start, valueTextLimit: valueTextLimit)
        var scalar = UInt32(first) & (0x7Fu32 >> width)
        for (index in 1..width) {
            let fault = if (valueProfile()) { position() } else { start }
            if (!hasMore()) { failJsonAt("Truncated UTF-8 sequence", fault) }
            let byte = peek()
            let minimum = if (index == 1) { minSecond } else { 0x80u8 }
            let maximum = if (index == 1) { maxSecond } else { 0xBFu8 }
            if (byte < minimum || byte > maximum) { failJsonAt("Invalid UTF-8 continuation byte", fault) }
            scalar = (scalar << 6) | UInt32(byte & 0x3F)
            consumeJsonByte()
        }
        Rune(scalar)
    }


    func expectJsonByte(value: Byte): Unit {
        if (!hasMore() || peek() != value) { failJson("Unexpected token") }
        consumeJsonByte()
    }

    private func readJsonUnicodeEscapeValue(start: Int64, lowSurrogate!: Bool = false): Int64 {
        var value: Int64 = 0
        for (index in 0..4) {
            if (!hasMore()) { failJsonAt("Incomplete unicode escape", start) }
            let digit = jsonHexValue(peek())
            if (lowSurrogate && ((index == 0 && digit != 0xD) || (index == 1 && digit < 0xC))) {
                failJson("Invalid low surrogate")
            }
            value = value * 16 + digit
            consumeJsonByte()
        }
        value
    }

    private func jsonHexValue(value: Byte): Int64 {
        match {
            case value >= b'0' && value <= b'9' => Int64(value - b'0')
            case value >= b'a' && value <= b'f' => Int64(value - b'a') + 10
            case value >= b'A' && value <= b'F' => Int64(value - b'A') + 10
            case _ => failJson("Invalid unicode escape")
        }
    }

    private func failJson(message: String): Nothing {
        failJsonAt(message, position())
    }

    private func failJsonAt(message: String, offset: Int64): Nothing { failAt(message, offset) }


    public func skipSpacesFast(): Unit {
        while (index < end) {
            match (data[index]) {
                case b' ' | b'\n' | b'\r' | b'\t' => index++
                case _ => return
            }
        }
    }

    public func expectByteFast(value: Byte): Unit {
        if (index >= size || data[index] != value) {
            fail("Unexpected token")
        }
        index++
    }

    public func tryParseSimpleString(): Option<String> {
        let quotePosition = index
        expectByteFast(b'"')
        let start = index
        let limit = readConfig.maxStringBytes
        let end = if (limit > 0 && limit < size - start) { start + limit } else { size }
        while (index < end) {
            let current = data[index]
            if (current == b'"') {
                index++
                return Some(stringFromUtf8Range(start, index - 1))
            }
            if (current == b'\\') {
                index = quotePosition
                return None<String>
            }
            if (current < 0x20) {
                failAt("Unescaped control character in string literal", index)
            }
            index++
        }
        if (index < size) {
            if (data[index] == b'"') {
                index++
                return Some(stringFromUtf8Range(start, end))
            }
            index = quotePosition
            return None<String>
        }
        fail("Unterminated string literal")
    }


    private func rejectLeadingZero(): Unit {
        if (index < size && data[index] >= b'0' && data[index] <= b'9') {
            fail("Leading zeroes are not allowed in JSON numbers")
        }
    }

    private func requireDigit(message: String): Unit {
        if (index >= size || data[index] < b'0' || data[index] > b'9') {
            fail(message)
        }
    }

    public func parseNameIdFast(candidates: Array<String>): Int64 {
        expectByteFast(b'"')
        var active = initialNameMatchMask(candidates.size)
        var nameIndex: Int64 = 0
        while (index < size) {
            let current = data[index]
            index++
            if (current == b'"') {
                if (active == 0u64) {
                    return -1
                }
                for (candidateIndex in 0..candidates.size) {
                    if (((active & nameMatchBit(candidateIndex)) != 0u64) && candidates[candidateIndex].size == nameIndex) {
                        return candidateIndex
                    }
                }
                return -1
            }
            var code: Int64 = -1
            if (current == b'\\') {
                code = consumeEscapedAsciiForName()
            } else if (current < 0x80) {
                if (current < 0x20) {
                    failAt("Unescaped control character in string literal", index - 1)
                }
                code = Int64(current)
            } else {
                index += validatedUtf8WidthAt(index - 1) - 1
            }
            if (active != 0u64) {
                active = updateActiveNameCandidates(candidates, active, nameIndex, code)
            }
            nameIndex++
        }
        fail("Unterminated string literal")
    }

    public func parseInt64LiteralFast(): Int64 {
        skipSpacesFast()
        if (index >= size) {
            fail("Expected integer")
        }
        if (data[index] == b'-') {
            index++
            requireDigit("Expected digit")
            var result: Int64 = 0
            if (data[index] == b'0') {
                index++
                rejectLeadingZero()
            } else {
                while (index < size && data[index] >= b'0' && data[index] <= b'9') {
                    let digit = Int64(data[index] - b'0')
                    if (result < ((-0x8000_0000_0000_0000 + digit) / 10)) {
                        fail("Integer literal out of Int64 range")
                    }
                    result = result * 10 - digit
                    index++
                }
            }
            rejectFractionalOrExponentForInteger()
            return result
        }
        requireDigit("Expected digit")
        var result: Int64 = 0
        if (data[index] == b'0') {
            index++
            rejectLeadingZero()
        } else {
            while (index < size && data[index] >= b'0' && data[index] <= b'9') {
                let digit = Int64(data[index] - b'0')
                if (result > ((0x7FFF_FFFF_FFFF_FFFF - digit) / 10)) {
                    fail("Integer literal out of Int64 range")
                }
                result = result * 10 + digit
                index++
            }
        }
        rejectFractionalOrExponentForInteger()
        result
    }

    public func parseUInt64LiteralFast(): UInt64 {
        skipSpacesFast()
        if (index >= size || data[index] == b'-') {
            fail("Expected unsigned integer")
        }
        requireDigit("Expected digit")
        var result: UInt64 = 0
        if (data[index] == b'0') {
            index++
            rejectLeadingZero()
        } else {
            while (index < size && data[index] >= b'0' && data[index] <= b'9') {
                let digit = UInt64(data[index] - b'0')
                if (result > ((UInt64.Max - digit) / 10)) {
                    fail("Integer literal out of UInt64 range")
                }
                result = result * 10 + digit
                index++
            }
        }
        rejectFractionalOrExponentForInteger()
        result
    }
    private func updateActiveNameCandidates(
        candidates: Array<String>,
        active: UInt64,
        nameIndex: Int64,
        code: Int64
    ): UInt64 {
        if (code < 0 || code > 0x7F) {
            return 0u64
        }
        var next = 0u64
        let byte = UInt8(code)
        for (candidateIndex in 0..candidates.size) {
            let bit = nameMatchBit(candidateIndex)
            if ((active & bit) == 0u64) {
                continue
            }
            unsafe {
                let candidate = candidates[candidateIndex].rawData()
                if (nameIndex < candidate.size && candidate[nameIndex] == byte) {
                    next |= bit
                }
            }
        }
        next
    }

    private func initialNameMatchMask(size: Int64): UInt64 {
        var mask = 0u64
        for (candidateIndex in 0..size) {
            mask |= nameMatchBit(candidateIndex)
        }
        mask
    }

    private func nameMatchBit(candidateIndex: Int64): UInt64 {
        1u64 << candidateIndex
    }

    private func consumeEscapedAsciiForName(): Int64 {
        if (index >= size) {
            fail("Unexpected end of escape sequence")
        }
        let escaped = data[index]
        index++
        match (escaped) {
            case b'"' => return Int64(b'"')
            case b'\\' => return Int64(b'\\')
            case b'/' => return Int64(b'/')
            case b'b' => return Int64(b'\b')
            case b'f' => return Int64(b'\f')
            case b'n' => return Int64(b'\n')
            case b'r' => return Int64(b'\r')
            case b't' => return Int64(b'\t')
            case b'u' => return parseUnicodeAsciiEscape()
            case _ => fail("Unsupported escape sequence")
        }
    }

    private func validatedUtf8WidthAt(start: Int64): Int64 {
        let first = UInt8(data[start])
        if (first >= 0xC2u8 && first <= 0xDFu8) {
            requireUtf8Continuation(start + 1, 0x80u8, 0xBFu8, start)
            return 2
        }
        if (first >= 0xE0u8 && first <= 0xEFu8) {
            requireUtf8Continuation(start + 1,
                if (first == 0xE0u8) { 0xA0u8 } else { 0x80u8 },
                if (first == 0xEDu8) { 0x9Fu8 } else { 0xBFu8 }, start)
            requireUtf8Continuation(start + 2, 0x80u8, 0xBFu8, start)
            return 3
        }
        if (first >= 0xF0u8 && first <= 0xF4u8) {
            requireUtf8Continuation(start + 1,
                if (first == 0xF0u8) { 0x90u8 } else { 0x80u8 },
                if (first == 0xF4u8) { 0x8Fu8 } else { 0xBFu8 }, start)
            requireUtf8Continuation(start + 2, 0x80u8, 0xBFu8, start)
            requireUtf8Continuation(start + 3, 0x80u8, 0xBFu8, start)
            return 4
        }
        failAt("Invalid UTF-8 byte sequence", start)
    }

    private func requireUtf8Continuation(position: Int64, minimum: UInt8,
        maximum: UInt8, errorPosition: Int64): Unit {
        if (position >= size) { failAt("Invalid UTF-8 byte sequence", errorPosition) }
        let value = UInt8(data[position])
        if (value < minimum || value > maximum) {
            failAt("Invalid UTF-8 byte sequence", errorPosition)
        }
    }

    private func parseUnicodeAsciiEscape(): Int64 {
        let start = index
        var value: Int64 = 0
        for (_ in 0..4) {
            if (index >= size) {
                failAt("Incomplete unicode escape", start)
            }
            value = value * 16 + hexValue(data[index])
            index++
        }
        if (isJsonHighSurrogate(value)) {
            if (index + 2 > size || data[index] != b'\\' || data[index + 1] != b'u') {
                failAt("Invalid unicode surrogate pair", start)
            }
            index += 2
            let lowStart = index
            var low: Int64 = 0
            for (_ in 0..4) {
                if (index >= size) { failAt("Incomplete unicode escape", lowStart) }
                low = low * 16 + hexValue(data[index])
                index++
            }
            if (!isJsonLowSurrogate(low)) {
                failAt("Invalid unicode surrogate pair", start)
            }
            return -1
        }
        if (isJsonLowSurrogate(value)) {
            failAt("Invalid unicode surrogate pair", start)
        }
        if (value <= 0x7F) {
            return value
        }
        return -1
    }

    private func hexValue(value: Byte): Int64 {
        match {
            case value >= b'0' && value <= b'9' => Int64(value - b'0')
            case value >= b'a' && value <= b'f' => Int64(value - b'a') + 10
            case value >= b'A' && value <= b'F' => Int64(value - b'A') + 10
            case _ => fail("Invalid unicode escape")
        }
    }

    private func rejectFractionalOrExponentForInteger(): Unit {
        if (index < size && (data[index] == b'.' || data[index] == b'e' || data[index] == b'E')) {
            fail("Expected integer")
        }
    }

    private func stringFromUtf8Range(start: Int64, end: Int64): String {
        if (let Some(text) <- sourceText) {
            return try {
                text[start..end]
            } catch (_: Exception) {
                failAt("Invalid UTF-8 byte boundary", start)
            }
        }
        return try {
            String.fromUtf8(data[start..end])
        } catch (_: Exception) {
            failAt("Invalid UTF-8 byte sequence", start)
        }
    }


    private func fail(message: String): Nothing {
        failAt(message, position())
    }

    private func failAt(message: String, offset: Int64): Nothing {
        throw JsonException(
            message,
            code: "parse_error",
            location: Some(JsonLocation(offset, lineAt(offset), columnAt(offset)))
        )
    }

    // Only commit a complete unescaped ASCII string in the current window.
    private func tryParseSimpleAsciiStringWindow(): Option<String> {
        if (!hasMore() || data[index] != b'"') { return None }
        let contentStart = index + 1
        let cursor = jsonPlainAsciiEnd(data, contentStart, end)
        if (cursor == end || data[cursor] != b'"') { return None }
        if (cursor - contentStart > readConfig.maxStringBytes) {
            throw jsonResourceLimitException(this,
                "JSON string exceeds ${readConfig.maxStringBytes} decoded UTF-8 bytes",
                "string_too_large", windowOffset + contentStart + readConfig.maxStringBytes)
        }
        // The scan proved every byte is ASCII and no refill can occur before the copy.
        let value = unsafe { String.fromUtf8Unchecked(data[contentStart..cursor]) }
        index = cursor + 1
        Some(value)
    }

    // Parse only a complete valid Int64 token visible in this window. Invalid
    // or boundary-spanning tokens stay untouched for the shared parser.
    func tryParseInt64Window(): Option<Int64> {
        if (!hasMore()) { return None }
        readIntegerWindow(Int64.Max)
    }

    private func refill(reader: Reader): Bool {
        let offset = position()
        let remaining = readConfig.maxInputBytes - offset
        var count = if (remaining == 0) { 1 } else { min(remaining, size) }
        if (let Some(budget) <- captureBudget) {
            let room = budget.remaining(offset)
            // A number may need one lookahead byte at the boundary.
            if (room < count) { count = max(1, room + 1) }
        }
        let destination = if (count == size) { data } else { data.slice(0, count) }
        let read = try { reader.read(destination) }
            catch (error: JsonException) {
                if (boundedValueDocument) { throw ValueSourceError(error) }
                throw error
            }
        if (read < 0 || read > count) { throw IllegalStateException("Reader returned an invalid byte count") }
        if (read == 0) {
            reachedEnd = true
            return false
        }
        if (read > remaining && boundedValueDocument) {
            throw LimitError("input", "JSON document exceeds ${readConfig.maxInputBytes} bytes")
        }
        if (read > remaining) {
            throw jsonResourceLimitException(this,
                "JSON document exceeds ${readConfig.maxInputBytes} bytes", "document_too_large",
                readConfig.maxInputBytes)
        }
        windowOffset = offset
        index = 0
        end = read
        true
    }
}


func parseJsonValueFromText(text: String, config!: JsonReadOptions = JsonReadOptions.defaults): JsonNode {
    JsonDirectReader(text, config: config)
        .readMemoryDocument(bufferedBudgetNeeded: text.size > config.maxBufferedValueBytes)
}

func parseJsonValueFromBytes(bytes: Array<Byte>, config!: JsonReadOptions = JsonReadOptions.defaults): JsonNode {
    // Keep the syntax/budget pass ahead of materialization and duplicate policy.
    JsonDirectReader(bytes, config: config)
        .readMemoryDocument(bufferedBudgetNeeded: bytes.size > config.maxBufferedValueBytes)
}

func parseJsonValueFromInputStream(
    input: Reader,
    config!: JsonReadOptions = JsonReadOptions.defaults
): JsonNode {
    readCompleteNode(JsonDirectReader(input, config: config))
}

private func readCompleteNode(reader: JsonDirectReader): JsonNode {
    let value = reader.readNode()
    reader.expectEnd()
    value
}
