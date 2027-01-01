/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_algorithms

import oros.json.*

import oros.serialization.ExactNumber
import oros.serialization.Limits
import std.collection.*

// An admitted view already has a decoder byte limit. Only actual numeric
// arithmetic keeps its own conversion limit; comparing literals does not.
private let AlgorithmNumberLimits = Limits(maxNumberBytes: Int64.Max)

// Patch has already charged and depth-checked its expected operand.
private let PatchComparisonMaxDepth: Int64 = 256

// Charge before reading each pair, matching each key, and indexing each
// reordered key. Frames are iterative and never call back into a view during
// cleanup. Zero maxDepth means unlimited.
class JsonValueComparisonWork {
    private let maxDepth: Int64
    private let baseDepth: Int64
    private let depthCode: String
    private let charge: () -> Unit

    /// `maxDepth` 0 disables the depth bound; `baseDepth` is the depth already
    /// consumed by the enclosing algorithm path. `depthCode` keeps each
    /// algorithm's documented failure code: Schema reports `max_depth`, Path
    /// reports its own `work_limit_exceeded`.
    init(maxDepth!: Int64 = 0, baseDepth!: Int64 = 0, depthCode!: String = "max_depth",
        charge!: () -> Unit = { => () }) {
        this.maxDepth = maxDepth
        this.baseDepth = baseDepth
        this.depthCode = depthCode
        this.charge = charge
    }

    func equivalent(left: JsonValueView, right: JsonValueView): Bool {
        requireDepth(baseDepth)
        charge()
        let kind = left.kind()
        if (kind != right.kind()) { return false }
        if (!isComparisonContainer(kind)) { return equivalentScalars(kind, left, right) }

        let count = left.size()
        if (count != right.size()) { return false }
        if (count == 0) { return true }
        let frames = ArrayList<JsonComparisonFrame>()
        frames.add(JsonComparisonFrame(left, right, kind, baseDepth, count))
        while (!frames.isEmpty()) {
            let last = frames.size - 1
            let frame = frames[last]
            if (frame.nextChild == frame.childCount) {
                frames.remove(at: last)
                continue
            }
            let depth = frame.depth + 1
            requireDepth(depth)
            match (frame.nextPair(charge)) {
                case Some((a, b)) => if (!compareChildren(a, b, depth, frames)) { return false }
                case None => return false
            }
        }
        true
    }

    private func compareChildren(left: JsonValueView, right: JsonValueView, depth: Int64,
        frames: ArrayList<JsonComparisonFrame>): Bool {
        let kind = left.kind()
        if (kind != right.kind()) { return false }
        if (!isComparisonContainer(kind)) { return equivalentScalars(kind, left, right) }
        let count = left.size()
        if (count != right.size()) { return false }
        if (count != 0) {
            for (frame in frames) {
                if (sameJsonNode(left, frame.left) || sameJsonNode(right, frame.right)) {
                    throw JsonException("Cyclic JsonNode graph is not supported", code: "cyclic_json_node")
                }
            }
            frames.add(JsonComparisonFrame(left, right, kind, depth, count))
        }
        true
    }

    private func requireDepth(depth: Int64): Unit {
        if (maxDepth > 0 && depth > maxDepth) {
            throw JsonException("Maximum JSON value comparison depth ${maxDepth} exceeded",
                code: depthCode)
        }
    }
}

private func isComparisonContainer(kind: JsonKind): Bool { kind == JsonKind.Array || kind == JsonKind.Object }

private func sameJsonNode(left: JsonValueView, right: JsonValueView): Bool {
    match ((left, right)) {
        case (node: JsonNode, ancestor: JsonNode) => refEq(node, ancestor)
        case _ => false
    }
}

private func equivalentScalars(kind: JsonKind, left: JsonValueView, right: JsonValueView): Bool {
    match (kind) {
        case JsonKind.Null => true
        case JsonKind.Boolean => left.asBool() == right.asBool()
        case JsonKind.String => left.asString() == right.asString()
        case JsonKind.Number => compareJsonNumberViews(left, right) == Ordering.EQ
        case _ => false
    }
}

private class JsonComparisonFrame {
    let left: JsonValueView
    let right: JsonValueView
    private let isObject: Bool
    let depth: Int64
    let childCount: Int64
    var nextChild: Int64 = 0
    private var leftFields: Option<ArrayList<(String, JsonValueView)>> = None
    private var rightFields: Option<HashMap<String, JsonValueView>> = None

    init(left: JsonValueView, right: JsonValueView, kind: JsonKind, depth: Int64, count: Int64) {
        this.left = left
        this.right = right
        this.isObject = kind == JsonKind.Object
        this.depth = depth
        this.childCount = count
    }

    func nextPair(charge: () -> Unit): Option<(JsonValueView, JsonValueView)> {
        let index = nextChild
        nextChild++
        if (isObject) { return nextObjectPair(index, charge) }
        charge()
        Some((left.element(index).getOrThrow(), right.element(index).getOrThrow()))
    }

    private func nextObjectPair(index: Int64, charge: () -> Unit): Option<(JsonValueView, JsonValueView)> {
        match (left) {
            case object: JsonObject =>
                charge()
                let key = object.nameAt(index)
                match (rightField(key, charge)) {
                    case Some(value) => Some((object.get(key).getOrThrow(), value))
                    case None => None
                }
            case _ =>
                let fields = match (leftFields) {
                    case Some(captured) => captured
                    case None =>
                        let captured = ArrayList<(String, JsonValueView)>()
                        readObjectFields(left, charge, { key, value => captured.add((key, value)) })
                        leftFields = Some(captured)
                        captured
                }
                let (key, value) = fields[index]
                match (rightField(key, charge)) {
                    case Some(other) => Some((value, other))
                    case None => None
                }
        }
    }

    private func rightField(key: String, charge: () -> Unit): Option<JsonValueView> {
        if (let object: JsonObject <- right) {
            charge()
            return object.member(key)
        }
        let fields = match (rightFields) {
            case Some(captured) => captured
            case None =>
                let captured = HashMap<String, JsonValueView>()
                readObjectFields(right, charge, { name, value => captured[name] = value })
                rightFields = Some(captured)
                captured
        }
        charge()
        fields.get(key)
    }

    private func readObjectFields(value: JsonValueView, charge: () -> Unit,
        capture: (String, JsonValueView) -> Unit): Unit {
        // A generic backend can use one cursor for all objects. Finish the
        // sequential pass before touching the other operand or descending.
        for (index in 0..childCount) {
            charge()
            let key = value.memberName(index)
            charge()
            capture(key, value.memberValue(index))
        }
    }
}

func jsonNodesEquivalent(left: JsonValueView, right: JsonValueView): Bool {
    JsonValueComparisonWork(maxDepth: PatchComparisonMaxDepth).equivalent(left, right)
}

func jsonNodesEquivalent(left: JsonValueView, right: JsonValueView,
    work: JsonValueComparisonWork): Bool {
    work.equivalent(left, right)
}

func compareJsonNumberViews(left: JsonValueView, right: JsonValueView): Ordering {
    ExactNumber(left.asNumberText(), limits: AlgorithmNumberLimits)
        .compare(ExactNumber(right.asNumberText(), limits: AlgorithmNumberLimits))
}

func jsonExactNumber(value: JsonValueView): Option<ExactNumber> {
    if (value.kind() != JsonKind.Number) { return None }
    Some(ExactNumber(value.asNumberText(), limits: AlgorithmNumberLimits))
}
