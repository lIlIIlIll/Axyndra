package agent_store

import std.convert.*
import std.collection.*
import agent_domain.*
import agent_runtime.RpcQueuedStoreFailure113
import agent_runtime.RpcQueuedStorePayment113

public class SqliteInboxStepStore {
    private let database: SqliteDatabase

    public init(database: SqliteDatabase) { this.database = database }

    public func enqueue(entry: DurableInboxEntry): Result<InboxEnqueueOutcome> {
        if (entry.kind == InboxEntryKind.HostService) {
            return inboxConflict<InboxEnqueueOutcome>("host service origins require the owned maintenance start transaction")
        }
        if (entry.status != InboxEntryStatus.Queued || entry.claimedStepId.isSome()) {
            return inboxConflict<InboxEnqueueOutcome>(
                "only a queued Inbox entry may be enqueued"
            )
        }
        let payload = encodeStoredValue(entry.payload)
        try {
            database.transaction { transaction =>
                if (transaction.query(
                    "SELECT 1 FROM lanes WHERE thread_id=? AND lane_id=?",
                    [SqlParameter.Text(entry.threadId.value),
                        SqlParameter.Text(entry.laneId.value)]
                ).size != 1) {
                    return inboxConflict<InboxEnqueueOutcome>(
                        "Inbox entry references an unknown Lane"
                    )
                }
                let existing = transaction.query(
                    "SELECT thread_id,lane_id,kind,payload,status FROM lane_inbox_entries WHERE id=?",
                    [SqlParameter.Text(entry.id.value)]
                )
                if (existing.isEmpty()) {
                    transaction.execute(
                        "INSERT INTO lane_inbox_entries(" +
                            "id,thread_id,lane_id,kind,payload,status,created_at_millis,claimed_step_id,revision" +
                            ") VALUES (?,?,?,?,?,'queued',?,NULL,1)",
                        [
                            SqlParameter.Text(entry.id.value),
                            SqlParameter.Text(entry.threadId.value),
                            SqlParameter.Text(entry.laneId.value),
                            SqlParameter.Text(inboxEntryKindName(entry.kind)),
                            SqlParameter.Text(payload),
                            SqlParameter.Int64Value(entry.createdAtMillis)
                        ]
                    )
                    Result.Ok(InboxEnqueueOutcome.Inserted)
                } else if (existing.size == 1 &&
                    existing[0].required(0) == entry.threadId.value &&
                    existing[0].required(1) == entry.laneId.value &&
                    existing[0].required(2) == inboxEntryKindName(entry.kind) &&
                    existing[0].required(3) == payload) {
                    Result.Ok(inboxEnqueueOutcome(existing[0].required(4)))
                } else {
                    inboxConflict<InboxEnqueueOutcome>(
                        "Inbox entry id already owns different content"
                    )
                }
            }
        } catch (error: Exception) {
            inboxRecovery<InboxEnqueueOutcome>(
                "inbox.enqueue_failed", error.message, entry.id
            )
        }
    }

    // Started local processing is durable and is not selected by queued replay.
    // It is explicitly not a Model Step or a Tool execution receipt.
    public func prepareActualRpcQueuedInput113(value: QueuedRunInitiatorData113, local: Bool,
        allocate: (Int64) -> RpcQueuedStorePayment113,
        retain: (RpcQueuedStoreFailure113) -> Unit): Unit {
        let cell = prepareRpcQueuedStoreCell113(value, allocate, retain)
        try {
            database.transaction { transaction =>
                requireActualRpcQueuedRow113(transaction, value)
                if (local) {
                    transaction.execute("UPDATE lane_inbox_entries SET status='processing',revision=revision+1 " +
                        "WHERE id=? AND status='queued' AND claimed_step_id IS NULL",
                        [SqlParameter.Text(value.entryId.value)])
                    requireStoreChanged(transaction, "local queued input processing was not reserved") }
            }
        } catch (error: Exception) { cell.captureOriginal113(error); throw cell }
        finally { cell.noteProducerFrameEnding113() }
    }

    public func completeReturnedRpcInput113(value: QueuedRunInitiatorData113, local: Bool, accepted: Bool,
        allocate: (Int64) -> RpcQueuedStorePayment113,
        retain: (RpcQueuedStoreFailure113) -> Unit): Unit {
        let cell = prepareRpcQueuedStoreCell113(value, allocate, retain)
        try {
            database.transaction { transaction =>
                let status = actualRpcQueuedStatus113(transaction, value)
                if (local) {
                    if (status != "processing") { throw IllegalStateException("original local input processing changed") }
                    transaction.execute("UPDATE lane_inbox_entries SET status=?,revision=revision+1 " +
                        "WHERE id=? AND status='processing' AND claimed_step_id IS NULL",
                        [SqlParameter.Text(if (accepted) { "applied" } else { "rejected" }),
                            SqlParameter.Text(value.entryId.value)])
                    requireStoreChanged(transaction, "returned local queued input did not settle")
                } else if (!accepted && status == "queued") {
                    // The actual Core handler returned before any Turn claim.
                    transaction.execute("UPDATE lane_inbox_entries SET status='rejected',revision=revision+1 " +
                        "WHERE id=? AND status='queued' AND claimed_step_id IS NULL",
                        [SqlParameter.Text(value.entryId.value)])
                    requireStoreChanged(transaction, "failed unclaimed queued input did not settle")
                } else if (status != "claimed" && status != "applied") {
                    throw IllegalStateException("actual model input has no canonical Turn claim") }
            }
        } catch (error: Exception) { cell.captureOriginal113(error); throw cell }
        finally { cell.noteProducerFrameEnding113() }
    }

