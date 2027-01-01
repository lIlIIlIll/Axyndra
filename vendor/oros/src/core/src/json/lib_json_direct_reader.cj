/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros.json

import std.collection.*
import std.convert.Parsable
import oros.io.Reader
import oros.serialization.Value
import std.math.numeric.*


private class JsonDirectReadContext {
    public let objectContext: Bool
    public let pathDepth: Int64
    public let entryPathPushed: Bool
    public var first: Bool = true
    public var expectingFieldValue: Bool = false
    public var pendingPathPushed: Bool = false
    public var nextArrayIndex: Int64 = 0
    public var seenNames: Option<HashSet<String>>

    public init(objectContext: Bool, trackDuplicateNames: Bool, pathDepth: Int64,
        entryPathPushed: Bool) {
        this.objectContext = objectContext
        this.pathDepth = pathDepth
        this.entryPathPushed = entryPathPushed
        this.seenNames = if (trackDuplicateNames) {
            Some(HashSet<String>())
        } else {
            None<HashSet<String>>
        }
    }
}

class JsonDirectReader <: JsonReader & GeneratedReadStateV1Owner {
    private let source: InputCursor
    private let config: JsonReadOptions
    private let generatedState: GeneratedReadStateV1
    private let contexts = ArrayList<JsonDirectReadContext>()
    private var valuePrefixReady: Bool = false
    private var valuePrefixPathPushed: Bool = false

    init(cursor: InputCursor, config: JsonReadOptions) {
        source = cursor
        this.config = config
        generatedState = GeneratedReadStateV1(config)
    }

    public init(text: String, config!: JsonReadOptions = JsonReadOptions.defaults, valueDocument!: Bool = false) {
        source = InputCursor(text, config: config, valueDocument: valueDocument)
        this.config = config
        generatedState = GeneratedReadStateV1(config)
    }

    public init(bytes: Array<Byte>, config!: JsonReadOptions = JsonReadOptions.defaults, preflight!: Bool = true) {
        source = InputCursor(bytes, config: config, preflight: preflight)
        this.config = config
        generatedState = GeneratedReadStateV1(config)
    }

    public init(input: Reader, config!: JsonReadOptions = JsonReadOptions.defaults, valueDocument!: Bool = false) {
        source = InputCursor(input, config: config, valueDocument: valueDocument)
        this.config = config
        generatedState = GeneratedReadStateV1(config)
    }

    private prop streaming: Bool {
        get() { source.streaming }
    }

    public func readConfig(): JsonReadOptions {
        config
    }

    public func generatedReadStateV1(): GeneratedReadStateV1 { generatedState }

    public func path(): String { generatedState.currentPath() }

    public func location(): Option<JsonLocation> {
        let offset = source.position()
        Some(JsonLocation(offset, source.lineAt(offset), source.columnAt(offset)))
    }

    public func error(message: String, code: String): JsonException {
        JsonException(message, code: code, path: path(), location: location())
    }

    public func peekKind(): JsonKind {
        if (!valuePrefixReady) {
            let pushed = beforeValue()
            valuePrefixPathPushed = pushed
            valuePrefixReady = true
        }
        if (!source.hasMore()) { fail("Unexpected end of input") }
        let byte = source.peek()
        match {
            case byte == b'n' => JsonKind.Null
            case byte == b't' || byte == b'f' => JsonKind.Boolean
            case byte == b'"' => JsonKind.String
            case byte == b'[' => JsonKind.Array
            case byte == b'{' => JsonKind.Object
            case byte == b'-' || (byte >= b'0' && byte <= b'9') => JsonKind.Number
            case _ => fail("Unexpected token")
        }
    }

    public func readNode(): JsonNode { readBoundedValue(0) }

    public func readReplayValue(maxBytes: Int64): GeneratedReplayValueV1 {
        JsonNodeReplayValue(readBoundedNode(maxBytes, preserveNegativeZero: true), config)
    }

    // Materializes exactly one value while enforcing the byte budget against
    // the original input. Zero disables this local budget, matching
    // JsonReadOptions's public resource-limit semantics. This is reserved for
    // discriminator-based decoding, where the subtype is unknown until part
    // of the object has been read.
    public func readBoundedValue(maxBytes: Int64): JsonNode {
        readBoundedNode(maxBytes)
    }

