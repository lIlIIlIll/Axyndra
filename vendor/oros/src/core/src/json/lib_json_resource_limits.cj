/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros.json


// Within a checked input window, every plain ASCII byte costs one decoded
// byte. Stop before the first byte that needs the full JSON string grammar.
func jsonPlainAsciiEnd(data: Array<Byte>, start: Int64, stop: Int64): Int64 {
    var cursor = start
    while (cursor < stop) {
        let byte = data[cursor]
        if (byte == b'"' || byte == b'\\' || byte < 0x20 || byte >= 0x80) { break }
        cursor++
    }
    cursor
}

func jsonUtf8ByteCount(scalar: Int64): Int64 {
    if (scalar <= 0x7F) { 1 }
    else if (scalar <= 0x7FF) { 2 }
    else if (scalar <= 0xFFFF) { 3 }
    else { 4 }
}

func jsonResourceLimitException(data: Array<Byte>, message: String,
    code: String, offset: Int64): JsonException {
    JsonException(message, code: code, location: Some(JsonLocation(offset,
        jsonLineFromUtf8Bytes(data, offset), jsonColumnFromUtf8Bytes(data, offset))))
}

func jsonResourceLimitException(source: InputCursor, message: String, code: String,
    offset: Int64): JsonException {
    let line = source.lineAt(offset)
    let column = source.columnAt(offset)
    let location = if (offset >= 0 && line > 0 && column > 0) {
        Some(JsonLocation(offset, line, column))
    } else {
        None<JsonLocation>
    }
    JsonException(message, code: code, location: location)
}

func validateJsonResourceLimits(data: Array<Byte>, config: JsonReadOptions): Unit {
    if (data.size > config.maxInputBytes) {
        throw jsonResourceLimitException(data,
            "JSON document exceeds ${config.maxInputBytes} bytes", "document_too_large", config.maxInputBytes)
    }
    // Reuse the semantic reader's grammar without letting duplicate policy
    // mask subsequent syntax, UTF-8 or resource errors in memory.
    let syntaxConfig = JsonReadOptions(duplicateKeyPolicy: LastWins, maxInputBytes: config.maxInputBytes,
        maxStringBytes: config.maxStringBytes, maxBufferedValueBytes: config.maxBufferedValueBytes,
        maxDepth: config.maxDepth)
    JsonDirectReader(data, config: syntaxConfig, preflight: false)
        .validateSyntax(bufferedBudgetNeeded: data.size > config.maxBufferedValueBytes)
}
