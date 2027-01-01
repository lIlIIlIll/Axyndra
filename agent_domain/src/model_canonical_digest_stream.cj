package agent_domain

import oros.json.*
import json_support.*
import std.collection.ArrayList
import stdx.crypto.digest.SHA256

// Same complete canonicalAgentValue bytes and SHA256, with no complete
// canonical String or scalar-sized byte-array copy. This is only a semantic
// digest: original Store snapshot/continuation/Attempt checks still authorize
// dispatch. Callers retain and pay their complete immutable input separately.
public func canonicalAgentValueSha256(value: AgentValue): String {
    let extents = ArrayList<Int64>()
    let objectOrder = ArrayList<Int64>()
    let _ = collectModelCanonicalExtents(value, extents, objectOrder)
    let writer = ModelCanonicalDigestWriter(extents, objectOrder)
    writer.node(value)
    let digest = writer.finish()
    let hex = "0123456789abcdef"
    let result = Array<Byte>(64, repeat: 0)
    for (index in 0..digest.size) {
        result[index * 2] = hex[Int64(digest[index]) / 16]
        result[index * 2 + 1] = hex[Int64(digest[index]) % 16]
    }
    String.fromUtf8(result)
}

private func modelCanonicalExtentAdd(left: Int64, right: Int64): Int64 {
    if (left < 0 || right < 0 || right > Int64.Max - left) {
        throw IllegalStateException("canonical model digest extent overflow")
    }
    left + right
}

private func modelCanonicalDecimalDigits(bytes: Int64): Int64 {
    var value = bytes
    var digits: Int64 = 1
    while (value >= 10) {
        value /= 10
        digits += 1
    }
    digits
}

private func modelCanonicalFramedExtent(bytes: Int64): Int64 {
    modelCanonicalExtentAdd(modelCanonicalExtentAdd(modelCanonicalDecimalDigits(bytes), 1), bytes)
}

// Fetch each object key name once and stable-sort indices by (name, index),
// avoiding repeated JsonObject.nameAt() lookups in an O(k^2) scan.
private func modelCanonicalSortedObjectIndices(object: JsonObject): (Array<String>, Array<Int64>) {
    let count = object.size()
    let names = Array<String>(count, { index => object.nameAt(index) })
    let order = Array<Int64>(count, { index => index })
    for (i in 1..count) {
        let keyIdx = order[i]
        let keyName = names[keyIdx]
        var j = i - 1
        while (j >= 0) {
            let prevIdx = order[j]
            let prevName = names[prevIdx]
            if (prevName > keyName || (prevName == keyName && prevIdx > keyIdx)) {
                order[j + 1] = prevIdx
                j -= 1
            } else {
                break
            }
        }
        order[j + 1] = keyIdx
    }
    (names, order)
}

// Single O(N) pre-order measurement pass recording container extents and sorted
// object field indices in the exact child order that ModelCanonicalDigestWriter
// visits them, avoiding O(depth * N) subtree re-walks and repeated nameAt() calls.
private func collectModelCanonicalExtents(
    value: AgentValue,
    extents: ArrayList<Int64>,
    objectOrder: ArrayList<Int64>
): Int64 {
    match (value.kind()) {
        case JsonKind.Null => 4
        case JsonKind.Boolean => if (value.asBool()) { 4 } else { 5 }
        case JsonKind.Number => modelCanonicalExtentAdd(1, modelCanonicalFramedExtent(value.asNumberText().size))
        case JsonKind.String => modelCanonicalExtentAdd(1, modelCanonicalFramedExtent(value.asString().size))
        case JsonKind.Array =>
            let slot = extents.size
            extents.add(0)
            let array = value.asArray()
            var bytes: Int64 = 2
            for (index in 0..array.size()) {
                bytes = modelCanonicalExtentAdd(bytes,
                    modelCanonicalFramedExtent(collectModelCanonicalExtents(
                        array.get(index).getOrThrow(), extents, objectOrder)))
            }
            extents[slot] = bytes
            bytes
        case JsonKind.Object =>
            let slot = extents.size
            extents.add(0)
            let object = value.asObject()
            let (names, order) = modelCanonicalSortedObjectIndices(object)
            var bytes: Int64 = 2
            for (selected in order) {
                objectOrder.add(selected)
                bytes = modelCanonicalExtentAdd(bytes, modelCanonicalFramedExtent(names[selected].size))
                bytes = modelCanonicalExtentAdd(bytes,
                    modelCanonicalFramedExtent(collectModelCanonicalExtents(
                        object.valueAt(selected), extents, objectOrder)))
            }
            extents[slot] = bytes
            bytes
    }
}

