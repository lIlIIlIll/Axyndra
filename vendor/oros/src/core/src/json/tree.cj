package oros.json

import oros.serialization.{Map, Value, ValueArray, ValueContainer}
import std.collection.ArrayList

enum JsonContainer {
    | Record(Map)
    | Sequence(ValueArray)

    func size(): Int64 {
        match (this) {
            case Record(fields) => fields.size
            case Sequence(array) => array.items.size
        }
    }

    func identity(): ValueContainer {
        match (this) {
            case Record(fields) => fields
            case Sequence(array) => array
        }
    }

    func child(index: Int64): (Option<String>, Value) {
        match (this) {
            case Record(fields) =>
                let name = fields.keyAt(index)
                (Some(name), fields.get(name).getOrThrow())
            case Sequence(array) => (None, array.items[index])
        }
    }
}

struct WalkFrame {
    WalkFrame(let node: JsonContainer, let count: Int64, var next: Int64) {}
}

interface JsonTreeVisitor {
    func enter(node: JsonContainer, depth: Int64): Unit
    func member(name: Option<String>, index: Int64, depth: Int64): Unit
    func scalar(value: Value): Unit
    func leave(node: JsonContainer, depth: Int64, count: Int64): Unit
}

func visitTree(value: Value, visitor: JsonTreeVisitor): Unit {
    match (value) {
        case Value.Record(fields) => visitContainer(JsonContainer.Record(fields), visitor)
        case Value.ArrayValue(array) => visitContainer(JsonContainer.Sequence(array), visitor)
        case _ => visitor.scalar(value)
    }
}

private func visitContainer(root: JsonContainer, visitor: JsonTreeVisitor): Unit {
    let path = ArrayList<WalkFrame>()
    push(root, path, visitor)
    while (!path.isEmpty()) {
        let top = path.size - 1
        var frame = path[top]
        if (frame.next == frame.count) {
            path.remove(at: top)
            visitor.leave(frame.node, top, frame.count)
            continue
        }
        let index = frame.next
        frame.next++
        path[top] = frame
        let (name, child) = frame.node.child(index)
        visitor.member(name, index, path.size)
        match (child) {
            case Value.Record(fields) => push(JsonContainer.Record(fields), path, visitor)
            case Value.ArrayValue(array) => push(JsonContainer.Sequence(array), path, visitor)
            case _ => visitor.scalar(child)
        }
    }
}

private func push(node: JsonContainer, path: ArrayList<WalkFrame>, visitor: JsonTreeVisitor): Unit {
    visitor.enter(node, path.size)
    let count = node.size()
    if (count == 0) {
        visitor.leave(node, path.size, count)
    } else {
        path.add(WalkFrame(node, count, 0))
    }
}
