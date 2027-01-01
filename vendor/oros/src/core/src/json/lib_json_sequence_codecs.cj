/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros.json

import std.collection.ArrayList

private func readSequenceElementsDirect<T>(reader: JsonFastReader, context: GeneratedReadStateV1,
    element: GeneratedDirectFastReadCodecV1<T>, result: ArrayList<T>): Unit {
    var first = true
    var index: Int64 = 0
    // 同一数组层只占一个路径槽；后续元素更新栈顶，异常时也由本循环弹栈。
    context.pushIndex(index)
    try {
        while (reader.hasRawArrayItem(first)) {
            reader.beforeRawArrayItem(first)
            if (!first) {
                context.updateLastIndex(index)
            }
            result.add(element.readFastDirect(reader))
            first = false
            index++
        }
    } finally {
        context.popPath()
    }
}

private func readSequenceElementsWithCursor<T>(reader: GeneratedSupportV1Reader,
    cursor: GeneratedSupportV1ReadCursor, context: GeneratedReadStateV1,
    cursorElement: Option<GeneratedCursorReadCodecV1<T>>, element: GeneratedCodecV1<T>,
    result: ArrayList<T>): Unit {
    if (!cursor.hasRawArrayItem(true)) {
        return
    }
    var first = true
    var index: Int64 = 0
    // 与 direct 路径一样，复用本层的下标槽；解码抛错时仍由本循环清理。
    context.pushIndex(index)
    try {
        while (true) {
            cursor.beforeRawArrayItem(first)
            if (!first) {
                context.updateLastIndex(index)
            }
            match (cursorElement) {
                case Some(fast) => result.add(fast.readFastWithCursor(reader, cursor))
                case None => result.add(element.readFast(reader))
            }
            first = false
            index++
            if (!cursor.hasRawArrayItem(first)) {
                break
            }
        }
    } finally {
        context.popPath()
    }
}

internal class Int64ArrayJsonCodec <: GeneratedCodecV1<Array<Int64>> &
    GeneratedCursorReadCodecV1<Array<Int64>> & GeneratedCompactWriteCodecV1<Array<Int64>> &
    GeneratedCursorWriteCodecV1<Array<Int64>> {
    public func write(value: Array<Int64>, writer: JsonWriter): Unit {
        match (writer) {
            case direct: GeneratedSupportV1Writer => writeDirect(value, direct)
            case _ => writeStructural(value, writer)
        }
    }

    private func writeStructural(value: Array<Int64>, writer: JsonWriter): Unit {
        let context = GeneratedSupportV1.writeState(writer)
        context.enterValue()
        try {
            writer.startArray()
            for (item in value) { writer.writeInt64(item) }
            writer.endArray()
        } finally {
            context.leaveValue()
        }
    }

    public func writeDirect(value: Array<Int64>, writer: GeneratedSupportV1Writer): Unit {
        if (jsonTryWriteCompactInt64Array(writer, value)) { return }
        let context = GeneratedSupportV1.writeState(writer)
        context.enterValue()
        try {
            writer.startArray()
            for (item in value) { writer.writeInt64(item) }
            writer.endArray()
        } finally {
            context.leaveValue()
        }
    }

    public func supportsCompactRaw(): Bool { true }

    public func writeCompactRaw(value: Array<Int64>, writer: GeneratedSupportV1Writer): Unit {
        let context = GeneratedSupportV1.writeState(writer)
        context.enterValue()
        try {
            if (!jsonTryWriteCompactInt64Array(writer, value)) {
                throw JsonException("Compact raw codec is unavailable")
            }
        } finally {
            context.leaveValue()
        }
    }

    public func supportsCompactCursorWrite(): Bool { true }

    public func writeCompactWithCursor(value: Array<Int64>, writer: GeneratedSupportV1Writer,
        cursor: GeneratedSupportV1WriteCursor): Unit {
        let _ = cursor
        writeCompactRaw(value, writer)
    }

    public func read(reader: JsonReader): Array<Int64> {
        ArrayJsonCodec<Int64>(Int64Json).read(reader)
    }

    public func readFast(reader: GeneratedSupportV1Reader): Array<Int64> {
        GeneratedSupportV1.readCursor(reader).readRawInt64Array()
    }

    public func readFastWithCursor(reader: GeneratedSupportV1Reader,
        cursor: GeneratedSupportV1ReadCursor): Array<Int64> {
        cursor.readRawInt64Array()
    }
}