    public func actualRpcQueuedInputTerminal113(value: QueuedRunInitiatorData113,
        allocate: (Int64) -> RpcQueuedStorePayment113,
        retain: (RpcQueuedStoreFailure113) -> Unit): Bool {
        let cell = prepareRpcQueuedStoreCell113(value, allocate, retain)
        try {
            database.transaction { transaction =>
                let status = actualRpcQueuedStatus113(transaction, value)
                status == "applied" || status == "rejected" }
        } catch (error: Exception) { cell.captureOriginal113(error); throw cell }
        finally { cell.noteProducerFrameEnding113() }
    }

    public func hasPendingRpcLocalProcessing113(threadId: ThreadId): Result<Bool> {
        try {
            Result<Bool>.Ok(database.scalarInt("SELECT COUNT(*) FROM lane_inbox_entries " +
                "WHERE thread_id=" + sqliteText(threadId.value) +
                " AND status='processing' AND claimed_step_id IS NULL") > 0)
        } catch (_: Exception) { Result<Bool>.Err(AgentError(AgentErrorKind.RecoveryRequired,
            "inbox.rpc_processing_query_failed", "durable local input requires explicit recovery")) }
    }

    public func rejectQueued(entryId: InboxEntryId): Result<Unit> {
        try {
            database.transaction { transaction =>
                let rows = transaction.query(
                    "SELECT status FROM lane_inbox_entries WHERE id=?",
                    [SqlParameter.Text(entryId.value)]
                )
                if (rows.size != 1) {
                    return inboxConflict<Unit>("Inbox entry does not exist")
                }
                if (rows[0].required(0) == "rejected") { return Result.Ok(()) }
                if (rows[0].required(0) != "queued") {
                    return inboxConflict<Unit>("Inbox entry was already delivered")
                }
                transaction.execute(
                    "UPDATE lane_inbox_entries SET status='rejected',revision=revision+1 " +
                        "WHERE id=? AND status='queued'",
                    [SqlParameter.Text(entryId.value)]
                )
                Result.Ok(())
            }
        } catch (error: Exception) {
            inboxRecovery<Unit>("inbox.reject_failed", error.message, entryId)
        }
    }

    public func pendingQueued(
        threadId: ThreadId,
        laneId: LaneId
    ): Result<Array<DurableInboxEntry>> {
        try {
            let rows = database.query(
                "SELECT id,kind,payload,created_at_millis FROM lane_inbox_entries " +
                    "WHERE thread_id=? AND lane_id=? AND status='queued' " +
                    "ORDER BY created_at_millis,id",
                [SqlParameter.Text(threadId.value), SqlParameter.Text(laneId.value)]
            )
            let output = ArrayList<DurableInboxEntry>()
            for (row in rows) {
                output.add(DurableInboxEntry(
                    InboxEntryId(row.required(0)), threadId, laneId,
                    parseInboxEntryKind(row.required(1)),
                    decodeStoredValue(row.required(2)),
                    createdAtMillis: inboxInt(row.required(3), "Inbox timestamp")
                ))
            }
            Result.Ok(output.toArray())
        } catch (error: Exception) {
            inboxRecovery<Array<DurableInboxEntry>>(
                "inbox.pending_read_failed", error.message, InboxEntryId("pending")
            )
        }
    }
}

func inboxEnqueueOutcome(status: String): InboxEnqueueOutcome {
    match (status) {
        case "queued" => InboxEnqueueOutcome.AlreadyQueued
        case "processing" => InboxEnqueueOutcome.AlreadyProcessing
        case "claimed" => InboxEnqueueOutcome.AlreadyClaimed
        case "applied" => InboxEnqueueOutcome.AlreadyApplied
        case "rejected" => InboxEnqueueOutcome.AlreadyRejected
        case "superseded" => InboxEnqueueOutcome.AlreadySuperseded
        case _ => throw IllegalStateException("invalid Inbox status")
    }
}

func parseInboxEntryKind(value: String): InboxEntryKind {
    match (value) {
        case "user_prompt" => InboxEntryKind.UserPrompt
        case "steering" => InboxEntryKind.Steering
        case "context_injection" => InboxEntryKind.ContextInjection
        case "approval_decision" => InboxEntryKind.ApprovalDecision
        case "external_completion" => InboxEntryKind.ExternalCompletion
        case "child_run_message" => InboxEntryKind.ChildRunMessage
        case "cancel" => InboxEntryKind.Cancel
        case "close" => InboxEntryKind.Close
        case "host_service" => InboxEntryKind.HostService
        case _ => throw IllegalStateException("unknown Inbox entry kind")
    }
}

func inboxInt(value: String, name: String): Int64 {
    try { Int64.parse(value) } catch (_: Exception) {
        throw IllegalStateException("invalid " + name)
    }
}

func inboxConflict<T>(message: String): Result<T> {
    Result.Err(AgentError(AgentErrorKind.Conflict, "inbox.conflict", message))
}

func inboxRecovery<T>(code: String, message: String, id: InboxEntryId): Result<T> {
    Result.Err(AgentError(
        AgentErrorKind.RecoveryRequired, code, message,
        fields: [ErrorField("inbox_entry_id", id.value)]
    ))
}
