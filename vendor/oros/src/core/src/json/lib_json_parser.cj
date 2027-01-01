/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros.json

class JsonParser {
    private let text: String
    private let config: JsonReadOptions

    init(text: String, config!: JsonReadOptions = JsonReadOptions.defaults) {
        this.text = text
        this.config = config
    }

    func parse(): JsonNode {
        parseJsonValueFromText(text, config: config)
    }
}
