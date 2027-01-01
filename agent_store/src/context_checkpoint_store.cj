package agent_store

import json_support.*

import oros.json.*

import std.collection.*
import std.convert.*
import agent_domain.*
import agent_runtime.*

public class SqliteContextCheckpointStore <: ContextCheckpointRepository & ContextCheckpointProtocolRead159 {
    private let database: SqliteDatabase

    public init(database: SqliteDatabase) { this.database = database }

    public func save(
        checkpoint: ContextCheckpoint,
        thread: AgentThreadSnapshot,
        createdAtMillis: Int64
    ): Result<Unit> {
        if (createdAtMillis < 0) {
            return checkpointStoreError(
                "context.checkpoint_timestamp_invalid",
                "checkpoint timestamp must not be negative"
            )
        }
        if (checkpoint.threadId.value != thread.thread.id.value) {
            return checkpointStoreError(
                "context.checkpoint_wrong_thread",
                "checkpoint belongs to another Thread"
            )
        }
        match (validateContextCheckpointBoundary(
            thread, checkpoint.coversThroughItemOrdinal
        )) {
            case Result.Ok(_) => ()
            case Result.Err(error) => return Result.Err(error)
        }
        if (checkpoint.sourceDigest != contextSourceDigest(
            thread, checkpoint.coversThroughItemOrdinal
        )) {
            return checkpointStoreError(
                "context.checkpoint_digest_mismatch",
                "checkpoint digest does not bind the canonical Thread prefix"
            )
        }
        match (validateStoredContextCheckpoint(checkpoint)) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
        try {
            let payload = encodeCheckpointPayload(checkpoint)
            if (payload.size > 8388608) { return checkpointStoreError("context.checkpoint_capacity", "checkpoint payload exceeds the durable decoder bound") }
            database.transaction { transaction =>
                requireStoreRow(
                    transaction,
                    "SELECT id FROM threads WHERE id=" + sqliteText(thread.thread.id.value),
                    [thread.thread.id.value],
                    "checkpoint Thread does not exist durably"
                )
                let existing = transaction.query(
                    "SELECT thread_id,covers_through_item_ordinal,projector_version," +
                        "lane_compatibility,source_digest,payload FROM context_checkpoints WHERE id=" +
                        sqliteText(checkpoint.id)
                )
                let expected = [
                    checkpoint.threadId.value,
                    checkpoint.coversThroughItemOrdinal.toString(),
                    checkpoint.projectorVersion, checkpoint.laneCompatibility,
                    checkpoint.sourceDigest, payload
                ]
                if (existing.isEmpty()) {
                    transaction.execute(
                        "INSERT INTO context_checkpoints " +
                            "(id,thread_id,covers_through_item_ordinal,projector_version," +
                            "lane_compatibility,source_digest,payload,created_at_millis) VALUES (" +
                            sqliteText(checkpoint.id) + "," + sqliteText(checkpoint.threadId.value) + "," +
                            checkpoint.coversThroughItemOrdinal.toString() + "," +
                            sqliteText(checkpoint.projectorVersion) + "," +
                            sqliteText(checkpoint.laneCompatibility) + "," +
                            sqliteText(checkpoint.sourceDigest) + "," + sqliteText(payload) + "," +
                            createdAtMillis.toString() + ")"
                    )
                } else {
                    if (existing.size != 1 || existing[0].size != expected.size) {
                        throw IllegalStateException("checkpoint identity is ambiguous")
                    }
                    for (index in 0..expected.size where
                        existing[0].required(index) != expected[index]) {
                        throw IllegalStateException("checkpoint id already has different content")
                    }
                }
            }
            Result.Ok(())
        } catch (error: Exception) {
            checkpointStoreError("context.checkpoint_commit_failed", error.message)
        }
    }

    public func loadLatestMatchingProtocol159(thread: AgentThreadSnapshot, projectorVersion: String,
        protocol: ContextCheckpointProtocol159): ?ContextCheckpoint {
        // Only database-owned protocol text reaches the existing exact query
        // and returned checkpoint. The original lane's text never leaves its
        // closed Runtime comparison. No payload is decoded by this lookup.
        let rows = database.query("SELECT DISTINCT lane_compatibility FROM context_checkpoints WHERE thread_id=" +
            sqliteText(thread.thread.id.value) + " AND projector_version=" + sqliteText(projectorVersion))
        for (row in rows) {
            let candidate = row.required(0)
            if (protocol.matches159(candidate)) { return loadLatest(thread, projectorVersion, candidate) }
        }
        None
    }

    // Incompatible or stale checkpoints are disposable projections, never a
    // recovery failure. Callers rebuild from canonical Items when None.
    public func loadLatest(
        thread: AgentThreadSnapshot,
        projectorVersion: String,
        laneCompatibility: String
    ): ?ContextCheckpoint {
        let rows = database.query(
            "SELECT id,covers_through_item_ordinal,source_digest,payload " +
                "FROM context_checkpoints WHERE thread_id=" +
                sqliteText(thread.thread.id.value) + " AND projector_version=" +
                sqliteText(projectorVersion) + " AND lane_compatibility=" +
                sqliteText(laneCompatibility) + " ORDER BY covers_through_item_ordinal DESC,id DESC"
        )
        for (row in rows) {
            let cover = parseStoreInt(row.required(1), "checkpoint cover")
            if (cover < 1 || cover >= thread.thread.nextItemOrdinal) { continue }
            if (row.required(2) != contextSourceDigest(thread, cover)) { continue }
            match (validateContextCheckpointBoundary(thread, cover)) {
                case Result.Err(_) => continue
                case Result.Ok(_) => ()
            }
            return Some(decodeCheckpointPayload(
                row.required(0), thread.thread.id, cover, row.required(2),
                projectorVersion, laneCompatibility, row.required(3)
            ))
        }
        None
    }
}