    private func readBoundedNode(maxBytes: Int64, preserveNegativeZero!: Bool = false): JsonNode {
        if (maxBytes < 0) { throw IllegalArgumentException("maxBytes must not be negative") }
        if (maxBytes == 0) { return readNodeValue(preserveNegativeZero) }
        let previous = source.setCaptureBudget(Some(JsonCaptureBudget(source.position(), maxBytes)))
        try { readNodeValue(preserveNegativeZero) }
        finally { let _ = source.setCaptureBudget(previous) }
    }

    private func readNodeValue(preserveNegativeZero: Bool): JsonNode {
        let pathPushed = beforeValue()
        if (!source.hasMore()) { fail("Unexpected end of input") }
        valuePrefixReady = true
        valuePrefixPathPushed = pathPushed
        let current = source.peek()
        let value: JsonNode = match {
            case current == b'n' => readNull(); JsonNullValue()
            case current == b't' || current == b'f' => JsonBoolValue(readBool())
            case current == b'"' => JsonStringValue(readString())
            case current == b'[' =>
                let items = ArrayList<JsonNode>()
                startArray()
                while (hasArrayItem()) {
                    items.add(readNodeValue(preserveNegativeZero))
                }
                endArray()
                JsonArray(items)
            case current == b'{' =>
                let fields = JsonObject()
                startObject()
                while (hasObjectField()) {
                    let name = readName()
                    fields.put(name, readNodeValue(preserveNegativeZero))
                }
                endObject()
                fields
            case current == b'-' || (current >= b'0' && current <= b'9') =>
                let number = readScannedNumber(Int64.Max, preserveNegativeZero: preserveNegativeZero)
                if (number.literal.isEmpty()) { JsonIntValue(number.integer) } else { parsedWideNode(number.literal) }
            case _ => fail("Unexpected token")
        }
        value
    }

    private func parsedWideNode(text: String): JsonNode {
        // The signed scanner has already excluded Int64 for plain integers.
        if (text.size <= 20 && text[0] >= b'1' && text[0] <= b'9') {
            var value: UInt64 = 0
            for (byte in unsafe { text.rawData() }) {
                if (byte < b'0' || byte > b'9') { return JsonNumberLiteralValue.fromParsedLiteral(text) }
                let digit = UInt64(byte - b'0')
                if (value > (UInt64.Max - digit) / 10) { return JsonNumberLiteralValue.fromParsedLiteral(text) }
                value = value * 10 + digit
            }
            return JsonUIntValue(value)
        }
        JsonNumberLiteralValue.fromParsedLiteral(text)
    }

    public func expectEnd(): Unit {
        skipSpaces()
        if (source.hasMore()) {
            fail("Unexpected trailing input")
        }
    }

    func validateSyntax(bufferedBudgetNeeded!: Bool): Unit {
        let _ = readRawDocument(bufferedBudgetNeeded, materialize: false)
    }

    func readMemoryDocument(bufferedBudgetNeeded!: Bool): JsonNode {
        readRawDocument(bufferedBudgetNeeded, materialize: true).getOrThrow()
    }

    private func readRawDocument(bufferedBudgetNeeded: Bool, materialize!: Bool): Option<JsonNode> {
        skipSpaces()
        if (bufferedBudgetNeeded && atContainer()) {
            source.beginValueBudget(config.maxBufferedValueBytes)
        }
        let value = walkRawValue(0, config.maxDepth, materialize: materialize)
        source.endValueBudget()
        expectEnd()
        value
    }

    private func atContainer(): Bool {
        let byte = source.peekOrEnd()
        byte == Int16(b'[') || byte == Int16(b'{')
    }

    public func startObject(): Unit {
        let pathPushed = beforeValue()
        requireContainerDepth(source.position())
        beginRootBudgetIfNeeded()
        expectByte(b'{')
        contexts.add(JsonDirectReadContext(true, jsonReadOptionsRejectsDuplicateKeys(config),
            generatedState.pathDepth(), pathPushed))
    }

    public func endObject(): Unit {
        let wasRoot = contexts.size == 1 && source.isValueBudgetActive()
        let context = popContext(true)
        if (context.expectingFieldValue) {
            fail("Expected object field value")
        }
        skipSpaces()
        expectByte(b'}')
        if (wasRoot) { source.endValueBudget() }
        generatedState.completeAutoValue(context.entryPathPushed)
    }

