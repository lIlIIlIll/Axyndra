/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros.json

import std.collection.HashMap

internal class HashMapJsonCodec<T> <: GeneratedCodecV1<HashMap<String, T>> &
    GeneratedDirectFastReadCodecV1<HashMap<String, T>> &
    GeneratedCursorReadCodecV1<HashMap<String, T>> &
    GeneratedCompactWriteCodecV1<HashMap<String, T>> &
    GeneratedCursorWriteCodecV1<HashMap<String, T>> & GeneratedStableCompactWriteCodecV1 {
    private let inner: JsonCodec<T>
    private let fastInner: GeneratedCodecV1<T>
    private let directFastInner: Option<GeneratedDirectFastReadCodecV1<T>>
    private let rawInner: Option<JsonRawWriteCodec<T>>
    private let directInner: Option<GeneratedDirectWriteCodecV1<T>>
    private let compactRawInner: Option<GeneratedCompactWriteCodecV1<T>>
    private let cursorReadInner: Option<GeneratedCursorReadCodecV1<T>>
    private let cursorWriteInner: Option<GeneratedCursorWriteCodecV1<T>>

    public init(inner: JsonCodec<T>) {
        this.inner = inner
        this.fastInner = resolvedGeneratedCodecV1(inner)
        this.directFastInner = match (inner) {
            case direct: GeneratedDirectFastReadCodecV1<T> => Some(direct)
            case _ => None<GeneratedDirectFastReadCodecV1<T>>
        }
        this.rawInner = match (inner) {
            case raw: JsonRawWriteCodec<T> => Some(raw)
            case _ => None<JsonRawWriteCodec<T>>
        }
        this.directInner = match (inner) {
            case direct: GeneratedDirectWriteCodecV1<T> => Some(direct)
            case _ => None<GeneratedDirectWriteCodecV1<T>>
        }
        this.compactRawInner = match (inner) {
            case raw: GeneratedCompactWriteCodecV1<T> => Some(raw)
            case _ => None<GeneratedCompactWriteCodecV1<T>>
        }
        this.cursorReadInner = match (inner) {
            case cursor: GeneratedCursorReadCodecV1<T> => Some(cursor)
            case _ => None<GeneratedCursorReadCodecV1<T>>
        }
        this.cursorWriteInner = match (inner) {
            case cursor: GeneratedCursorWriteCodecV1<T> => Some(cursor)
            case _ => None<GeneratedCursorWriteCodecV1<T>>
        }
    }

    public func write(value: HashMap<String, T>, writer: JsonWriter): Unit {

        let context = GeneratedSupportV1.writeState(writer)

        let _ = context
        match (writer) {
            case direct: JsonDirectWriter =>
                writeDirect(value, direct)
                return
            case _ => ()
        }
        context.enterValue()
        try {
            if (let Some(raw) <- rawInner) {
                match (writer) {
                    case direct: JsonDirectWriter =>
                        if (direct.tryWriteCompactRawMap(value, raw)) { return }
                    case _ => ()
                }
            }
            writer.startObject()
            if (!value.isEmpty()) {
                var first = true
                try {
                    for ((name, item) in value) {
                        writer.writeName(name)
                        if (first) {
                            context.pushField(name)
                            first = false
                        } else {
                            context.updateLastField(name)
                        }
                        inner.write(item, writer)
                    }
                } finally {
                    if (!first) {
                        context.popPath()
                    }
                }
            }
            writer.endObject()
        } finally {
            context.leaveValue()
        }
    }

    public func writeDirect(value: HashMap<String, T>, writer: GeneratedSupportV1Writer): Unit {

        let context = GeneratedSupportV1.writeState(writer)

        let _ = context
        if (supportsCompactRaw() && writer.tryBeginGeneratedCompactRawValue()) {
            writeCompactRaw(value, writer)
            return
        }
        context.enterValue()
        try {
            if (let Some(raw) <- rawInner) {
                if (jsonGeneratedWriterV1(writer).tryWriteCompactRawMap(value, raw)) {
                    return
                }
            }
            writer.startObject()
            if (!value.isEmpty()) {
                var first = true
                try {
                    for ((name, item) in value) {
                        writer.writeName(name)
                        if (first) {
                            context.pushField(name)
                            first = false
                        } else {
                            context.updateLastField(name)
                        }
                        match (directInner) {
                            case Some(direct) => direct.writeDirect(item, writer)
                            case None => inner.write(item, writer)
                        }
                    }
                } finally {
                    if (!first) {
                        context.popPath()
                    }
                }
            }
            writer.endObject()
        } finally {
            context.leaveValue()
        }
    }

    public func supportsCompactRaw(): Bool {
        if (let Some(cursor) <- cursorWriteInner) {
            return cursor.supportsCompactCursorWrite()
        }
        match (compactRawInner) {
            case Some(raw) => raw.supportsCompactRaw()
            case None => false
        }
    }

    public func supportsStableCompactWrite(): Bool {
        match (inner) {
            case stable: GeneratedStableCompactWriteCodecV1 => stable.supportsStableCompactWrite()
            case _ => false
        }
    }

    public func writeCompactRaw(value: HashMap<String, T>, writer: GeneratedSupportV1Writer): Unit {

        writeCompactWithCursor(value, writer, GeneratedSupportV1.writeCursor(writer))
    }

    public func supportsCompactCursorWrite(): Bool { supportsCompactRaw() }

    public func writeCompactWithCursor(value: HashMap<String, T>, writer: GeneratedSupportV1Writer,
        rawWriter: GeneratedSupportV1WriteCursor): Unit {

        let context = GeneratedSupportV1.writeState(writer)

        let _ = context
        context.enterValue()
        try {
            rawWriter.writeRawBeginObject()
            if (!value.isEmpty()) {
                // writeCompactRaw is reachable only after supportsCompactRaw
                // has confirmed this invariant.
                var first = true
                try {
                    for ((name, item) in value) {
                        if (first) {
                            context.pushField(name)
                        } else {
                            context.updateLastField(name)
                        }
                        first = rawWriter.writeRawObjectEntryName(first, name)
                        match (cursorWriteInner) {
                            case Some(raw) => raw.writeCompactWithCursor(item, writer, rawWriter)
                            case None => compactRawInner.getOrThrow().writeCompactRaw(item, writer)
                        }
                    }
                } finally {
                    context.popPath()
                }
            }
            rawWriter.writeRawEndObject()
        } finally {
            context.leaveValue()
        }
    }

    public func read(reader: JsonReader): HashMap<String, T> {

        let context = GeneratedSupportV1.readState(reader)
        let config = GeneratedSupportV1.readOptions(reader)

        let _ = context
        context.enterValue()
        let rejects = jsonReadOptionsRejectsDuplicateKeys(config)
        try {
            let result = HashMap<String, T>()
            reader.startObject()
            while (reader.hasObjectField()) {
                let name = reader.readName()
                context.pushField(name)
                try {
                    let decoded = inner.read(reader)
                    if (rejects) {
                        match (result.add(name, decoded)) {
                            case Some(_) =>
                                throw JsonException("Duplicate object key '${name}'", code: "duplicate_key",
                                    path: context.currentPath())
                            case None => ()
                        }
                    } else {
                        result[name] = decoded
                    }
                } finally {
                    context.popPath()
                }
            }
            reader.endObject()
            return result
        } finally {
            context.leaveValue()
        }
    }

    public func readFast(reader: GeneratedSupportV1Reader): HashMap<String, T> {
        readFastDirect(GeneratedSupportV1.readFastReader(reader))
    }

    public func readFastDirect(reader: JsonFastReader): HashMap<String, T> {
        let directFast = match (directFastInner) {
            case Some(value) => value
            case None => return readFastWithCursor(reader, GeneratedSupportV1.readCursor(reader))
        }
        let context = reader.generatedReadStateV1()
        context.enterValue()
        try {
            reader.startRawObject()
            if (!reader.hasRawObjectField(true)) {
                reader.endRawObject()
                return HashMap<String, T>()
            }
            let result = HashMap<String, T>(reader.suggestRawObjectCapacity())
            var first = true
            let firstName = reader.readRawName(true)
            context.pushField(firstName)
            try {
                let decodedFirst = directFast.readFastDirect(reader)
                result[firstName] = decodedFirst
                first = false
                while (reader.hasRawObjectField(first)) {
                    let name = reader.readRawName(first)
                    context.updateLastField(name)
                    let decoded = directFast.readFastDirect(reader)
                    match (result.add(name, decoded)) {
                        case Some(_) =>
                            throw JsonException("Duplicate object key '${name}'", code: "duplicate_key",
                                path: context.currentPath())
                        case None => ()
                    }
                }
            } finally {
                context.popPath()
            }
            reader.endRawObject()
            return result
        } finally {
            context.leaveValue()
        }
    }

    public func readFastWithCursor(reader: GeneratedSupportV1Reader,
        cursor: GeneratedSupportV1ReadCursor): HashMap<String, T> {

        let context = GeneratedSupportV1.readState(reader)

        let _ = context
        context.enterValue()
        try {
            cursor.startRawObject()
            if (!cursor.hasRawObjectField(true)) {
                cursor.endRawObject()
                return HashMap<String, T>()
            }
            let result = HashMap<String, T>(cursor.suggestRawObjectCapacity())
            readCursorEntries(reader, cursor, context, result)
            cursor.endRawObject()
            return result
        } finally {
            context.leaveValue()
        }
    }

    private func readCursorEntries(reader: GeneratedSupportV1Reader, cursor: GeneratedSupportV1ReadCursor,
        context: GeneratedReadStateV1, result: HashMap<String, T>): Unit {
        var name = cursor.readRawName(true)
        // 首字段占一个路径槽，后续字段只更新栈顶；本循环在异常时也负责弹栈。
        context.pushField(name)
        try {
            while (true) {
                // 先解码值，再检查重复键，保证坏值的解析错误优先。
                let decoded = match (cursorReadInner) {
                    case Some(fast) => fast.readFastWithCursor(reader, cursor)
                    case None => fastInner.readFast(reader)
                }
                match (result.add(name, decoded)) {
                    case Some(_) =>
                        throw JsonException("Duplicate object key '${name}'", code: "duplicate_key",
                            path: context.currentPath())
                    case None => ()
                }
                if (!cursor.hasRawObjectField(false)) {
                    break
                }
                name = cursor.readRawName(false)
                context.updateLastField(name)
            }
        } finally {
            context.popPath()
        }
    }
}

