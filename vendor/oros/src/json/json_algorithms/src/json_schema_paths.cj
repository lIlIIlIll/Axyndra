/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_algorithms

func appendJsonPath(base: String, field: String): String {
    "${base}/${jsonPointerEscape(field)}"
}

func appendSchemaPath(base: String, token: String): String {
    if (base == "#") {
        return "#/${jsonPointerEscape(token)}"
    }
    "${base}/${jsonPointerEscape(token)}"
}

private func jsonPointerEscape(token: String): String {
    if (!token.contains("~") && !token.contains("/")) { return token }
    let builder = StringBuilder()
    var segmentStart = 0
    var index = 0
    while (index < token.size) {
        if (token[index] == b'~' || token[index] == b'/') {
            if (segmentStart < index) {
                builder.append(token[segmentStart..index])
            }
            if (token[index] == b'~') {
                builder.append("~0")
            } else {
                builder.append("~1")
            }
            index++
            segmentStart = index
        } else {
            index++
        }
    }
    if (segmentStart < token.size) {
        builder.append(token[segmentStart..token.size])
    }
    builder.toString()
}