    public func hasObjectField(): Bool {
        if (contexts.isEmpty() || !contexts[contexts.size - 1].objectContext) {
            fail("Not reading an object")
        }
        skipSpaces()
        source.hasMore() && source.peek() != b'}'
    }

    public func readName(): String {
        readValueName(Int64.Max)
    }

    func readValueName(textLimit: Int64): String {
        beforeName()
        let name = source.readJsonString(valueTextLimit: textLimit)
        rejectNameIfConfigured(name)
        afterName()
        let context = contexts[contexts.size - 1]
        context.pendingPathPushed = generatedState.pushAutoField(name, context.pathDepth)
        name
    }

    public func readNameId(candidates: Array<String>): Int64 {
        beforeName()
        let id = parseNameId(candidates)
        if (id < 0) {
            if (jsonReadOptionsRejectsUnknownFields(config)) {
                policyFail("Unknown JSON field", "unknown_field")
            }
        } else {
            rejectNameIfConfigured(candidates[id])
        }
        afterName()
        if (id >= 0) {
            let context = contexts[contexts.size - 1]
            context.pendingPathPushed = generatedState.pushAutoField(candidates[id], context.pathDepth)
        }
        id
    }

    private func rejectNameIfConfigured(name: String): Unit {
        if (!jsonReadOptionsRejectsDuplicateKeys(config)) {
            return
        }
        let context = contexts[contexts.size - 1]
        let seenNames = match (context.seenNames) {
            case Some(value) => value
            case None => return
        }
        if (seenNames.contains(name)) {
            policyFail("Duplicate object key '${name}'", "duplicate_key")
        }
        seenNames.add(name)
    }

    private func beforeName(): Unit {
        if (contexts.isEmpty()) {
            fail("Cannot read field name outside object")
        }
        let context = contexts[contexts.size - 1]
        if (!context.objectContext || context.expectingFieldValue) {
            fail("Cannot read field name here")
        }
        skipSpaces()
        if (context.first) {
            context.first = false
        } else {
            expectByte(b',')
            skipSpaces()
        }
    }

    private func afterName(): Unit {
        let context = contexts[contexts.size - 1]
        skipSpaces()
        expectByte(b':')
        context.expectingFieldValue = true
    }

    public func startArray(): Unit {
        let pathPushed = beforeValue()
        requireContainerDepth(source.position())
        beginRootBudgetIfNeeded()
        expectByte(b'[')
        contexts.add(JsonDirectReadContext(false, false, generatedState.pathDepth(), pathPushed))
    }

    public func endArray(): Unit {
        let wasRoot = contexts.size == 1 && source.isValueBudgetActive()
        let context = popContext(false)
        skipSpaces()
        expectByte(b']')
        if (wasRoot) { source.endValueBudget() }
        generatedState.completeAutoValue(context.entryPathPushed)
    }

    public func hasArrayItem(): Bool {
        if (contexts.isEmpty() || contexts[contexts.size - 1].objectContext) {
            fail("Not reading an array")
        }
        skipSpaces()
        source.hasMore() && source.peek() != b']'
    }

    // Consume proven integers directly into the Value frame. A true result
    // leaves one charged item for the usual peek/read traversal.
    func prepareValueArrayItem(items: ArrayList<Value>, budget: JsonBudget): Bool {
        let context = contexts[contexts.size - 1]
        while (hasArrayItem()) {
            if (!context.first && source.peek() != b',') { fail("Expected ','") }
            budget.countItem()
            if (!source.valueProfile() || source.hasByteBudget()) { return true }
            if (let Some(value) <- source.tryValueArrayInteger(context.first, budget.maxNumberBytes)) {
                items.add(Value.Integer(value))
                context.first = false
                context.nextArrayIndex++
            } else {
                return true
            }
        }
        false
    }

    public func tryReadNull(): Bool {
        let pathPushed = beforeValue()
        skipSpaces()
        if (!source.hasMore() || source.peek() != b'n') {
            valuePrefixReady = true
            valuePrefixPathPushed = pathPushed
            return false
        }
        expectLiteral("null")
        generatedState.completeAutoValue(pathPushed)
        true
    }

