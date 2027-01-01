package oros.json

import oros.serialization.{LimitError, Limits, Value, ValueContainer}
import oros.serialization.number_lexing.int64LiteralBytes
import std.collection.HashSet

class JsonBudget {
    private let limits: Limits
    private var items: Int64 = 0

    init(limits: Limits) { this.limits = limits }

    prop maxTextBytes: Int64 { get() { limits.maxTextBytes } }
    prop maxNumberBytes: Int64 { get() { limits.maxNumberBytes } }

    func requireDepth(parentDepth: Int64): Unit {
        if (parentDepth == limits.maxDepth) {
            throw LimitError("depth", "document nests deeper than ${limits.maxDepth}")
        }
    }

    func countItem(): Unit {
        if (items == limits.maxItems) { throw LimitError("items", "document has more than ${limits.maxItems} values") }
        items++
    }

    func requireTextRoom(used: Int64, additional: Int64): Unit {
        if (additional > limits.maxTextBytes - used) {
            throw LimitError("text", "string longer than ${limits.maxTextBytes} bytes")
        }
    }

    func requireNumber(bytes: Int64): Unit {
        if (bytes > limits.maxNumberBytes) {
            throw LimitError("number", "JSON number exceeds ${limits.maxNumberBytes} bytes")
        }
    }
}

/* Validate the finite shape and limits before asking the writer for any bytes.
 * In particular, indentation cannot delay rejection by generating an enormous
 * prefix. This walk keeps only the active path, not encoded output. */
class RenderCheck <: JsonTreeVisitor {
    private let budget: JsonBudget
    private let open = HashSet<ValueContainer>()

    init(limits: Limits) { this.budget = JsonBudget(limits) }

    public func enter(node: JsonContainer, depth: Int64): Unit {
        if (!open.add(node.identity())) { throw JsonShapeError("cyclic JSON container") }
        budget.requireDepth(depth)
    }

    public func member(name: Option<String>, _: Int64, _: Int64): Unit {
        if (let Some(key) <- name) { budget.requireTextRoom(0, key.size) }
        budget.countItem()
    }

    public func scalar(value: Value): Unit {
        match (value) {
            case Value.Text(text) => budget.requireTextRoom(0, text.size)
            case Value.Integer(integer) => budget.requireNumber(int64LiteralBytes(integer))
            case Value.Number(number) => budget.requireNumber(number.numberText.size)
            case _ => ()
        }
    }

    public func leave(node: JsonContainer, _: Int64, _: Int64): Unit {
        open.remove(node.identity())
    }
}