internal class Int64ArrayHashMapJsonCodec <: GeneratedCodecV1<HashMap<String, Array<Int64>>> &
    GeneratedCursorReadCodecV1<HashMap<String, Array<Int64>>> &
    GeneratedCompactWriteCodecV1<HashMap<String, Array<Int64>>> &
    GeneratedCursorWriteCodecV1<HashMap<String, Array<Int64>>> {
    private let fallback = HashMapJsonCodec<Array<Int64>>(Int64ArrayJsonCodec())

    public func write(value: HashMap<String, Array<Int64>>, writer: JsonWriter): Unit {
        match (writer) {
            case direct: GeneratedSupportV1Writer => writeDirect(value, direct)
            case _ => fallback.write(value, writer)
        }
    }

    public func writeDirect(
        value: HashMap<String, Array<Int64>>,
        writer: GeneratedSupportV1Writer
    ): Unit {
        if (jsonTryWriteCompactInt64ArrayMap(writer, value)) { return }
        let context = GeneratedSupportV1.writeState(writer)
        context.enterValue()
        try {
            writer.startObject()
            for ((name, items) in value) {
                writer.writeName(name)
                writer.startArray()
                for (item in items) { writer.writeInt64(item) }
                writer.endArray()
            }
            writer.endObject()
        } finally {
            context.leaveValue()
        }
    }

    public func supportsCompactRaw(): Bool { true }

    public func writeCompactRaw(
        value: HashMap<String, Array<Int64>>,
        writer: GeneratedSupportV1Writer
    ): Unit {
        let context = GeneratedSupportV1.writeState(writer)
        context.enterValue()
        try {
            if (!jsonTryWriteCompactInt64ArrayMap(writer, value)) {
                throw JsonException("Compact raw codec is unavailable")
            }
        } finally {
            context.leaveValue()
        }
    }

    public func read(reader: JsonReader): HashMap<String, Array<Int64>> {
        fallback.read(reader)
    }

    public func readFast(reader: GeneratedSupportV1Reader): HashMap<String, Array<Int64>> {
        fallback.readFast(reader)
    }

    public func readFastWithCursor(reader: GeneratedSupportV1Reader,
        cursor: GeneratedSupportV1ReadCursor): HashMap<String, Array<Int64>> {
        fallback.readFastWithCursor(reader, cursor)
    }

    public func supportsCompactCursorWrite(): Bool { true }

    public func writeCompactWithCursor(value: HashMap<String, Array<Int64>>,
        writer: GeneratedSupportV1Writer, cursor: GeneratedSupportV1WriteCursor): Unit {
        let _ = cursor
        writeCompactRaw(value, writer)
    }
}