    public func readNull(): Unit {
        let pathPushed = beforeValue()
        try { expectLiteral("null") }
        catch (error: JsonException) { throw errorWithCurrentPath(error) }
        finally { generatedState.completeAutoValue(pathPushed) }
    }

    public func readBool(): Bool {
        let pathPushed = beforeValue()
        try {
            if (!source.hasMore()) {
                fail("Unexpected end of input")
            }
            if (source.peek() == b't') {
                expectLiteral("true")
                return true
            }
            expectLiteral("false")
            false
        } catch (error: JsonException) {
            throw errorWithCurrentPath(error)
        } finally { generatedState.completeAutoValue(pathPushed) }
    }

    public func readString(): String {
        readValueString(Int64.Max)
    }

    func readValueString(textLimit: Int64): String {
        let pathPushed = beforeValue()
        try { source.readJsonString(valueTextLimit: textLimit) }
        catch (error: JsonException) { throw errorWithCurrentPath(error) }
        finally { generatedState.completeAutoValue(pathPushed) }
    }

    public func skipString(): Unit {
        let pathPushed = beforeValue()
        try { scanRawString() }
        catch (error: JsonException) { throw errorWithCurrentPath(error) }
        finally { generatedState.completeAutoValue(pathPushed) }
    }

    public func readInt64(): Int64 {
        let pathPushed = beforeValue()
        try { parseInt64Literal() }
        catch (error: JsonException) { throw errorWithCurrentPath(error) }
        finally { generatedState.completeAutoValue(pathPushed) }
    }

    public func readUInt64(): UInt64 {
        let pathPushed = beforeValue()
        try { parseUInt64Literal() }
        catch (error: JsonException) { throw errorWithCurrentPath(error) }
        finally { generatedState.completeAutoValue(pathPushed) }
    }

    public func readFloat64(): Float64 {
        Float64.parse(readNumberLiteral())
    }

    public func readBigInt(): BigInt {
        BigInt.parse(readNumberLiteral())
    }

    public func readDecimal(): Decimal {
        Decimal.parse(readNumberLiteral())
    }

    public func readNumberLiteral(): String {
        let pathPushed = beforeValue()
        try { parseNumberLiteral() }
        catch (error: JsonException) { throw errorWithCurrentPath(error) }
        finally { generatedState.completeAutoValue(pathPushed) }
    }

    func readScannedNumber(maxBytes: Int64, preserveNegativeZero!: Bool = false): ScannedNumber {
        let pathPushed = beforeValue()
        try { source.scanNumber(maxBytes: maxBytes, preserveNegativeZero: preserveNegativeZero) }
        catch (error: JsonException) { throw errorWithCurrentPath(error) }
        finally { generatedState.completeAutoValue(pathPushed) }
    }

    public func skipValue(): Unit {
        skipValueWithDepth(config.maxDepth - contexts.size)
    }

    public func skipValueWithDepth(maxDepth: Int64): Unit {
        if (maxDepth < 0) { throw IllegalArgumentException("maxDepth must not be negative") }
        let pathPushed = beforeValue()
        try {
            if (source.hasMore() && (source.peek() == b'[' || source.peek() == b'{')) {
                beginRootBudgetIfNeeded()
            }
            skipRawValuePolicyAware(0, maxDepth)
            if (contexts.isEmpty()) { source.endValueBudget() }
        } finally { generatedState.completeAutoValue(pathPushed) }
    }

    private func requireContainerDepth(offset: Int64): Unit {
        if (contexts.size >= config.maxDepth) {
            throw jsonResourceLimitException(source,
                "Maximum JSON depth ${config.maxDepth} exceeded", "max_depth", offset)
        }
    }

    private func beforeValue(): Bool {
        if (valuePrefixReady) {
            valuePrefixReady = false
            let pathPushed = valuePrefixPathPushed
            valuePrefixPathPushed = false
            return pathPushed
        }
        if (contexts.isEmpty()) {
            skipSpaces()
            return false
        }
        let context = contexts[contexts.size - 1]
        if (context.objectContext) {
            if (!context.expectingFieldValue) {
                fail("Object values must follow a field name")
            }
            context.expectingFieldValue = false
            skipSpaces()
            let pathPushed = context.pendingPathPushed
            context.pendingPathPushed = false
            generatedState.beginAutoValue(pathPushed)
            return pathPushed
        }
        let pathPushed = generatedState.pushAutoIndex(context.nextArrayIndex, context.pathDepth)
        context.nextArrayIndex++
        skipSpaces()
        if (context.first) {
            context.first = false
            generatedState.beginAutoValue(pathPushed)
            return pathPushed
        }
        expectByte(b',')
        skipSpaces()
        generatedState.beginAutoValue(pathPushed)
        pathPushed
    }