private class ModelCanonicalDigestWriter {
    private let hash = SHA256()
    private let buffer = Array<Byte>(16384, repeat: 0)
    private let digits = Array<Byte>(24, repeat: 0)
    private let extents: ArrayList<Int64>
    private let objectOrder: ArrayList<Int64>
    private var extentCursor: Int64 = 0
    private var orderCursor: Int64 = 0
    private var used: Int64 = 0
    init(extents: ArrayList<Int64>, objectOrder: ArrayList<Int64>) {
        this.extents = extents
        this.objectOrder = objectOrder
    }
    private func flush(): Unit {
        if (used > 0) { hash.write(buffer[..used]); used = 0 }
    }
    private func byte(value: Byte): Unit {
        buffer[used] = value
        used += 1
        if (used == buffer.size) { flush() }
    }
    private func text(value: String): Unit {
        let raw = unsafe { value.rawData() }
        var offset: Int64 = 0
        while (offset < raw.size) {
            let extent = min(raw.size - offset, buffer.size - used)
            for (index in 0..extent) { buffer[used + index] = raw[offset + index] }
            used += extent; offset += extent
            if (used == buffer.size) { flush() }
        }
    }
    private func prefix(bytes: Int64): Unit {
        var value = bytes
        var count: Int64 = 0
        if (value == 0) {
            digits[0] = b'0'
            count = 1
        } else {
            while (value > 0) {
                digits[count] = UInt8(48 + (value % 10))
                value /= 10
                count += 1
            }
        }
        var index = count - 1
        while (index >= 0) {
            byte(digits[index])
            index -= 1
        }
        byte(b':')
    }
    private func frame(value: String): Unit { prefix(value.size); text(value) }
    private func child(value: AgentValue): Unit {
        match (value.kind()) {
            case JsonKind.Null => prefix(4); text("null")
            case JsonKind.Boolean =>
                if (value.asBool()) { prefix(4); text("true") } else { prefix(5); text("false") }
            case JsonKind.Number =>
                let raw = value.asNumberText()
                prefix(modelCanonicalExtentAdd(1, modelCanonicalFramedExtent(raw.size)))
                byte(b'n')
                frame(raw)
            case JsonKind.String =>
                let raw = value.asString()
                prefix(modelCanonicalExtentAdd(1, modelCanonicalFramedExtent(raw.size)))
                byte(b's')
                frame(raw)
            case JsonKind.Array | JsonKind.Object =>
                prefix(extents[extentCursor])
                node(value)
        }
    }
    func node(value: AgentValue): Unit {
        match (value.kind()) {
            case JsonKind.Null => text("null")
            case JsonKind.Boolean => text(if (value.asBool()) { "true" } else { "false" })
            case JsonKind.Number => byte(b'n'); frame(value.asNumberText())
            case JsonKind.String => byte(b's'); frame(value.asString())
            case JsonKind.Array =>
                extentCursor += 1
                byte(b'[')
                let array = value.asArray()
                for (index in 0..array.size()) { child(array.get(index).getOrThrow()) }
                byte(b']')
            case JsonKind.Object =>
                extentCursor += 1
                byte(b'{')
                let object = value.asObject()
                for (_ in 0..object.size()) {
                    let selected = objectOrder[orderCursor]
                    orderCursor += 1
                    frame(object.nameAt(selected)); child(object.valueAt(selected))
                }
                byte(b'}')
        }
    }
    func finish(): Array<Byte> {
        if (extentCursor != extents.size || orderCursor != objectOrder.size) {
            throw IllegalStateException("canonical model extent cursor mismatch")
        }
        flush()
        hash.finish()
    }
}