func checkpointPayloadValue(checkpoint: ContextCheckpoint): AgentValue {
    let notes = ArrayList<AgentValue>()
    for (note in checkpoint.durableNotes) { notes.add(textValue(note)) }
    let artifacts = ArrayList<AgentValue>()
    for (reference in checkpoint.artifactReferences) { artifacts.add(textValue(reference)) }
    objectValue([
        ValueField("structured_summary", checkpoint.structuredSummary),
        ValueField("active_state", checkpoint.activeState),
        ValueField("active_goal", textValue(checkpoint.activeGoal)),
        ValueField("durable_notes", listValue(notes.toArray())),
        ValueField("artifact_references", listValue(artifacts.toArray()))
    ])
}

func encodeCheckpointPayload(checkpoint: ContextCheckpoint): String { encodeStoredValue(checkpointPayloadValue(checkpoint)) }

// The exact complete payload (including goal/notes/artifact references), not
// only summary text, must fit the existing StoredValueParser byte/depth/count
// contract. This read-only preflight is also used before any overview model
// dispatch. It does not acquire checkpoint or execution authority.
public func validateStoredContextCheckpoint(checkpoint: ContextCheckpoint): Result<Unit> {
    try {
        if (!CheckpointStoredBound().value(checkpointPayloadValue(checkpoint), 0)) {
            return checkpointStoreError("context.checkpoint_capacity", "complete checkpoint exceeds the durable codec boundary") }
        Result.Ok(())
    } catch (_: Exception) { checkpointStoreError("context.checkpoint_capacity", "checkpoint cannot be encoded durably") }
}
class CheckpointStoredBound {
    private var remaining: Int64 = 8388608
    private func take(size: Int64): Bool {
        if (size < 0 || size > remaining) { return false }; remaining -= size; true
    }
    private func frame(size: Int64): Bool { take(size) && take(size.toString().size + 1) }
    func value(item: AgentValue, depth: Int64): Bool {
        if (depth > 64 || !take(1)) { return false }
        match (item.unifiedKind) {
            case ValueKind.Null | ValueKind.Boolean => true
            case ValueKind.Text => frame(item.text.size)
            case ValueKind.Number => frame(item.asNumberText().size)
            case ValueKind.List =>
                if (item.items.size > 1000000 || !frame(item.items.size.toString().size)) { return false }
                for (child in item.items) { if (!value(child, depth + 1)) { return false } }; true
            case ValueKind.Object =>
                if (item.fields.size > 1000000 || !frame(item.fields.size.toString().size)) { return false }
                let names = HashSet<String>()
                for (field in item.fields) {
                    if (names.contains(field.name) || !frame(field.name.size) || !value(field.value, depth + 1)) { return false }
                    names.add(field.name)
                }; true
        }
    }
}

func decodeCheckpointPayload(
    id: String,
    threadId: ThreadId,
    cover: Int64,
    sourceDigest: String,
    projectorVersion: String,
    laneCompatibility: String,
    payload: String
): ContextCheckpoint {
    let value = decodeStoredValue(payload)
    ContextCheckpoint(
        id, threadId, cover, checkpointField(value, "structured_summary"),
        sourceDigest, projectorVersion, laneCompatibility,
        activeState: checkpointField(value, "active_state"),
        activeGoal: checkpointTextField(value, "active_goal"),
        durableNotes: checkpointStringList(value, "durable_notes"),
        artifactReferences: checkpointStringList(value, "artifact_references")
    )
}

func checkpointField(value: AgentValue, name: String): AgentValue {
    match (value.field(name)) {
        case Some(item) => item
        case None => throw IllegalStateException("checkpoint payload field is missing: " + name)
    }
}

func checkpointTextField(value: AgentValue, name: String): String {
    let item = checkpointField(value, name)
    if (item.unifiedKind != ValueKind.Text) {
        throw IllegalStateException("checkpoint payload field is not text: " + name)
    }
    item.text
}

func checkpointStringList(value: AgentValue, name: String): Array<String> {
    let item = checkpointField(value, name)
    if (item.unifiedKind != ValueKind.List) {
        throw IllegalStateException("checkpoint payload field is not a list: " + name)
    }
    let result = ArrayList<String>()
    for (candidate in item.items) {
        if (candidate.unifiedKind != ValueKind.Text) {
            throw IllegalStateException("checkpoint payload list contains a non-text value")
        }
        result.add(candidate.text)
    }
    result.toArray()
}

func checkpointStoreError<T>(code: String, message: String): Result<T> {
    Result.Err(AgentError(AgentErrorKind.RecoveryRequired, code, message))
}