    private func beginRootBudgetIfNeeded(): Unit {
        if (streaming && !source.valueProfile() && !source.isValueBudgetActive() && contexts.isEmpty() &&
            config.maxBufferedValueBytes > 0) {
            source.beginValueBudget(config.maxBufferedValueBytes)
        }
    }

    private func consumeByte(): Byte {
        source.consumeJsonByte()
    }

    private func popContext(expectedObject: Bool): JsonDirectReadContext {
        if (contexts.isEmpty()) {
            fail("Unbalanced JSON reader state")
        }
        let index = contexts.size - 1
        let context = contexts[index]
        if (context.objectContext != expectedObject) {
            fail("Unbalanced JSON reader state")
        }
        contexts.remove(at: index)
        context
    }

    private func skipRawValuePolicyAware(depth: Int64, maxDepth: Int64): Unit {
        skipSpaces()
        let _ = walkRawValue(depth, maxDepth, materialize: false)
    }

    private func walkRawValue(depth: Int64, maxDepth: Int64, materialize!: Bool): Option<JsonNode> {
        let next = source.peekOrEnd()
        if (next < 0) { fail("Unexpected end of input") }
        let current = UInt8(next)
        match (current) {
            case b'n' =>
                expectLiteral("null")
                if (materialize) { Some(JsonNullValue()) } else { None }
            case b't' | b'f' =>
                expectLiteral(if (current == b't') { "true" } else { "false" })
                if (materialize) { Some(JsonBoolValue(current == b't')) } else { None }
            case b'"' =>
                if (materialize) { Some(JsonStringValue(source.readJsonString())) }
                else { scanRawString(); None }
            case b'[' | b'{' =>
                if (depth >= maxDepth) {
                    throw jsonResourceLimitException(source,
                        "Maximum JSON depth ${config.maxDepth} exceeded", "max_depth", source.position())
                }
                if (current == b'[') { walkRawArray(depth, maxDepth, materialize) }
                else { walkRawObject(depth, maxDepth, materialize) }
            case _ =>
                if (current != b'-' && (current < b'0' || current > b'9')) {
                    fail("Unexpected token")
                }
                if (!materialize) { source.skipJsonNumberLiteral(); return None }
                let number = source.scanNumber()
                let node: JsonNode = if (number.literal.isEmpty()) { JsonIntValue(number.integer) }
                    else { parsedWideNode(number.literal) }
                Some(node)
        }
    }

    private func walkRawArray(depth: Int64, maxDepth: Int64, materialize: Bool): Option<JsonNode> {
        expectByte(b'[')
        let items = if (materialize) { Some(ArrayList<JsonNode>()) } else { None<ArrayList<JsonNode>> }
        skipSpaces()
        if (!consumeRawClose(b']') && !source.consumeMemoryIntegerArrayPrefix(items)) {
            let pathIndexing = materialize && jsonReadOptionsRejectsDuplicateKeys(config)
            while (true) {
                let trackPath = pathIndexing && atContainer()
                if (trackPath) { generatedState.pushIndex(items.getOrThrow().size) }
                let child = walkRawValue(depth + 1, maxDepth, materialize: materialize)
                if (trackPath) { generatedState.popPath() }
                if (let Some(array) <- items) { array.add(child.getOrThrow()) }
                skipSpaces()
                if (consumeRawClose(b']')) { break }
                expectByte(b',')
                skipSpaces()
            }
        }
        if (let Some(array) <- items) { Some(JsonArray(array)) } else { None }
    }