// Compare every original canonical byte to an existing frozen witness. This
// does not replace that witness with a hash or an ID, create a dispatch grant,
// or change its lifetime. No additional whole canonical String is allocated.
public func canonicalAgentValueMatches(value: AgentValue, canonical: String): Bool {
    let writer = ModelCanonicalComparisonWriter(canonical)
    writer.node(value)
    writer.finish()
}

private class ModelCanonicalComparisonWriter {
    private let canonical: String
    private let data: Array<Byte>
    private var offset: Int64 = 0
    private var matches = true
    init(canonical: String) {
        this.canonical = canonical
        data = unsafe { canonical.rawData() }
    }
    private func boundary(end: Int64): Bool {
        end == data.size || (data[end] & 0xC0) != 0x80
    }
    private func text(value: String): Unit {
        if (!matches) { return }
        if (value.size > data.size - offset) { matches = false; return }
        let end = offset + value.size
        matches = boundary(end) && canonical[offset..end] == value
        offset = end
    }
    // The witness already contains the frame length. Check it against the
    // bytes actually compared instead of measuring the whole subtree again.
    private func frameEnd(): Int64 {
        let first = offset
        var bytes: Int64 = 0
        while (offset < data.size) {
            let ch = data[offset]
            if (ch == b':') { break }
            if (ch < b'0' || ch > b'9' || (offset != first && bytes == 0)) { return -1 }
            let digit = Int64(ch - b'0')
            if (bytes > (Int64.Max - digit) / 10) { return -1 }
            bytes = bytes * 10 + digit
            offset++
        }
        if (offset == first || offset == canonical.size) { return -1 }
        offset++
        if (bytes > canonical.size - offset) { return -1 }
        offset + bytes
    }
    private func frame(value: String): Unit {
        if (!matches) { return }
        let end = frameEnd()
        if (end < 0 || end - offset != value.size) { matches = false; return }
        text(value)
    }
    private func child(value: AgentValue): Unit {
        let end = frameEnd()
        if (end < 0) { matches = false; return }
        node(value)
        if (offset != end) { matches = false }
    }
    func node(value: AgentValue): Unit {
        if (!matches) { return }
        match (value.kind()) {
            case JsonKind.Null => text("null")
            case JsonKind.Boolean => text(if (value.asBool()) { "true" } else { "false" })
            case JsonKind.Number => text("n"); frame(value.asNumberText())
            case JsonKind.String => text("s"); frame(value.asString())
            case JsonKind.Array =>
                text("[")
                let array = value.asArray()
                for (index in 0..array.size()) {
                    if (!matches) { return }
                    child(array.get(index).getOrThrow())
                }
                text("]")
            case JsonKind.Object =>
                text("{")
                let object = value.asObject()
                // JsonObject keys are unique. Strict witness order and the exact
                // field count let us look up each live value without sorting again.
                var previous = ""
                for (index in 0..object.size()) {
                    if (!matches) { return }
                    let end = frameEnd()
                    if (end < 0 || !boundary(end)) { matches = false; return }
                    let key = canonical[offset..end]
                    if (index > 0 && key <= previous) { matches = false; return }
                    previous = key
                    offset = end
                    match (object.get(key)) {
                        case Some(item) => child(item)
                        case None => matches = false; return
                    }
                }
                text("}")
        }
    }
    func finish(): Bool { matches && offset == canonical.size }
}
