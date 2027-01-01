package oros_json_algorithms

import oros.json.{JsonNode, JsonObject}

// Mix the first byte with the length to distinguish common equal-length keys
// such as type, enum and $ref. A possible hit still requires an exact lookup.
struct SchemaKeywords {
    let source: JsonObject
    private let bits: UInt64

    init(source: JsonObject) {
        this.source = source
        // Never scan an unbounded number of annotations for a fixed set of checks.
        let count = source.size()
        if (count > 8) {
            bits = UInt64.Max
        } else {
            var mask = 0u64
            for (i in 0..count) { mask = mask | keywordBit(source.nameAt(i)) }
            bits = mask
        }
    }

    func get(name: String): Option<JsonNode> {
        if ((bits & keywordBit(name)) == 0) { return None }
        source.get(name)
    }

    private static func keywordBit(name: String): UInt64 {
        let first = if (name.isEmpty()) { 0u64 } else { UInt64(name[0]) }
        1u64 << ((UInt64(name.size) ^ first) & 63u64)
    }
}