internal class Int64HashMapJsonCodec <: GeneratedCodecV1<HashMap<String, Int64>> &
    GeneratedCursorReadCodecV1<HashMap<String, Int64>> &
    GeneratedCursorWriteCodecV1<HashMap<String, Int64>> {
    public func write(value: HashMap<String, Int64>, writer: JsonWriter): Unit {
        let context = GeneratedSupportV1.writeState(writer)
        let _ = context
        context.enterValue()
        try {
            if (jsonTryWriteCompactInt64Map(writer, value)) {
                return
            }
            writer.startObject()
            for ((name, item) in value) {
                writer.writeName(name)
                writer.writeInt64(item)
            }
            writer.endObject()
        } finally {
            context.leaveValue()
        }
    }

    public func read(reader: JsonReader): HashMap<String, Int64> {

        let context = GeneratedSupportV1.readState(reader)
        let config = GeneratedSupportV1.readOptions(reader)

        let _ = context
        context.enterValue()
        let rejects = jsonReadOptionsRejectsDuplicateKeys(config)
        try {
            let result = HashMap<String, Int64>()
            reader.startObject()
            while (reader.hasObjectField()) {
                let name = reader.readName()
                let decoded = reader.readInt64()
                if (rejects) {
                    match (result.add(name, decoded)) {
                        case Some(_) =>
                            context.pushField(name)
                            try {
                                throw JsonException("Duplicate object key '${name}'", code: "duplicate_key",
                                    path: context.currentPath())
                            } finally {
                                context.popPath()
                            }
                        case None => ()
                    }
                } else {
                    result[name] = decoded
                }
            }
            reader.endObject()
            return result
        } finally {
            context.leaveValue()
        }
    }

    public func readFast(reader: GeneratedSupportV1Reader): HashMap<String, Int64> {

        readFastWithCursor(reader, GeneratedSupportV1.readCursor(reader))
    }

    public func readFastWithCursor(reader: GeneratedSupportV1Reader,
        cursor: GeneratedSupportV1ReadCursor): HashMap<String, Int64> {

        let context = GeneratedSupportV1.readState(reader)

        let _ = context
        context.enterValue()
        try {
            cursor.startRawObject()
            if (!cursor.hasRawObjectField(true)) {
                cursor.endRawObject()
                return HashMap<String, Int64>()
            }
            let result = HashMap<String, Int64>(cursor.suggestRawObjectCapacity())
            context.pushField("")
            try {
                var first = true
                while (cursor.hasRawObjectField(first)) {
                    let name = cursor.readRawName(first)
                    context.updateLastField(name)
                    let decoded = cursor.readRawInt64()
                    match (result.add(name, decoded)) {
                        case Some(_) =>
                            throw JsonException("Duplicate object key '${name}'", code: "duplicate_key",
                                path: context.currentPath())
                        case None => ()
                    }
                    first = false
                }
                cursor.endRawObject()
                return result
            } finally {
                context.popPath()
            }
        } finally {
            context.leaveValue()
        }
    }

    public func supportsCompactCursorWrite(): Bool { true }

    public func writeCompactWithCursor(value: HashMap<String, Int64>,
        writer: GeneratedSupportV1Writer, cursor: GeneratedSupportV1WriteCursor): Unit {
        let _ = cursor
        let context = GeneratedSupportV1.writeState(writer)
        context.enterValue()
        try {
            if (!jsonTryWriteCompactInt64Map(writer, value)) {
                throw JsonException("Compact raw codec is unavailable")
            }
        } finally {
            context.leaveValue()
        }
    }
}