    private func walkRawObject(depth: Int64, maxDepth: Int64, materialize: Bool): Option<JsonNode> {
        expectByte(b'{')
        let fields = if (materialize) { Some(JsonObject()) } else { None<JsonObject> }
        skipSpaces()
        if (!consumeRawClose(b'}')) {
            let reject = jsonReadOptionsRejectsDuplicateKeys(config)
            let seenNames = if (!materialize && reject) { Some(HashSet<String>()) } else { None<HashSet<String>> }
            while (true) {
                var name = ""
                if (let Some(object) <- fields) {
                    name = source.readJsonString()
                    if (reject && object.contains(name)) {
                        policyFail("Duplicate object key '${name}'", "duplicate_key")
                    }
                } else if (let Some(names) <- seenNames) {
                    name = parseString()
                    if (!names.add(name)) { policyFail("Duplicate object key '${name}'", "duplicate_key") }
                } else {
                    scanRawString()
                }
                skipSpaces()
                expectByte(b':')
                skipSpaces()
                let trackPath = materialize && reject && atContainer()
                if (trackPath) { generatedState.pushField(name) }
                let child = walkRawValue(depth + 1, maxDepth, materialize: materialize)
                if (trackPath) { generatedState.popPath() }
                if (let Some(object) <- fields) { object.put(name, child.getOrThrow()) }
                skipSpaces()
                if (consumeRawClose(b'}')) { break }
                expectByte(b',')
                skipSpaces()
            }
        }
        if (let Some(object) <- fields) { Some(object) } else { None }
    }

    private func consumeRawClose(value: Byte): Bool {
        if (!source.hasMore() || source.peek() != value) { return false }
        let _ = consumeByte()
        true
    }

    private func parseNumberLiteral(): String {
        skipSpaces()
        source.readJsonNumberLiteral()
    }

    private func parseInt64Literal(): Int64 {
        if (!source.hasByteBudget()) {
            if (!streaming) { return source.parseInt64LiteralFast() }
            skipSpaces()
            if (let Some(value) <- source.tryParseInt64Window()) { return value }
        }
        skipSpaces()
        if (!source.hasMore()) {
            fail("Expected integer")
        }
        if (source.peek() == b'-') {
            consumeByte()
            requireDigit("Expected digit")
            var result: Int64 = 0
            if (source.peek() == b'0') {
                consumeByte()
                rejectLeadingZeroFromSource()
            } else {
                while (source.hasMore() && source.peek() >= b'0' && source.peek() <= b'9') {
                    let digit = Int64(consumeByte() - b'0')
                    if (result < ((-0x8000_0000_0000_0000 + digit) / 10)) {
                        fail("Integer literal out of Int64 range")
                    }
                    result = result * 10 - digit
                }
            }
            rejectFractionalOrExponentForInteger()
            return result
        }
        requireDigit("Expected digit")
        var result: Int64 = 0
        if (source.peek() == b'0') {
            consumeByte()
            rejectLeadingZeroFromSource()
        } else {
            while (source.hasMore() && source.peek() >= b'0' && source.peek() <= b'9') {
                let digit = Int64(consumeByte() - b'0')
                if (result > ((0x7FFF_FFFF_FFFF_FFFF - digit) / 10)) {
                    fail("Integer literal out of Int64 range")
                }
                result = result * 10 + digit
            }
        }
        rejectFractionalOrExponentForInteger()
        result
    }

    private func parseUInt64Literal(): UInt64 {
        if (!streaming && !source.hasByteBudget()) { return source.parseUInt64LiteralFast() }
        skipSpaces()
        if (!source.hasMore() || source.peek() == b'-') {
            fail("Expected unsigned integer")
        }
        requireDigit("Expected digit")
        var result: UInt64 = 0
        if (source.peek() == b'0') {
            consumeByte()
            rejectLeadingZeroFromSource()
        } else {
            while (source.hasMore() && source.peek() >= b'0' && source.peek() <= b'9') {
                let digit = UInt64(consumeByte() - b'0')
                if (result > ((UInt64.Max - digit) / 10)) {
                    fail("Integer literal out of UInt64 range")
                }
                result = result * 10 + digit
            }
        }
        rejectFractionalOrExponentForInteger()
        result
    }

    private func rejectFractionalOrExponentForInteger(): Unit {
        if (source.hasMore() && (source.peek() == b'.' || source.peek() == b'e' || source.peek() == b'E')) {
            fail("Expected integer")
        }
    }

    private func rejectLeadingZeroFromSource(): Unit {
        if (source.hasMore() && source.peek() >= b'0' && source.peek() <= b'9') {
            fail("Leading zeroes are not allowed in JSON numbers")
        }
    }

