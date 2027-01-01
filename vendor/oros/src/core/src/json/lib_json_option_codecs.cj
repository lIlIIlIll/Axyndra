/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros.json

internal class OptionJsonCodec<T> <: GeneratedCodecV1<Option<T>> &
    GeneratedCursorReadCodecV1<Option<T>> & GeneratedCompactWriteCodecV1<Option<T>> &
    GeneratedCursorWriteCodecV1<Option<T>> & GeneratedStableCompactWriteCodecV1 {
    private let inner: JsonCodec<T>
    private let directInner: Option<GeneratedDirectWriteCodecV1<T>>
    private let compactRawInner: Option<GeneratedCompactWriteCodecV1<T>>
    private let cursorReadInner: Option<GeneratedCursorReadCodecV1<T>>
    private let cursorWriteInner: Option<GeneratedCursorWriteCodecV1<T>>

    public init(inner: JsonCodec<T>) {
        this.inner = inner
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

    public func write(value: Option<T>, writer: JsonWriter): Unit {

        let context = GeneratedSupportV1.writeState(writer)

        let _ = context
        match (writer) {
            case direct: JsonDirectWriter =>
                writeDirect(value, direct)
                return
            case _ => ()
        }
        match (value) {
            case Some(item) => inner.write(item, writer)
            case None => writer.writeNull()
        }
    }

    public func writeDirect(value: Option<T>, writer: GeneratedSupportV1Writer): Unit {

        let context = GeneratedSupportV1.writeState(writer)

        let _ = context
        if (supportsCompactRaw() && writer.tryBeginGeneratedCompactRawValue()) {
            writeCompactRaw(value, writer)
            return
        }
        match (value) {
            case Some(item) =>
                match (directInner) {
                    case Some(direct) => direct.writeDirect(item, writer)
                    case None => inner.write(item, writer)
                }
            case None => writer.writeNull()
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

    public func writeCompactRaw(value: Option<T>, writer: GeneratedSupportV1Writer): Unit {

        writeCompactWithCursor(value, writer, GeneratedSupportV1.writeCursor(writer))
    }

    public func supportsCompactCursorWrite(): Bool { supportsCompactRaw() }

    public func writeCompactWithCursor(value: Option<T>, writer: GeneratedSupportV1Writer,
        cursor: GeneratedSupportV1WriteCursor): Unit {

        let context = GeneratedSupportV1.writeState(writer)

        let _ = context
        match (value) {
            case Some(item) =>
                match (cursorWriteInner) {
                    case Some(raw) => raw.writeCompactWithCursor(item, writer, cursor)
                    case None => match (compactRawInner) {
                        case Some(raw) => raw.writeCompactRaw(item, writer)
                        case None => throw JsonException("Compact raw codec is unavailable")
                    }
                }
            case None => cursor.writeRawNull()
        }
    }

    public func read(reader: JsonReader): Option<T> {

        let context = GeneratedSupportV1.readState(reader)

        let _ = context
        if (reader.tryReadNull()) {
            return None<T>
        }
        Some(inner.read(reader))
    }

    public func readFast(reader: GeneratedSupportV1Reader): Option<T> {

        readFastWithCursor(reader, GeneratedSupportV1.readCursor(reader))
    }

    public func readFastWithCursor(reader: GeneratedSupportV1Reader,
        cursor: GeneratedSupportV1ReadCursor): Option<T> {

        let context = GeneratedSupportV1.readState(reader)

        let _ = context
        if (cursor.tryReadRawNull()) {
            return None<T>
        }
        match (cursorReadInner) {
            case Some(fast) => Some(fast.readFastWithCursor(reader, cursor))
            case None => Some(readJsonNestedFastWith(inner, reader))
        }
    }
}

internal class StringOptionJsonCodec <: GeneratedCodecV1<Option<String>> &
    GeneratedCursorReadCodecV1<Option<String>> & GeneratedCursorWriteCodecV1<Option<String>> {
    public func write(value: Option<String>, writer: JsonWriter): Unit {
        let context = GeneratedSupportV1.writeState(writer)
        let _ = context
        let _ = context
        match (value) {
            case Some(item) => writer.writeString(item)
            case None => writer.writeNull()
        }
    }

    public func read(reader: JsonReader): Option<String> {

        let context = GeneratedSupportV1.readState(reader)

        let _ = context
        let _ = context
        if (reader.tryReadNull()) {
            return None<String>
        }
        Some(reader.readString())
    }

    public func readFast(reader: GeneratedSupportV1Reader): Option<String> {

        readFastWithCursor(reader, GeneratedSupportV1.readCursor(reader))
    }

    public func readFastWithCursor(reader: GeneratedSupportV1Reader,
        cursor: GeneratedSupportV1ReadCursor): Option<String> {

        let context = GeneratedSupportV1.readState(reader)

        let _ = context
        let _ = context
        if (cursor.tryReadRawNull()) {
            return None<String>
        }
        Some(cursor.readRawString())
    }

    public func supportsCompactCursorWrite(): Bool { true }

    public func writeCompactWithCursor(value: Option<String>, writer: GeneratedSupportV1Writer,
        cursor: GeneratedSupportV1WriteCursor): Unit {
        let _ = writer
        match (value) {
            case Some(item) => cursor.writeRawString(item)
            case None => cursor.writeRawNull()
        }
    }
}