// Daily 20261225 -O2 can misdispatch nested generic cursor calls in the
// defining package. The equivalent fast/raw entries use the same reader and writer.
private func sequenceCursors<T>(inner: JsonCodec<T>): (Option<GeneratedCursorReadCodecV1<T>>,
    Option<GeneratedCursorWriteCodecV1<T>>) {
    if (inner is Int64ArrayJsonCodec) { return (None, None) }
    (inner as GeneratedCursorReadCodecV1<T>, inner as GeneratedCursorWriteCodecV1<T>)
}

internal class ArrayJsonCodec<T> <: GeneratedCodecV1<Array<T>> &
    GeneratedDirectFastReadCodecV1<Array<T>> &
    GeneratedCursorReadCodecV1<Array<T>> & GeneratedCompactWriteCodecV1<Array<T>> &
    GeneratedCursorWriteCodecV1<Array<T>> & GeneratedStableCompactWriteCodecV1 {
    private let inner: JsonCodec<T>
    private let fastInner: GeneratedCodecV1<T>
    private let directFastInner: Option<GeneratedDirectFastReadCodecV1<T>>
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
        this.directInner = match (inner) {
            case direct: GeneratedDirectWriteCodecV1<T> => Some(direct)
            case _ => None<GeneratedDirectWriteCodecV1<T>>
        }
        this.compactRawInner = match (inner) {
            case raw: GeneratedCompactWriteCodecV1<T> => Some(raw)
            case _ => None<GeneratedCompactWriteCodecV1<T>>
        }
        let (readCursor, writeCursor) = sequenceCursors(inner)
        this.cursorReadInner = readCursor
        this.cursorWriteInner = writeCursor
    }

    public func write(value: Array<T>, writer: JsonWriter): Unit {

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
            writer.startArray()
            if (!value.isEmpty()) {
                context.pushIndex(0)
                try {
                    for (index in 0..value.size) {
                        if (index > 0) {
                            context.updateLastIndex(index)
                        }
                        inner.write(value[index], writer)
                    }
                } finally {
                    context.popPath()
                }
            }
            writer.endArray()
        } finally {
            context.leaveValue()
        }
    }

    public func writeDirect(value: Array<T>, writer: GeneratedSupportV1Writer): Unit {

        let context = GeneratedSupportV1.writeState(writer)

        let _ = context
        if (supportsCompactRaw() && writer.tryBeginGeneratedCompactRawValue()) {
            writeCompactRaw(value, writer)
            return
        }
        context.enterValue()
        try {
            writer.startArray()
            if (!value.isEmpty()) {
                context.pushIndex(0)
                try {
                    for (index in 0..value.size) {
                        if (index > 0) {
                            context.updateLastIndex(index)
                        }
                        match (directInner) {
                            case Some(direct) => direct.writeDirect(value[index], writer)
                            case None => inner.write(value[index], writer)
                        }
                    }
                } finally {
                    context.popPath()
                }
            }
            writer.endArray()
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

    public func writeCompactRaw(value: Array<T>, writer: GeneratedSupportV1Writer): Unit {

        writeCompactWithCursor(value, writer, GeneratedSupportV1.writeCursor(writer))
    }

    public func supportsCompactCursorWrite(): Bool { supportsCompactRaw() }

    public func writeCompactWithCursor(value: Array<T>, writer: GeneratedSupportV1Writer,
        rawWriter: GeneratedSupportV1WriteCursor): Unit {

        let context = GeneratedSupportV1.writeState(writer)

        let _ = context
        context.enterValue()
        try {
            rawWriter.reserveRawCollectionCapacity(value.size)
            rawWriter.writeRawBeginArray()
            if (!value.isEmpty()) {
                // writeCompactRaw is reachable only after supportsCompactRaw
                // has confirmed this invariant.
                context.pushIndex(0)
                try {
                    for (index in 0..value.size) {
                        if (index > 0) {
                            rawWriter.writeRawByte(b',')
                            context.updateLastIndex(index)
                        }
                        match (cursorWriteInner) {
                            case Some(raw) => raw.writeCompactWithCursor(value[index], writer, rawWriter)
                            case None => compactRawInner.getOrThrow().writeCompactRaw(value[index], writer)
                        }
                    }
                } finally {
                    context.popPath()
                }
            }
            rawWriter.writeRawEndArray()
        } finally {
            context.leaveValue()
        }
    }

    public func read(reader: JsonReader): Array<T> {

        let context = GeneratedSupportV1.readState(reader)

        let _ = context
        context.enterValue()
        try {
            let result = ArrayList<T>()
            reader.startArray()
            var index: Int64 = 0
            while (reader.hasArrayItem()) {
                context.pushIndex(index)
                try {
                    result.add(inner.read(reader))
                } finally {
                    context.popPath()
                }
                index++
            }
            reader.endArray()
            return result.toArray()
        } finally {
            context.leaveValue()
        }
    }

    public func readFast(reader: GeneratedSupportV1Reader): Array<T> {
        readFastDirect(GeneratedSupportV1.readFastReader(reader))
    }

    public func readFastDirect(reader: JsonFastReader): Array<T> {
        let directFast = match (directFastInner) {
            case Some(value) => value
            case None => return readFastWithCursor(reader, GeneratedSupportV1.readCursor(reader))
        }
        let context = reader.generatedReadStateV1()
        context.enterValue()
        try {
            reader.startRawArray()
            if (!reader.hasRawArrayItem(true)) {
                reader.endRawArray()
                return Array<T>()
            }
            let capacity = reader.suggestRawCollectionCapacity()
            let result = if (capacity > 4) {
                ArrayList<T>(capacity)
            } else {
                ArrayList<T>()
            }
            readSequenceElementsDirect(reader, context, directFast, result)
            reader.endRawArray()
            return result.toArray()
        } finally {
            context.leaveValue()
        }
    }

    public func readFastWithCursor(reader: GeneratedSupportV1Reader,
        cursor: GeneratedSupportV1ReadCursor): Array<T> {

        let context = GeneratedSupportV1.readState(reader)

        let _ = context
        context.enterValue()
        try {
            cursor.startRawArray()
            if (!cursor.hasRawArrayItem(true)) {
                cursor.endRawArray()
                return Array<T>()
            }
            let capacity = cursor.suggestRawCollectionCapacity()
            let result = if (capacity > 4) {
                ArrayList<T>(capacity)
            } else {
                ArrayList<T>()
            }
            readSequenceElementsWithCursor(reader, cursor, context, cursorReadInner, fastInner, result)
            cursor.endRawArray()
            return result.toArray()
        } finally {
            context.leaveValue()
        }
    }
}

internal class ArrayListJsonCodec<T> <: GeneratedCodecV1<ArrayList<T>> &
    GeneratedDirectFastReadCodecV1<ArrayList<T>> &
    GeneratedCursorReadCodecV1<ArrayList<T>> & GeneratedCompactWriteCodecV1<ArrayList<T>> &
    GeneratedCursorWriteCodecV1<ArrayList<T>> & GeneratedStableCompactWriteCodecV1 {
    private let inner: JsonCodec<T>
    private let fastInner: GeneratedCodecV1<T>
    private let directFastInner: Option<GeneratedDirectFastReadCodecV1<T>>
    private let directInner: Option<GeneratedDirectWriteCodecV1<T>>
    private let compactRawInner: Option<GeneratedCompactWriteCodecV1<T>>
    private let compactRawArrayListInner: Option<GeneratedCompactArrayListElementCodecV1<T>>
    private let cursorReadInner: Option<GeneratedCursorReadCodecV1<T>>
    private let cursorWriteInner: Option<GeneratedCursorWriteCodecV1<T>>

    public init(inner: JsonCodec<T>) {
        this.inner = inner
        this.fastInner = resolvedGeneratedCodecV1(inner)
        this.directFastInner = match (inner) {
            case direct: GeneratedDirectFastReadCodecV1<T> => Some(direct)
            case _ => None<GeneratedDirectFastReadCodecV1<T>>
        }
        this.directInner = match (inner) {
            case direct: GeneratedDirectWriteCodecV1<T> => Some(direct)
            case _ => None<GeneratedDirectWriteCodecV1<T>>
        }
        this.compactRawInner = match (inner) {
            case raw: GeneratedCompactWriteCodecV1<T> => Some(raw)
            case _ => None<GeneratedCompactWriteCodecV1<T>>
        }
        this.compactRawArrayListInner = match (inner) {
            case bulk: GeneratedCompactArrayListElementCodecV1<T> => Some(bulk)
            case _ => None<GeneratedCompactArrayListElementCodecV1<T>>
        }
        let (readCursor, writeCursor) = sequenceCursors(inner)
        this.cursorReadInner = readCursor
        this.cursorWriteInner = writeCursor
    }

    public func write(value: ArrayList<T>, writer: JsonWriter): Unit {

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
            writer.startArray()
            var index: Int64 = 0
            if (!value.isEmpty()) {
                context.pushIndex(0)
                try {
                    for (position in 0..value.size) {
                        if (index > 0) {
                            context.updateLastIndex(index)
                        }
                        inner.write(value[position], writer)
                        index++
                    }
                } finally {
                    context.popPath()
                }
            }
            writer.endArray()
        } finally {
            context.leaveValue()
        }
    }

    public func writeDirect(value: ArrayList<T>, writer: GeneratedSupportV1Writer): Unit {

        let context = GeneratedSupportV1.writeState(writer)

        let _ = context
        if (supportsCompactRaw() && writer.tryBeginGeneratedCompactRawValue()) {
            writeCompactRaw(value, writer)
            return
        }
        context.enterValue()
        try {
            writer.startArray()
            var index: Int64 = 0
            if (!value.isEmpty()) {
                context.pushIndex(0)
                try {
                    for (position in 0..value.size) {
                        if (index > 0) {
                            context.updateLastIndex(index)
                        }
                        match (directInner) {
                            case Some(direct) => direct.writeDirect(value[position], writer)
                            case None => inner.write(value[position], writer)
                        }
                        index++
                    }
                } finally {
                    context.popPath()
                }
            }
            writer.endArray()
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

    public func writeCompactRaw(value: ArrayList<T>, writer: GeneratedSupportV1Writer): Unit {

        let context = GeneratedSupportV1.writeState(writer)

        let _ = context
        if (let Some(bulk) <- compactRawArrayListInner) {
            bulk.writeCompactRawArrayList(value, writer)
            return
        }
        writeCompactWithCursor(value, writer, GeneratedSupportV1.writeCursor(writer))
    }

    public func supportsCompactCursorWrite(): Bool { supportsCompactRaw() }

    public func writeCompactWithCursor(value: ArrayList<T>, writer: GeneratedSupportV1Writer,
        rawWriter: GeneratedSupportV1WriteCursor): Unit {

        let context = GeneratedSupportV1.writeState(writer)
        context.enterValue()
        try {
            rawWriter.reserveRawCollectionCapacity(value.size)
            rawWriter.writeRawBeginArray()
            var index: Int64 = 0
            if (!value.isEmpty()) {
                // writeCompactRaw is reachable only after supportsCompactRaw
                // has confirmed this invariant.
                context.pushIndex(0)
                try {
                    for (position in 0..value.size) {
                        if (index > 0) {
                            rawWriter.writeRawByte(b',')
                            context.updateLastIndex(index)
                        }
                        match (cursorWriteInner) {
                            case Some(raw) => raw.writeCompactWithCursor(value[position], writer, rawWriter)
                            case None => compactRawInner.getOrThrow().writeCompactRaw(value[position], writer)
                        }
                        index++
                    }
                } finally {
                    context.popPath()
                }
            }
            rawWriter.writeRawEndArray()
        } finally {
            context.leaveValue()
        }
    }

    public func read(reader: JsonReader): ArrayList<T> {

        let context = GeneratedSupportV1.readState(reader)

        let _ = context
        context.enterValue()
        try {
            let result = ArrayList<T>()
            reader.startArray()
            var index: Int64 = 0
            while (reader.hasArrayItem()) {
                context.pushIndex(index)
                try {
                    result.add(inner.read(reader))
                } finally {
                    context.popPath()
                }
                index++
            }
            reader.endArray()
            return result
        } finally {
            context.leaveValue()
        }
    }

    public func readFast(reader: GeneratedSupportV1Reader): ArrayList<T> {
        readFastDirect(GeneratedSupportV1.readFastReader(reader))
    }

    public func readFastDirect(reader: JsonFastReader): ArrayList<T> {
        let directFast = match (directFastInner) {
            case Some(value) => value
            case None => return readFastWithCursor(reader, GeneratedSupportV1.readCursor(reader))
        }
        let context = reader.generatedReadStateV1()
        context.enterValue()
        try {
            reader.startRawArray()
            if (!reader.hasRawArrayItem(true)) {
                reader.endRawArray()
                return ArrayList<T>()
            }
            let capacity = reader.suggestRawCollectionCapacity()
            let result = if (capacity > 4) {
                ArrayList<T>(capacity)
            } else {
                ArrayList<T>()
            }
            readSequenceElementsDirect(reader, context, directFast, result)
            reader.endRawArray()
            return result
        } finally {
            context.leaveValue()
        }
    }

    public func readFastWithCursor(reader: GeneratedSupportV1Reader,
        cursor: GeneratedSupportV1ReadCursor): ArrayList<T> {

        let context = GeneratedSupportV1.readState(reader)

        let _ = context
        context.enterValue()
        try {
            cursor.startRawArray()
            if (!cursor.hasRawArrayItem(true)) {
                cursor.endRawArray()
                return ArrayList<T>()
            }
            let capacity = cursor.suggestRawCollectionCapacity()
            let result = if (capacity > 4) {
                ArrayList<T>(capacity)
            } else {
                ArrayList<T>()
            }
            readSequenceElementsWithCursor(reader, cursor, context, cursorReadInner, fastInner, result)
            cursor.endRawArray()
            return result
        } finally {
            context.leaveValue()
        }
    }
}

internal class Int64ArrayListJsonCodec <: GeneratedCodecV1<ArrayList<Int64>> &
    GeneratedCursorReadCodecV1<ArrayList<Int64>> &
    GeneratedCursorWriteCodecV1<ArrayList<Int64>> {
    public func write(value: ArrayList<Int64>, writer: JsonWriter): Unit {
        let context = GeneratedSupportV1.writeState(writer)
        let _ = context
        context.enterValue()
        try {
            if (jsonTryWriteCompactInt64ArrayList(writer, value)) {
                return
            }
            writer.startArray()
            for (index in 0..value.size) {
                writer.writeInt64(value[index])
            }
            writer.endArray()
        } finally {
            context.leaveValue()
        }
    }
    public func read(reader: JsonReader): ArrayList<Int64> {
        let context = GeneratedSupportV1.readState(reader)
        let _ = context
        ArrayListJsonCodec<Int64>(Int64Json).read(reader)
    }
    public func readFast(reader: GeneratedSupportV1Reader): ArrayList<Int64> {
        readFastWithCursor(reader, GeneratedSupportV1.readCursor(reader))
    }
    public func readFastWithCursor(reader: GeneratedSupportV1Reader,
        cursor: GeneratedSupportV1ReadCursor): ArrayList<Int64> {
        let context = GeneratedSupportV1.readState(reader)
        let _ = context
        context.enterValue()
        try {
            if (let Some(result) <- jsonTryReadNativeInt64ArrayListV1(reader)) {
                return result
            }
            cursor.startRawArray()
            if (!cursor.hasRawArrayItem(true)) {
                cursor.endRawArray()
                return ArrayList<Int64>()
            }
            let result = ArrayList<Int64>(cursor.suggestRawArrayCapacity())
            var first = true
            while (cursor.hasRawArrayItem(first)) {
                cursor.beforeRawArrayItem(first)
                result.add(cursor.readRawInt64())
                first = false
            }
            cursor.endRawArray()
            return result
        } finally {
            context.leaveValue()
        }
    }
    public func supportsCompactCursorWrite(): Bool { true }
    public func writeCompactWithCursor(value: ArrayList<Int64>, writer: GeneratedSupportV1Writer,
        cursor: GeneratedSupportV1WriteCursor): Unit {
        let _ = cursor
        let context = GeneratedSupportV1.writeState(writer)
        context.enterValue()
        try {
            if (!jsonTryWriteCompactInt64ArrayList(writer, value)) {
                throw JsonException("Compact raw codec is unavailable")
            }
        } finally {
            context.leaveValue()
        }
    }
}

func readFastStringList(reader: GeneratedSupportV1Reader, context: GeneratedReadStateV1): ArrayList<String> {
    context.enterValue()
    try {
        reader.startRawArray()
        if (!reader.hasRawArrayItem(true)) {
            reader.endRawArray()
            return ArrayList<String>()
        }
        let result = ArrayList<String>(reader.suggestRawArrayCapacity())
        context.pushIndex(0)
        try {
            var first = true
            do {
                reader.beforeRawArrayItem(first)
                if (!first) { context.updateLastIndex(result.size) }
                result.add(reader.readRawString())
                first = false
            } while (reader.hasRawArrayItem(false))
        } finally {
            context.popPath()
        }
        reader.endRawArray()
        result
    } finally {
        context.leaveValue()
    }
}

internal class StringArrayListJsonCodec <: GeneratedCodecV1<ArrayList<String>> &
    GeneratedCursorReadCodecV1<ArrayList<String>> &
    GeneratedCursorWriteCodecV1<ArrayList<String>> {
    public func write(value: ArrayList<String>, writer: JsonWriter): Unit {
        let context = GeneratedSupportV1.writeState(writer)
        let _ = context
        context.enterValue()
        try {
            if (jsonTryWriteCompactStringArrayList(writer, value)) {
                return
            }
            writer.startArray()
            for (index in 0..value.size) {
                writer.writeString(value[index])
            }
            writer.endArray()
        } finally {
            context.leaveValue()
        }
    }

    public func read(reader: JsonReader): ArrayList<String> {

        let context = GeneratedSupportV1.readState(reader)

        let _ = context
        context.enterValue()
        try {
            let result = ArrayList<String>()
            reader.startArray()
            while (reader.hasArrayItem()) {
                result.add(reader.readString())
            }
            reader.endArray()
            return result
        } finally {
            context.leaveValue()
        }
    }

    public func readFast(reader: GeneratedSupportV1Reader): ArrayList<String> {

        readFastWithCursor(reader, GeneratedSupportV1.readCursor(reader))
    }

    public func readFastWithCursor(reader: GeneratedSupportV1Reader,
        cursor: GeneratedSupportV1ReadCursor): ArrayList<String> {
        readFastStringList(cursor.generatedReaderV1(), GeneratedSupportV1.readState(reader))
    }
    public func supportsCompactCursorWrite(): Bool { true }
    public func writeCompactWithCursor(value: ArrayList<String>, writer: GeneratedSupportV1Writer,
        cursor: GeneratedSupportV1WriteCursor): Unit {
        let _ = cursor
        let context = GeneratedSupportV1.writeState(writer)
        context.enterValue()
        try {
            if (!jsonTryWriteCompactStringArrayList(writer, value)) {
                throw JsonException("Compact raw codec is unavailable")
            }
        } finally {
            context.leaveValue()
        }
    }
}