    private func requireDigit(message: String): Unit {
        if (!source.hasMore() || source.peek() < b'0' || source.peek() > b'9') {
            fail(message)
        }
    }

    private func parseString(): String {
        source.readJsonString()
    }


    private func scanRawString(): Unit { source.skipJsonString() }

    private func parseNameId(candidates: Array<String>): Int64 {
        if (!streaming && !source.hasByteBudget() && candidates.size <= 63 && allCandidateNamesAscii(candidates)) {
            return source.parseNameIdFast(candidates)
        }
        let name = parseString()
        for (candidateIndex in 0..candidates.size) {
            if (candidates[candidateIndex] == name) { return candidateIndex }
        }
        -1
    }

    private func allCandidateNamesAscii(candidates: Array<String>): Bool {
        for (candidate in candidates) {
            unsafe {
                for (byte in candidate.rawData()) {
                    if (byte >= 0x80) {
                        return false
                    }
                }
            }
        }
        true
    }

    private func skipSpaces(): Unit {
        // Cursor owns both bounded whitespace and refills.
        source.skipJsonWhitespace()
    }

    private func expectLiteral(literal: String): Unit {
        if (source.valueProfile()) {
            let start = source.position()
            for (index in 0..literal.size) {
                if (!source.hasMore() || source.peek() != literal[index]) {
                    failAt("Expected ${literal}", start)
                }
                consumeByte()
            }
            return
        }
        match (literal) {
            case "null" =>
                expectByte(b'n')
                expectByte(b'u')
                expectByte(b'l')
                expectByte(b'l')
                return
            case "true" =>
                expectByte(b't')
                expectByte(b'r')
                expectByte(b'u')
                expectByte(b'e')
                return
            case "false" =>
                expectByte(b'f')
                expectByte(b'a')
                expectByte(b'l')
                expectByte(b's')
                expectByte(b'e')
                return
            case _ => ()
        }
        for (byte in unsafe { literal.rawData() }) {
            if (!source.hasMore() || source.peek() != byte) {
                fail("Expected ${literal}")
            }
            consumeByte()
        }
    }

    private func expectByte(value: Byte): Unit {
        if (!streaming && !source.hasByteBudget() && !source.valueProfile()) {
            source.expectByteFast(value)
            return
        }
        if (!source.hasMore() || source.peek() != value) {
            fail("Unexpected token")
        }
        consumeByte()
    }

    private func fail(message: String): Nothing {
        failAt(message, source.position())
    }

    private func policyFail(message: String, code: String): Nothing {
        let offset = source.position()
        throw JsonException(
            message,
            code: code,
            path: generatedState.currentPath(),
            location: Some(JsonLocation(offset, source.lineAt(offset), source.columnAt(offset)))
        )
    }

    private func failAt(message: String, offset: Int64): Nothing {
        throw JsonException(
            message,
            code: "parse_error",
            path: generatedState.currentPath(),
            location: Some(JsonLocation(offset, source.lineAt(offset), source.columnAt(offset)))
        )
    }

    private func errorWithCurrentPath(error: JsonException): JsonException {
        let current = generatedState.currentPath()
        if (!error.path.isEmpty() || current.isEmpty()) { return error }
        JsonException(error.message, error, code: error.code,
            path: current, location: error.location)
    }
}

class JsonNodeReplayValue <: GeneratedReplayValueV1 {
    private let value: JsonNode
    private let config: JsonReadOptions
    private var closed: Bool = false

    init(value: JsonNode, config: JsonReadOptions) {
        this.value = value
        this.config = config
    }

    public func close(): Unit { closed = true }

    public func isClosed(): Bool { closed }

    public func rootStringField(name: String): Option<String> {
        requireOpen()
        match (value.asObject().get(name)) {
            case Some(field) => Some(field.asString())
            case None => None<String>
        }
    }

    public func openObjectReaderExcluding(name: String): JsonReader {
        requireOpen()
        let filtered = JsonObject()
        for ((fieldName, fieldValue) in value.asObject().entries()) {
            if (fieldName != name) { filtered.put(fieldName, fieldValue) }
        }
        JsonDirectReader(filtered.toString(), config: config)
    }

    public func materialize(): JsonNode {
        requireOpen()
        value
    }

    private func requireOpen(): Unit {
        if (closed) { throw IllegalStateException("JSON replay value is closed") }
    }
}
