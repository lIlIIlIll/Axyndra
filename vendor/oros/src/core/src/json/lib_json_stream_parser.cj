/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros.json

import oros.io.{Reader}

func parseJsonValueFromStream(
    input: Reader,
    config!: JsonReadOptions = JsonReadOptions.defaults
): JsonNode {
    parseJsonValueFromInputStream(input, config: config)
}
