package agent_store

import agent_domain.*
import agent_runtime.*
import std.convert.*
import std.collection.*
import oros.json.*
import json_support.*

public struct ContinuationPosition {
    public let revision: Int64
    public let commitSequence: Int64

    public init(revision: Int64, commitSequence: Int64) {
        this.revision = revision
        this.commitSequence = commitSequence
    }
}

// Single authoritative commit-sequence allocator for thread_commit_heads.
// Returns the allocated sequence directly so callers never re-query last_sequence.
public func allocateCommitSequence(transaction: SqliteTransaction, threadId: ThreadId): Int64 {
    let head = transaction.query(
        "SELECT last_sequence FROM thread_commit_heads WHERE thread_id=?",
        [SqlParameter.Text(threadId.value)]
    )
    if (head.isEmpty()) {
        transaction.execute(
            "INSERT INTO thread_commit_heads(thread_id,last_sequence) VALUES (?,1)",
            [SqlParameter.Text(threadId.value)]
        )
        1
    } else {
        let current = parseStoreInt(head[0].required(0), "thread commit sequence")
        if (current >= Int64.Max) {
            throw IllegalStateException("thread commit sequence overflow")
        }
        let next = current + 1
        transaction.execute(
            "UPDATE thread_commit_heads SET last_sequence=? WHERE thread_id=? AND last_sequence=?",
            [SqlParameter.Int64Value(next), SqlParameter.Text(threadId.value), SqlParameter.Int64Value(current)]
        )
        requireStoreChanged(transaction, "thread commit sequence raced")
        next
    }
}

// Reads the current live continuation row by joining the pointer register
// (run_continuations) with the immutable fact table (run_continuation_facts)
// and normalized request snapshot table (run_request_snapshots).
// Returns (revision, factPayload, registerDigest, activeAttemptId, commitSeq,
//          requestSnapshotDigest, requestSnapshotPayload).
public func loadCurrentContinuationRow(
    transaction: SqliteTransaction,
    runId: RunId
): ?(Int64, String, String, ?String, Int64, ?String, ?String) {
    let rows = transaction.query(
        "SELECT c.revision,f.payload,c.digest,c.active_attempt_id,c.updated_commit_sequence," +
            "f.digest,c.phase,f.phase,f.commit_sequence,f.request_snapshot_digest,s.payload " +
            "FROM run_continuations c JOIN run_continuation_facts f " +
            "ON f.run_id=c.run_id AND f.revision=c.revision " +
            "LEFT JOIN run_request_snapshots s " +
            "ON s.run_id=f.run_id AND s.snapshot_digest=f.request_snapshot_digest " +
            "WHERE c.run_id=?",
        [SqlParameter.Text(runId.value)]
    )
    if (rows.isEmpty()) { return None }
    let row = rows[0]
    let registerDigest = row.required(2)
    let factDigest = row.required(5)
    let registerPhase = row.required(6)
    let factPhase = row.required(7)
    let registerSeq = parseStoreInt(row.required(4), "continuation commit sequence")
    let factSeq = parseStoreInt(row.required(8), "fact commit sequence")
    if (registerDigest != factDigest || registerPhase != factPhase || registerSeq != factSeq) {
        throw IllegalStateException("run_continuations pointer register diverges from fact row")
    }
    Some((
        parseStoreInt(row.required(0), "continuation revision"),
        row.required(1),
        registerDigest,
        row[3],
        registerSeq,
        row[9],
        row[10]
    ))
}

public func loadRunContinuation(
    transaction: SqliteTransaction,
    runId: RunId
): ?RunContinuation {
    match (loadCurrentContinuationRow(transaction, runId)) {
        case None => None
        case Some((_, payload, digest, activeAttempt, _, reqDigest, reqPayload)) =>
            let decoded = decodeRunContinuationFact(
                payload,
                requestPayload: reqPayload,
                expectedRequestDigest: reqDigest
            )
            if (decoded.runId.value != runId.value || decoded.digest != digest) {
                throw IllegalStateException("RunContinuation register identity or digest mismatch")
            }
            let expectedAttempt = match (decoded.activeAttemptId()) {
                case Some(id) => Some(id.value)
                case None => None<String>
            }
            if (expectedAttempt != activeAttempt) {
                throw IllegalStateException("RunContinuation active_attempt_id index mismatch")
            }
            Some(decoded)
    }
}

// Foreground execution obligation guard migrated from legacy_continuation_bridge.
// Prevents a new model checkpoint or unrelated approval from overwriting
// unsettled foreground operations, pending approvals, external waits, or
// terminalizing phases.
public func requireContinuationForegroundSettled(
    transaction: SqliteTransaction,
    current: RunContinuation,
    next: RunContinuation
): Unit {
    let nextStartsModel = match (next.phase) {
        case RunExecutionPhase.ModelEffectPending(_) | RunExecutionPhase.ModelSettling(_) => true
        case _ => false
    }
    match (current.phase) {
        case RunExecutionPhase.Terminalizing =>
            throw IllegalStateException("terminalizing continuation cannot transition to a new execution phase")
        case RunExecutionPhase.WaitingExternal(wait) =>
            match (next.phase) {
                case RunExecutionPhase.WaitingExternal(nextWait) =>
                    if (nextWait.handleId.value != wait.handleId.value) {
                        throw IllegalStateException("waiting_external cannot switch to a different external handle")
                    }
                case RunExecutionPhase.Checkpoint(_) |
                     RunExecutionPhase.Suspended(_) |
                     RunExecutionPhase.Terminalizing => ()
                case _ => throw IllegalStateException("waiting_external continuation cannot be overwritten before settlement")
            }
        case RunExecutionPhase.ToolEffectPending(opId) =>
            match (next.phase) {
                case RunExecutionPhase.ToolEffectPending(nextOp) =>
                    if (nextOp.value != opId.value) {
                        throw IllegalStateException("tool_effect_pending cannot switch to a different Operation")
                    }
                case RunExecutionPhase.ToolSettling(nextOp) =>
                    if (nextOp.value != opId.value) {
                        throw IllegalStateException("tool_settling cannot settle a different Operation")
                    }
                case RunExecutionPhase.Checkpoint(_) |
                     RunExecutionPhase.Suspended(_) |
                     RunExecutionPhase.Terminalizing => ()
                case _ => throw IllegalStateException("tool_effect_pending cannot be skipped before settlement")
            }
        case RunExecutionPhase.ToolSettling(opId) =>
            match (next.phase) {
                case RunExecutionPhase.ToolSettling(nextOp) =>
                    if (nextOp.value != opId.value) {
                        throw IllegalStateException("tool_settling cannot switch Operations")
                    }
                case RunExecutionPhase.Checkpoint(_) |
                     RunExecutionPhase.ToolBatchReady(_) |
                     RunExecutionPhase.Suspended(_) |
                     RunExecutionPhase.Terminalizing => ()
                case _ => throw IllegalStateException("tool_settling cannot be skipped")
            }
        case RunExecutionPhase.DecisionReady(_, _) =>
            if (nextStartsModel) {
                throw IllegalStateException("decision_ready cannot be overwritten by a new model request before tool dispatch or settlement")
            }
        case RunExecutionPhase.ModelEffectPending(cp) =>
            match (next.phase) {
                case RunExecutionPhase.ModelEffectPending(nextCp) =>
                    if (nextCp.semanticRequestId.value != cp.semanticRequestId.value) {
                        throw IllegalStateException("model_effect_pending cannot be overwritten by an unrelated model request")
                    }
                case RunExecutionPhase.ModelSettling(nextCp) =>
                    if (nextCp.semanticRequestId.value != cp.semanticRequestId.value) {
                        throw IllegalStateException("model_settling cannot settle an unrelated model request")
                    }
                case RunExecutionPhase.DecisionReady(_, _) |
                     RunExecutionPhase.Checkpoint(_) |
                     RunExecutionPhase.Suspended(_) |
                     RunExecutionPhase.Terminalizing => ()
                case _ => throw IllegalStateException("model_effect_pending cannot be skipped to an unrelated phase")
            }
        case RunExecutionPhase.ModelSettling(cp) =>
            match (next.phase) {
                case RunExecutionPhase.ModelSettling(nextCp) =>
                    if (nextCp.semanticRequestId.value != cp.semanticRequestId.value) {
                        throw IllegalStateException("model_settling cannot switch model requests")
                    }
                case RunExecutionPhase.DecisionReady(_, _) |
                     RunExecutionPhase.Checkpoint(_) |
                     RunExecutionPhase.Suspended(_) |
                     RunExecutionPhase.Terminalizing => ()
                case _ => throw IllegalStateException("model_settling cannot be skipped before decision settlement")
            }
        case RunExecutionPhase.WaitingApproval(cp) =>
            match (next.phase) {
                case RunExecutionPhase.WaitingApproval(nextCp) =>
                    let sameApproval = nextCp.approvalId.value == cp.approvalId.value &&
                        nextCp.operationId.value == cp.operationId.value &&
                        nextCp.request.sessionId == cp.request.sessionId &&
                        nextCp.request.callId == cp.request.callId &&
                        nextCp.request.toolName == cp.request.toolName &&
                        nextCp.request.argumentHash == cp.request.argumentHash &&
                        canonicalAgentValue(nextCp.request.preview) == canonicalAgentValue(cp.request.preview)
                    let managedChild = match (nextCp.parentContinuationDigest) {
                        case Some(parentDigest) =>
                            parentDigest == current.digest &&
                                !transaction.query(
                                    "SELECT 1 FROM derived_operation_admissions a " +
                                        "JOIN approvals ap ON ap.operation_id=a.parent_operation_id AND ap.decision='approved' " +
                                        "WHERE a.parent_operation_id=? AND a.operation_id=?",
                                    [SqlParameter.Text(cp.operationId.value), SqlParameter.Text(nextCp.operationId.value)]
                                ).isEmpty()
                        case None => false
                    }
                    if (!sameApproval && !managedChild) {
                        throw IllegalStateException("waiting_approval cannot be replaced by an unrelated approval")
                    }
                case RunExecutionPhase.ToolEffectPending(nextOp) =>
                    if (nextOp.value != cp.operationId.value) {
                        throw IllegalStateException("tool_effect_pending must match the approved Operation")
                    }
                    requireApprovalEvidenceForSettlement(transaction, cp.operationId)
                case RunExecutionPhase.Checkpoint(_) | RunExecutionPhase.Terminalizing =>
                    requireApprovalEvidenceForSettlement(transaction, cp.operationId)
                case RunExecutionPhase.Suspended(_) => ()
                case _ => throw IllegalStateException("waiting_approval cannot be overwritten by a model checkpoint")
            }
        case _ => ()
    }
    // WorkDebt foreground obligation protection: unsettled operations, pending
    // approvals, external waits, active attempts, uncommitted decisions, active
    // child runs, owned tasks, unclaimed inputs, and deferred contexts must
    // never be silently discarded when advancing to a new model execution phase.
    if (nextStartsModel) {
        let debt = current.workDebt
        if (!debt.waitingExternal.isEmpty() || !debt.unsettledOperations.isEmpty() ||
            !debt.pendingApprovals.isEmpty() || !debt.uncommittedDecisions.isEmpty() ||
            !debt.activeChildRuns.isEmpty() || !debt.ownedTasks.isEmpty() ||
            !debt.unclaimedInputs.isEmpty() || !debt.deferredContexts.isEmpty()) {
            throw IllegalStateException("unsettled WorkDebt cannot be overwritten by a new model request")
        }
        if (!debt.activeAttempts.isEmpty()) {
            let nextAttempt = next.activeAttemptId()
            var carriesOnlyMatchingAttempt = false
            if (debt.activeAttempts.size == 1) {
                if (let Some(attemptId) <- nextAttempt) {
                    if (debt.activeAttempts[0].value == attemptId.value) {
                        carriesOnlyMatchingAttempt = true
                    }
                }
            }
            if (!carriesOnlyMatchingAttempt) {
                throw IllegalStateException("unsettled active Attempt in WorkDebt cannot be overwritten by a new model request")
            }
        }
    }
    if (let Some(batch) <- current.toolBatch) {
        if (!batch.isComplete()) {
            if (nextStartsModel) {
                throw IllegalStateException("incomplete ToolBatch cannot be overwritten by a new model request")
            }
        } else if (nextStartsModel) {
            // Verify completed tool batch operations have committed Operation state,
            // durable Receipt, and canonical ToolResult item before next model request.
            let runRows = transaction.query(
                "SELECT thread_id FROM runs WHERE id=?",
                [SqlParameter.Text(current.runId.value)]
            )
            if (runRows.size != 1) {
                throw IllegalStateException("completed ToolBatch Run is missing")
            }
            let threadId = ThreadId(runRows[0].required(0))
            for (opId in batch.operationIds) {
                if (!approvalBatchOperationKnown(transaction, current.runId, threadId, current.turnId, opId)) {
                    throw IllegalStateException("completed ToolBatch lacks committed Receipt and canonical ToolResult before next model request")
                }
            }
        }
    }
}

func requireApprovalEvidenceForSettlement(
    transaction: SqliteTransaction,
    operationId: OperationId
): Unit {
    let rows = transaction.query(
        "SELECT 1 WHERE EXISTS (SELECT 1 FROM approval_decisions WHERE operation_id=?) " +
            "OR EXISTS (SELECT 1 FROM approvals WHERE operation_id=? AND decision IN ('approved','rejected')) " +
            "OR EXISTS (SELECT 1 FROM operation_receipts WHERE operation_id=? AND outcome <> 'unknown')",
        [
            SqlParameter.Text(operationId.value),
            SqlParameter.Text(operationId.value),
            SqlParameter.Text(operationId.value)
        ]
    )
    if (rows.isEmpty()) {
        throw IllegalStateException("waiting_approval cannot settle without durable approval or non-unknown receipt evidence")
    }
}

// Single authoritative RunContinuation persistence function.
// Accepts an already-open SQLite transaction, never starts its own transaction,
// never mutates threads.revision, stores RunRequestSnapshot once in
// run_request_snapshots (S + R * P), and uniformly maintains
// run_continuation_facts, run_continuations (Option B pointer register),
// and active_attempt_id.
public func persistContinuation(
    transaction: SqliteTransaction,
    threadId: ThreadId,
    expectedRevision: ?Int64,
    value: RunContinuation,
    observedAtMillis: Int64,
    enforceForegroundGuard!: Bool = true,
    allowRequestSnapshotUpdate!: Bool = false
): ContinuationPosition {
    if (!value.isSealed()) {
        throw IllegalArgumentException("persistContinuation requires a sealed RunContinuation")
    }
    if (observedAtMillis < 0) {
        throw IllegalArgumentException("observedAtMillis must not be negative")
    }
    let existingRow = loadCurrentContinuationRow(transaction, value.runId)
    let currentMaxRevision: Int64 = match (existingRow) {
        case Some((liveRev, _, _, _, _, _, _)) => liveRev
        case None =>
            let maxRevRows = transaction.query(
                "SELECT COALESCE(MAX(revision),0) FROM run_continuation_facts WHERE run_id=?",
                [SqlParameter.Text(value.runId.value)]
            )
            parseStoreInt(maxRevRows[0].required(0), "max continuation revision")
    }
    if (let Some(expected) <- expectedRevision) {
        if (expected != currentMaxRevision) {
            throw IllegalStateException(
                "RunContinuation revision conflict: expected " + expected.toString() +
                ", actual " + currentMaxRevision.toString()
            )
        }
    }
    var candidate = value
    var existingReqDigest: ?String = None
    var existingReqPayload: ?String = None
    if (let Some((liveRev, livePayload, liveDigest, liveAttempt, liveSeq, liveReqDigest, liveReqPayload)) <- existingRow) {
        existingReqDigest = liveReqDigest
        existingReqPayload = liveReqPayload
        let previous = decodeRunContinuationFact(
            livePayload,
            requestPayload: liveReqPayload,
            expectedRequestDigest: liveReqDigest
        )
        let previousAttempt = match (previous.activeAttemptId()) {
            case Some(id) => Some(id.value)
            case None => None<String>
        }
        if (previous.runId.value != value.runId.value || previous.digest != liveDigest ||
            previousAttempt != liveAttempt) {
            throw IllegalStateException("existing RunContinuation register fails integrity verification")
        }
        // Idempotent replay only when caller did not require a new explicit CAS step
        // and the exact sealed digest + phase + active attempt match the current live row.
        let candidateAttempt = match (candidate.activeAttemptId()) {
            case Some(id) => Some(id.value)
            case None => None<String>
        }
        if (expectedRevision.isNone() && liveDigest == candidate.digest &&
            runExecutionPhaseName(previous.phase) == runExecutionPhaseName(candidate.phase) &&
            liveAttempt == candidateAttempt) {
            return ContinuationPosition(liveRev, liveSeq)
        }
        // Preserve ContextBoundaryState across ContextCompiling/ContextReady when absent.
        candidate = preserveContextBoundaryOnCompilation(previous, candidate)
        if (enforceForegroundGuard) {
            requireContinuationForegroundSettled(transaction, previous, candidate)
        }
    }
    if (currentMaxRevision >= Int64.Max) {
        throw IllegalStateException("RunContinuation revision overflow")
    }
    let nextRevision = currentMaxRevision + 1
    let (factPayload, requestPayload, requestDigest) = encodeRunContinuationFact(candidate)
    if (let (Some(reqPayload), Some(reqDigest)) <- (requestPayload, requestDigest)) {
        // Fast path: unchanged request snapshot already verified on current live row.
        let sameAsCurrent = existingReqDigest == Some(reqDigest) && existingReqPayload == Some(reqPayload)
        if (!sameAsCurrent) {
            let snapRows = transaction.query(
                "SELECT payload FROM run_request_snapshots WHERE run_id=? AND snapshot_digest=?",
                [SqlParameter.Text(candidate.runId.value), SqlParameter.Text(reqDigest)]
            )
            if (snapRows.isEmpty()) {
                if (!allowRequestSnapshotUpdate) {
                    let anySnap = transaction.query(
                        "SELECT snapshot_digest FROM run_request_snapshots WHERE run_id=? LIMIT 1",
                        [SqlParameter.Text(candidate.runId.value)]
                    )
                    if (!anySnap.isEmpty()) {
                        throw IllegalStateException("RunRequestSnapshot is immutable once bound to a Run")
                    }
                }
                transaction.execute(
                    "INSERT INTO run_request_snapshots(run_id,snapshot_digest,payload,created_at_millis) " +
                        "VALUES (?,?,?,?)",
                    [
                        SqlParameter.Text(candidate.runId.value),
                        SqlParameter.Text(reqDigest),
                        SqlParameter.Text(reqPayload),
                        SqlParameter.Int64Value(observedAtMillis)
                    ]
                )
            } else if (snapRows[0].required(0) != reqPayload) {
                throw IllegalStateException("RunRequestSnapshot digest collision or tampering detected")
            }
        }
    }
    let sequence = allocateCommitSequence(transaction, threadId)
    let phaseName = runExecutionPhaseName(candidate.phase)
    let activeAttemptParam: SqlParameter = match (candidate.activeAttemptId()) {
        case Some(attemptId) => SqlParameter.Text(attemptId.value)
        case None => SqlParameter.Null
    }
    let requestDigestParam: SqlParameter = match (requestDigest) {
        case Some(d) => SqlParameter.Text(d)
        case None => SqlParameter.Null
    }
    transaction.execute(
        "INSERT INTO run_continuation_facts(" +
            "run_id,thread_id,revision,commit_sequence,phase,payload,digest,request_snapshot_digest,created_at_millis" +
            ") VALUES (?,?,?,?,?,?,?,?,?)",
        [
            SqlParameter.Text(candidate.runId.value),
            SqlParameter.Text(threadId.value),
            SqlParameter.Int64Value(nextRevision),
            SqlParameter.Int64Value(sequence),
            SqlParameter.Text(phaseName),
            SqlParameter.Text(factPayload),
            SqlParameter.Text(candidate.digest),
            requestDigestParam,
            SqlParameter.Int64Value(observedAtMillis)
        ]
    )
    transaction.execute(
        "INSERT INTO run_continuations(" +
            "run_id,schema_version,revision,phase,digest,updated_commit_sequence,active_attempt_id" +
            ") VALUES (?,?,?,?,?,?,?) ON CONFLICT(run_id) DO UPDATE SET " +
            "schema_version=excluded.schema_version,revision=excluded.revision," +
            "phase=excluded.phase,digest=excluded.digest," +
            "updated_commit_sequence=excluded.updated_commit_sequence," +
            "active_attempt_id=excluded.active_attempt_id",
        [
            SqlParameter.Text(candidate.runId.value),
            SqlParameter.Int64Value(RUN_CONTINUATION_SCHEMA_VERSION),
            SqlParameter.Int64Value(nextRevision),
            SqlParameter.Text(phaseName),
            SqlParameter.Text(candidate.digest),
            SqlParameter.Int64Value(sequence),
            activeAttemptParam
        ]
    )
    ContinuationPosition(nextRevision, sequence)
}

func preserveContextBoundaryOnCompilation(
    previous: RunContinuation,
    next: RunContinuation
): RunContinuation {
    if (next.contextBoundary().isSome()) { return next }
    let inherited = match (previous.contextBoundary()) {
        case Some(boundary) => boundary
        case None => return next
    }
    match (next.phase) {
        case RunExecutionPhase.ContextCompiling(data) =>
            if (next.runId.value != previous.runId.value || next.turnId.value != previous.turnId.value ||
                next.laneId.value != previous.laneId.value ||
                next.compositionSnapshotId.value != previous.compositionSnapshotId.value ||
                next.modelLaneSnapshotId.value != previous.modelLaneSnapshotId.value) {
                throw IllegalStateException("context boundary enclosure changed during compilation")
            }
            let updatedPhase = RunExecutionPhase.ContextCompiling(ContextCompilingPhaseData(
                reason: data.reason,
                previousToolSetId: data.previousToolSetId,
                toolSetId: data.toolSetId,
                boundary: Some(inherited)
            ))
            sealRunContinuation(RunContinuation(
                next.runId, next.laneId, next.turnId, next.stepOrdinal, updatedPhase,
                next.compositionSnapshotId, next.modelLaneSnapshotId,
                request: next.request, contextManifestId: next.contextManifestId,
                toolBatch: next.toolBatch, toolLoopState: next.toolLoopState,
                workDebt: next.workDebt, recoveryPolicyVersion: next.recoveryPolicyVersion
            ))
        case RunExecutionPhase.ContextReady(manifestId, _) =>
            if (next.runId.value != previous.runId.value || next.turnId.value != previous.turnId.value ||
                next.laneId.value != previous.laneId.value ||
                next.compositionSnapshotId.value != previous.compositionSnapshotId.value ||
                next.modelLaneSnapshotId.value != previous.modelLaneSnapshotId.value) {
                throw IllegalStateException("context boundary enclosure changed during compilation")
            }
            let updatedPhase = RunExecutionPhase.ContextReady(manifestId, Some(inherited))
            sealRunContinuation(RunContinuation(
                next.runId, next.laneId, next.turnId, next.stepOrdinal, updatedPhase,
                next.compositionSnapshotId, next.modelLaneSnapshotId,
                request: next.request, contextManifestId: next.contextManifestId,
                toolBatch: next.toolBatch, toolLoopState: next.toolLoopState,
                workDebt: next.workDebt, recoveryPolicyVersion: next.recoveryPolicyVersion
            ))
        case _ => next
    }
}

// Single authoritative RunContinuation removal with tombstone fact so revision
// monotonicity is strictly preserved even if a continuation is later recreated.
public func removeContinuation(
    transaction: SqliteTransaction,
    threadId: ThreadId,
    runId: RunId,
    expectedRevision: ?Int64,
    observedAtMillis: Int64
): ContinuationPosition {
    if (observedAtMillis < 0) {
        throw IllegalArgumentException("observedAtMillis must not be negative")
    }
    let maxRevRows = transaction.query(
        "SELECT COALESCE(MAX(revision),0) FROM run_continuation_facts WHERE run_id=?",
        [SqlParameter.Text(runId.value)]
    )
    let currentMaxRevision = parseStoreInt(maxRevRows[0].required(0), "max continuation revision")
    if (let Some(expected) <- expectedRevision) {
        if (expected != currentMaxRevision) {
            throw IllegalStateException(
                "removeContinuation revision conflict: expected " + expected.toString() +
                ", actual " + currentMaxRevision.toString()
            )
        }
    }
    if (currentMaxRevision >= Int64.Max) {
        throw IllegalStateException("RunContinuation revision overflow on removal")
    }
    let nextRevision = currentMaxRevision + 1
    let sequence = allocateCommitSequence(transaction, threadId)
    transaction.execute(
        "DELETE FROM run_continuations WHERE run_id=?",
        [SqlParameter.Text(runId.value)]
    )
    transaction.execute(
        "INSERT INTO run_continuation_facts(" +
            "run_id,thread_id,revision,commit_sequence,phase,payload,digest,request_snapshot_digest,created_at_millis" +
            ") VALUES (?,?,?,?,'tombstone','','',NULL,?)",
        [
            SqlParameter.Text(runId.value),
            SqlParameter.Text(threadId.value),
            SqlParameter.Int64Value(nextRevision),
            SqlParameter.Int64Value(sequence),
            SqlParameter.Int64Value(observedAtMillis)
        ]
    )
    ContinuationPosition(nextRevision, sequence)
}

// Single authoritative Operation state transition updater on operations.(state, revision).
// No mirror table exists; enforces legalOperationTransition and exact affected row count.
public func updateOperationState(
    transaction: SqliteTransaction,
    operationId: OperationId,
    expectedState: OperationState,
    nextState: OperationState,
    expectedRevision!: ?Int64 = None,
    runId!: ?RunId = None
): Int64 {
    if (!legalOperationTransition(expectedState, nextState)) {
        throw IllegalStateException(
            "illegal Operation state transition: " +
            operationStateName(expectedState) + " -> " + operationStateName(nextState)
        )
    }
    let expectedStateText = operationStateName(expectedState)
    let nextStateText = operationStateName(nextState)
    match (expectedRevision) {
        case Some(rev) =>
            if (rev >= Int64.Max) { throw IllegalStateException("Operation revision overflow") }
            match (runId) {
                case Some(rId) =>
                    transaction.execute(
                        "UPDATE operations SET state=?,revision=revision+1 WHERE id=? AND run_id=? AND state=? AND revision=?",
                        [
                            SqlParameter.Text(nextStateText),
                            SqlParameter.Text(operationId.value),
                            SqlParameter.Text(rId.value),
                            SqlParameter.Text(expectedStateText),
                            SqlParameter.Int64Value(rev)
                        ]
                    )
                case None =>
                    transaction.execute(
                        "UPDATE operations SET state=?,revision=revision+1 WHERE id=? AND state=? AND revision=?",
                        [
                            SqlParameter.Text(nextStateText),
                            SqlParameter.Text(operationId.value),
                            SqlParameter.Text(expectedStateText),
                            SqlParameter.Int64Value(rev)
                        ]
                    )
            }
            requireStoreChanged(transaction, "Operation state/revision CAS failed for " + operationId.value)
            rev + 1
        case None =>
            let rows = match (runId) {
                case Some(rId) =>
                    transaction.query(
                        "SELECT revision FROM operations WHERE id=? AND run_id=? AND state=?",
                        [SqlParameter.Text(operationId.value), SqlParameter.Text(rId.value), SqlParameter.Text(expectedStateText)]
                    )
                case None =>
                    transaction.query(
                        "SELECT revision FROM operations WHERE id=? AND state=?",
                        [SqlParameter.Text(operationId.value), SqlParameter.Text(expectedStateText)]
                    )
            }
            if (rows.size != 1) {
                throw IllegalStateException("Operation not in expected state " + expectedStateText + ": " + operationId.value)
            }
            let rev = parseStoreInt(rows[0].required(0), "Operation revision")
            if (rev >= Int64.Max) { throw IllegalStateException("Operation revision overflow") }
            match (runId) {
                case Some(rId) =>
                    transaction.execute(
                        "UPDATE operations SET state=?,revision=revision+1 WHERE id=? AND run_id=? AND state=? AND revision=?",
                        [
                            SqlParameter.Text(nextStateText),
                            SqlParameter.Text(operationId.value),
                            SqlParameter.Text(rId.value),
                            SqlParameter.Text(expectedStateText),
                            SqlParameter.Int64Value(rev)
                        ]
                    )
                case None =>
                    transaction.execute(
                        "UPDATE operations SET state=?,revision=revision+1 WHERE id=? AND state=? AND revision=?",
                        [
                            SqlParameter.Text(nextStateText),
                            SqlParameter.Text(operationId.value),
                            SqlParameter.Text(expectedStateText),
                            SqlParameter.Int64Value(rev)
                        ]
                    )
            }
            requireStoreChanged(transaction, "Operation state transition raced for " + operationId.value)
            rev + 1
    }
}

// Single authoritative OperationReceipt inserter into operation_receipts.
// Idempotent when an identical receipt already exists; rejects conflicting receipts.
public func insertOperationReceipt(
    transaction: SqliteTransaction,
    receipt: OperationReceipt
): Unit {
    let outcomeText = operationOutcomeName(receipt.outcome)
    let detailEncoded = encodeStoredValue(receipt.detail)
    let verificationEncoded = encodeStoredValue(receipt.verification)
    let existing = transaction.query(
        "SELECT id,outcome,detail,verification FROM operation_receipts WHERE operation_id=?",
        [SqlParameter.Text(receipt.operationId.value)]
    )
    if (!existing.isEmpty()) {
        let row = existing[0]
        if (row.required(0) == receipt.receiptId &&
            row.required(1) == outcomeText &&
            row.required(2) == detailEncoded &&
            row.required(3) == verificationEncoded) {
            return
        }
        throw IllegalStateException("conflicting OperationReceipt already exists for " + receipt.operationId.value)
    }
    transaction.execute(
        "INSERT INTO operation_receipts(id,operation_id,outcome,detail,verification,created_at_millis) " +
            "VALUES (?,?,?,?,?,?)",
        [
            SqlParameter.Text(receipt.receiptId),
            SqlParameter.Text(receipt.operationId.value),
            SqlParameter.Text(outcomeText),
            SqlParameter.Text(detailEncoded),
            SqlParameter.Text(verificationEncoded),
            SqlParameter.Int64Value(receipt.observedAtMillis)
        ]
    )
}

// Single authoritative Run lifecycle transition + run_journal writer.
// Updates runs.state (and optional terminal fields) conditionally on binding + fromState
// and inserts the matching run_journal entry atomically in the same transaction.
public func persistRunTransition(
    transaction: SqliteTransaction,
    binding: RunBinding,
    transition: RunTransition,
    observedAtMillis: Int64,
    cancellationReason!: ?String = None,
    finishedAtMillis!: ?Int64 = None,
    finalUsage!: ?ExecutionUsage = None
): Unit {
    if (!legalRunTransition(transition.from, transition.to)) {
        throw IllegalStateException(
            "illegal Run lifecycle transition: " + runStateName(transition.from) +
            " -> " + runStateName(transition.to)
        )
    }
    let fromText = runStateName(transition.from)
    let toText = runStateName(transition.to)
    let effectiveFinalUsage: ?ExecutionUsage = match (finalUsage) {
        case None => None
        case Some(incoming) =>
            let existingRows = transaction.query(
                "SELECT usage FROM runs WHERE id=?",
                [SqlParameter.Text(binding.runId.value)]
            )
            let prev: ?ExecutionUsage = if (existingRows.size == 1) {
                let raw = existingRows[0].required(0)
                if (raw != "" && raw != "{}" && raw != "o0:") {
                    let existingVal = try { decodeStoredValue(raw) } catch (_: Exception) { objectValue([]) }
                    if (existingVal.unifiedKind == ValueKind.Object && !existingVal.fields.isEmpty()) {
                        Some(decodeExecutionUsageValue(existingVal))
                    } else { None }
                } else { None }
            } else { None }
            let rebuilt = rebuildModelUsageAggregateFromFacts(transaction, binding.runId)
            let hasRebuiltFacts = rebuilt.modelRequests > 0 || rebuilt.internalModelCalls > 0 ||
                rebuilt.inputTokens > 0 || rebuilt.outputTokens > 0 || rebuilt.hasUnknownCost
            let child = if (!incoming.settledChild.isEmpty()) {
                incoming.settledChild
            } else {
                match (prev) {
                    case Some(p) => p.settledChild
                    case None => SettledChildUsage()
                }
            }
            let prevWorkTurns = match (prev) { case Some(p) => p.workTurns; case None => 0 }
            let prevToolCalls = match (prev) { case Some(p) => p.toolCalls; case None => 0 }
            let merged = if (hasRebuiltFacts) {
                // Exact decomposition: direct physical model usage comes from the
                // authoritative deduplicated run_model_usage fact table, while
                // settled child-run consumption comes from settledChild. Never
                // merge overlapping snapshots with field-wise max.
                let totalInput = saturatedStoreAdd(rebuilt.inputTokens, child.inputTokens)
                let totalOutput = saturatedStoreAdd(rebuilt.outputTokens, child.outputTokens)
                let totalReasoning = saturatedStoreAdd(rebuilt.reasoningTokens, child.reasoningTokens)
                let totalCacheRead = saturatedStoreAdd(rebuilt.cacheReadTokens, child.cacheReadTokens)
                let totalCacheWrite = saturatedStoreAdd(rebuilt.cacheWriteTokens, child.cacheWriteTokens)
                let totalKnownCost = saturatedStoreAdd(rebuilt.knownCostMicros, child.knownCostMicros)
                let totalUnknown = rebuilt.hasUnknownCost || child.hasUnknownCost
                let hasPriced = rebuilt.costMicros.isSome() || rebuilt.knownCostMicros > 0 ||
                    child.hasPricedSample || child.knownCostMicros > 0
                let totalCost: ?Int64 = if (totalUnknown || !hasPriced) { None } else { Some(totalKnownCost) }
                ExecutionUsage(
                    workTurns: max(prevWorkTurns, incoming.workTurns),
                    modelRequests: max(rebuilt.modelRequests, incoming.modelRequests),
                    internalModelCalls: max(rebuilt.internalModelCalls, incoming.internalModelCalls),
                    toolCalls: max(prevToolCalls, incoming.toolCalls),
                    inputTokens: totalInput,
                    outputTokens: totalOutput,
                    reasoningTokens: totalReasoning,
                    cacheReadTokens: totalCacheRead,
                    cacheWriteTokens: totalCacheWrite,
                    costMicros: totalCost,
                    hasUnknownCost: totalUnknown,
                    knownCostMicros: totalKnownCost,
                    settledChild: child
                )
            } else {
                match (prev) {
                    case None => incoming
                    case Some(p) =>
                        let unknown = p.hasUnknownCost || incoming.hasUnknownCost
                        let knownCost = max(p.knownCostMicros, incoming.knownCostMicros)
                        let hasPriced = p.costMicros.isSome() || incoming.costMicros.isSome() || knownCost > 0
                        ExecutionUsage(
                            workTurns: max(p.workTurns, incoming.workTurns),
                            modelRequests: max(p.modelRequests, incoming.modelRequests),
                            internalModelCalls: max(p.internalModelCalls, incoming.internalModelCalls),
                            toolCalls: max(p.toolCalls, incoming.toolCalls),
                            inputTokens: max(p.inputTokens, incoming.inputTokens),
                            outputTokens: max(p.outputTokens, incoming.outputTokens),
                            reasoningTokens: max(p.reasoningTokens, incoming.reasoningTokens),
                            cacheReadTokens: max(p.cacheReadTokens, incoming.cacheReadTokens),
                            cacheWriteTokens: max(p.cacheWriteTokens, incoming.cacheWriteTokens),
                            costMicros: if (unknown || !hasPriced) { None } else { Some(knownCost) },
                            hasUnknownCost: unknown,
                            knownCostMicros: knownCost,
                            settledChild: child
                        )
                }
            }
            Some(merged)
    }
    match ((finishedAtMillis, effectiveFinalUsage)) {
        case (Some(finishedAt), Some(usage)) =>
            transaction.execute(
                "UPDATE runs SET state=?,usage=?,finished_at_millis=?,cancellation_reason=? " +
                    "WHERE id=? AND thread_id=? AND turn_id=? AND epoch=? AND state=?",
                [
                    SqlParameter.Text(toText),
                    SqlParameter.Text(encodeStoredValue(encodeExecutionUsageValue(usage))),
                    SqlParameter.Int64Value(finishedAt),
                    match (cancellationReason) { case Some(r) => SqlParameter.Text(r); case None => SqlParameter.Null },
                    SqlParameter.Text(binding.runId.value),
                    SqlParameter.Text(binding.threadId.value),
                    SqlParameter.Text(binding.turnId.value),
                    SqlParameter.Int64Value(binding.epoch),
                    SqlParameter.Text(fromText)
                ]
            )
        case (Some(finishedAt), None) =>
            transaction.execute(
                "UPDATE runs SET state=?,finished_at_millis=?,cancellation_reason=? " +
                    "WHERE id=? AND thread_id=? AND turn_id=? AND epoch=? AND state=?",
                [
                    SqlParameter.Text(toText),
                    SqlParameter.Int64Value(finishedAt),
                    match (cancellationReason) { case Some(r) => SqlParameter.Text(r); case None => SqlParameter.Null },
                    SqlParameter.Text(binding.runId.value),
                    SqlParameter.Text(binding.threadId.value),
                    SqlParameter.Text(binding.turnId.value),
                    SqlParameter.Int64Value(binding.epoch),
                    SqlParameter.Text(fromText)
                ]
            )
        case (None, Some(usage)) =>
            transaction.execute(
                "UPDATE runs SET state=?,usage=? " +
                    "WHERE id=? AND thread_id=? AND turn_id=? AND epoch=? AND state=?",
                [
                    SqlParameter.Text(toText),
                    SqlParameter.Text(encodeStoredValue(encodeExecutionUsageValue(usage))),
                    SqlParameter.Text(binding.runId.value),
                    SqlParameter.Text(binding.threadId.value),
                    SqlParameter.Text(binding.turnId.value),
                    SqlParameter.Int64Value(binding.epoch),
                    SqlParameter.Text(fromText)
                ]
            )
        case (None, None) =>
            transaction.execute(
                "UPDATE runs SET state=? " +
                    "WHERE id=? AND thread_id=? AND turn_id=? AND epoch=? AND state=?",
                [
                    SqlParameter.Text(toText),
                    SqlParameter.Text(binding.runId.value),
                    SqlParameter.Text(binding.threadId.value),
                    SqlParameter.Text(binding.turnId.value),
                    SqlParameter.Int64Value(binding.epoch),
                    SqlParameter.Text(fromText)
                ]
            )
    }
    requireStoreChanged(transaction, "Run lifecycle transition CAS failed: " + fromText + " -> " + toText)
    insertRunJournalEntry(transaction, binding.runId, transition, observedAtMillis)
}

public func insertRunJournalEntry(
    transaction: SqliteTransaction,
    runId: RunId,
    transition: RunTransition,
    observedAtMillis: Int64
): Unit {
    let payload = encodeStoredValue(objectValue([
        ValueField("from", textValue(runStateName(transition.from))),
        ValueField("to", textValue(runStateName(transition.to))),
        ValueField("reason", textValue(transition.reason))
    ]))
    let existing = transaction.query(
        "SELECT kind,payload FROM run_journal WHERE run_id=? AND sequence=?",
        [SqlParameter.Text(runId.value), SqlParameter.Int64Value(transition.sequence)]
    )
    if (existing.isEmpty()) {
        transaction.execute(
            "INSERT INTO run_journal(run_id,sequence,kind,payload,created_at_millis) VALUES (?,?,?,?,?)",
            [
                SqlParameter.Text(runId.value),
                SqlParameter.Int64Value(transition.sequence),
                SqlParameter.Text("state_transition"),
                SqlParameter.Text(payload),
                SqlParameter.Int64Value(observedAtMillis)
            ]
        )
    } else if (existing.size != 1 || existing[0].required(0) != "state_transition" ||
        existing[0].required(1) != payload) {
        throw IllegalStateException("Run transition sequence already has different evidence")
    }
}

public func insertAuditEvent(
    transaction: SqliteTransaction,
    threadId: ?ThreadId,
    runId: ?RunId,
    operationId: ?OperationId,
    kind: String,
    payload: String,
    observedAtMillis: Int64,
    commitSequence: Int64
): Unit {
    transaction.execute(
        "INSERT INTO audit_events(thread_id,run_id,operation_id,kind,payload,created_at_millis,commit_sequence) " +
            "VALUES (?,?,?,?,?,?,?)",
        [
            match (threadId) { case Some(id) => SqlParameter.Text(id.value); case None => SqlParameter.Null },
            match (runId) { case Some(id) => SqlParameter.Text(id.value); case None => SqlParameter.Null },
            match (operationId) { case Some(id) => SqlParameter.Text(id.value); case None => SqlParameter.Null },
            SqlParameter.Text(kind),
            SqlParameter.Text(payload),
            SqlParameter.Int64Value(observedAtMillis),
            SqlParameter.Int64Value(commitSequence)
        ]
    )
}

public func hasRecordedModelUsageForAttempt(
    transaction: SqliteTransaction,
    runId: RunId,
    attemptId: String
): Bool {
    let trimmed = attemptId.trimAscii()
    if (trimmed == "") { return false }
    !transaction.query(
        "SELECT 1 FROM run_model_usage WHERE run_id=? AND attempt_id=? AND attempt_id<>'' LIMIT 1",
        [SqlParameter.Text(runId.value), SqlParameter.Text(trimmed)]
    ).isEmpty()
}

// Constant-SQL-count incremental usage update on runs.usage inside the same
// transaction as inserting into run_model_usage (0 full-table scans; O(log N)
// B-tree operations). Deduplicates idempotently by attempt_id (when provided)
// or request_sequence without comparing wall-clock created_at_millis.
// Rejects conflicting usage facts for the same identity.
public func recordModelUsageSampleInTransaction(
    transaction: SqliteTransaction,
    sample: RunModelUsageSample
): ExecutionUsage {
    let runId = sample.runId
    let roleName = modelLaneRoleName(sample.role)
    let runRows = transaction.query(
        "SELECT usage FROM runs WHERE id=?",
        [SqlParameter.Text(runId.value)]
    )
    if (runRows.size != 1) {
        throw IllegalStateException("Run missing when recording model usage sample: " + runId.value)
    }
    let current = decodeRunUsageColumn(runRows[0].required(0))
    if (sample.attemptId != "") {
        let byAttempt = transaction.query(
            "SELECT role,estimated_input_tokens,actual_input_tokens,output_tokens,reasoning_tokens," +
                "cache_read_tokens,cache_write_tokens,cost_micros FROM run_model_usage " +
                "WHERE run_id=? AND attempt_id=? AND attempt_id<>''",
            [SqlParameter.Text(runId.value), SqlParameter.Text(sample.attemptId)]
        )
        if (!byAttempt.isEmpty()) {
            let row = byAttempt[0]
            let existingCost: ?Int64 = match (row[7]) {
                case Some(text) => Some(parseStoreInt(text, "existing cost_micros"))
                case None => None
            }
            if (row.required(0) == roleName &&
                parseStoreInt(row.required(1), "est") == sample.estimatedInputTokens &&
                parseStoreInt(row.required(2), "act") == sample.actual.inputTokens &&
                parseStoreInt(row.required(3), "out") == sample.actual.outputTokens &&
                parseStoreInt(row.required(4), "reas") == sample.actual.reasoningTokens &&
                parseStoreInt(row.required(5), "cr") == sample.actual.cacheReadTokens &&
                parseStoreInt(row.required(6), "cw") == sample.actual.cacheWriteTokens &&
                existingCost == sample.actual.costMicros) {
                return current
            }
            throw IllegalStateException(
                "conflicting model usage sample for run " + runId.value +
                " attempt_id " + sample.attemptId
            )
        }
    }
    var effectiveSequence = sample.requestSequence
    let existing = transaction.query(
        "SELECT role,estimated_input_tokens,actual_input_tokens,output_tokens,reasoning_tokens," +
            "cache_read_tokens,cache_write_tokens,cost_micros,attempt_id FROM run_model_usage " +
            "WHERE run_id=? AND request_sequence=?",
        [SqlParameter.Text(runId.value), SqlParameter.Int64Value(sample.requestSequence)]
    )
    if (!existing.isEmpty()) {
        let row = existing[0]
        let existingAttemptId = row.required(8)
        if (sample.attemptId != "" && existingAttemptId != sample.attemptId) {
            // Distinct physical attempt collided on caller-estimated sequence
            // (e.g., interleaved internal call + main call); allocate next monotonic sequence.
            let maxRows = transaction.query(
                "SELECT COALESCE(MAX(request_sequence),0) FROM run_model_usage WHERE run_id=?",
                [SqlParameter.Text(runId.value)]
            )
            effectiveSequence = saturatedStoreAdd(parseStoreInt(maxRows[0].required(0), "max request_sequence"), 1)
        } else {
            let existingCost: ?Int64 = match (row[7]) {
                case Some(text) => Some(parseStoreInt(text, "existing cost_micros"))
                case None => None
            }
            if (row.required(0) == roleName &&
                parseStoreInt(row.required(1), "est") == sample.estimatedInputTokens &&
                parseStoreInt(row.required(2), "act") == sample.actual.inputTokens &&
                parseStoreInt(row.required(3), "out") == sample.actual.outputTokens &&
                parseStoreInt(row.required(4), "reas") == sample.actual.reasoningTokens &&
                parseStoreInt(row.required(5), "cr") == sample.actual.cacheReadTokens &&
                parseStoreInt(row.required(6), "cw") == sample.actual.cacheWriteTokens &&
                existingCost == sample.actual.costMicros) {
                return current
            }
            throw IllegalStateException(
                "conflicting model usage sample for run " + runId.value +
                " request_sequence " + sample.requestSequence.toString()
            )
        }
    }
    transaction.execute(
        "INSERT INTO run_model_usage(" +
            "run_id,request_sequence,role,estimated_input_tokens,actual_input_tokens," +
            "output_tokens,reasoning_tokens,cache_read_tokens,cache_write_tokens," +
            "cost_micros,created_at_millis,attempt_id) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
        [
            SqlParameter.Text(runId.value),
            SqlParameter.Int64Value(effectiveSequence),
            SqlParameter.Text(roleName),
            SqlParameter.Int64Value(sample.estimatedInputTokens),
            SqlParameter.Int64Value(sample.actual.inputTokens),
            SqlParameter.Int64Value(sample.actual.outputTokens),
            SqlParameter.Int64Value(sample.actual.reasoningTokens),
            SqlParameter.Int64Value(sample.actual.cacheReadTokens),
            SqlParameter.Int64Value(sample.actual.cacheWriteTokens),
            match (sample.actual.costMicros) { case Some(c) => SqlParameter.Int64Value(c); case None => SqlParameter.Null },
            SqlParameter.Int64Value(sample.observedAtMillis),
            SqlParameter.Text(sample.attemptId)
        ]
    )
    let isInternal = isInternalModelLaneRoleName(roleName)
    // Match ResourceLedger semantics: every physical model request increments
    // modelRequests; internal calls additionally increment internalModelCalls.
    let nextModelRequests = saturatedStoreAdd(current.modelRequests, 1)
    let nextInternalCalls = if (isInternal) { saturatedStoreAdd(current.internalModelCalls, 1) } else { current.internalModelCalls }
    let nextInput = saturatedStoreAdd(current.inputTokens, sample.actual.inputTokens)
    let nextOutput = saturatedStoreAdd(current.outputTokens, sample.actual.outputTokens)
    let nextReasoning = saturatedStoreAdd(current.reasoningTokens, sample.actual.reasoningTokens)
    let nextCacheRead = saturatedStoreAdd(current.cacheReadTokens, sample.actual.cacheReadTokens)
    let nextCacheWrite = saturatedStoreAdd(current.cacheWriteTokens, sample.actual.cacheWriteTokens)
    let nextKnownCost = match (sample.actual.costMicros) {
        case Some(c) => saturatedStoreAdd(current.knownCostMicros, c)
        case None => current.knownCostMicros
    }
    let nextUnknownCost = current.hasUnknownCost || sample.actual.costMicros.isNone()
    let nextCost: ?Int64 = if (nextUnknownCost) {
        None
    } else {
        match (sample.actual.costMicros) {
            case Some(_) => Some(nextKnownCost)
            case None => None
        }
    }
    let updated = ExecutionUsage(
        workTurns: current.workTurns,
        modelRequests: nextModelRequests,
        internalModelCalls: nextInternalCalls,
        toolCalls: current.toolCalls,
        activeTools: current.activeTools,
        inputTokens: nextInput,
        outputTokens: nextOutput,
        reasoningTokens: nextReasoning,
        cacheReadTokens: nextCacheRead,
        cacheWriteTokens: nextCacheWrite,
        costMicros: nextCost,
        hasUnknownCost: nextUnknownCost,
        knownCostMicros: nextKnownCost,
        settledChild: current.settledChild
    )
    transaction.execute(
        "UPDATE runs SET usage=? WHERE id=?",
        [SqlParameter.Text(encodeStoredValue(encodeExecutionUsageValue(updated))), SqlParameter.Text(runId.value)]
    )
    requireStoreChanged(transaction, "incremental runs.usage update failed")
    updated
}

// Rebuilds model usage totals from run_model_usage facts for verification/audit.
public func rebuildModelUsageAggregateFromFacts(
    transaction: SqliteTransaction,
    runId: RunId,
    baseWorkTurns!: Int64 = 0,
    baseToolCalls!: Int64 = 0
): ExecutionUsage {
    let rows = transaction.query(
        "SELECT role,actual_input_tokens,output_tokens,reasoning_tokens,cache_read_tokens,cache_write_tokens,cost_micros " +
            "FROM run_model_usage WHERE run_id=? ORDER BY request_sequence",
        [SqlParameter.Text(runId.value)]
    )
    var modelRequests: Int64 = 0
    var internalCalls: Int64 = 0
    var inputTokens: Int64 = 0
    var outputTokens: Int64 = 0
    var reasoningTokens: Int64 = 0
    var cacheReadTokens: Int64 = 0
    var cacheWriteTokens: Int64 = 0
    var knownCost: Int64 = 0
    var hasAnyCost = false
    var hasUnknownCost = false
    for (row in rows) {
        let role = row.required(0)
        modelRequests = saturatedStoreAdd(modelRequests, 1)
        if (isInternalModelLaneRoleName(role)) {
            internalCalls = saturatedStoreAdd(internalCalls, 1)
        }
        inputTokens = saturatedStoreAdd(inputTokens, parseStoreInt(row.required(1), "actual_input_tokens"))
        outputTokens = saturatedStoreAdd(outputTokens, parseStoreInt(row.required(2), "output_tokens"))
        reasoningTokens = saturatedStoreAdd(reasoningTokens, parseStoreInt(row.required(3), "reasoning_tokens"))
        cacheReadTokens = saturatedStoreAdd(cacheReadTokens, parseStoreInt(row.required(4), "cache_read_tokens"))
        cacheWriteTokens = saturatedStoreAdd(cacheWriteTokens, parseStoreInt(row.required(5), "cache_write_tokens"))
        match (row[6]) {
            case Some(c) =>
                hasAnyCost = true
                knownCost = saturatedStoreAdd(knownCost, parseStoreInt(c, "cost_micros"))
            case None => hasUnknownCost = true
        }
    }
    let finalCost: ?Int64 = if (hasUnknownCost || !hasAnyCost) { None } else { Some(knownCost) }
    ExecutionUsage(
        workTurns: baseWorkTurns,
        modelRequests: modelRequests,
        internalModelCalls: internalCalls,
        toolCalls: baseToolCalls,
        activeTools: 0,
        inputTokens: inputTokens,
        outputTokens: outputTokens,
        reasoningTokens: reasoningTokens,
        cacheReadTokens: cacheReadTokens,
        cacheWriteTokens: cacheWriteTokens,
        costMicros: finalCost,
        hasUnknownCost: hasUnknownCost,
        knownCostMicros: knownCost
    )
}

func isInternalModelLaneRoleName(roleName: String): Bool {
    roleName != "main" && roleName != "subagent"
}

func decodeRunUsageColumn(raw: String): ExecutionUsage {
    if (raw.trimAscii() == "" || raw == "o0:") { return ExecutionUsage() }
    let value = decodeStoredValue(raw)
    if (value.unifiedKind == ValueKind.Object && value.fields.isEmpty()) { return ExecutionUsage() }
    decodeExecutionUsageValue(value)
}

func saturatedStoreAdd(left: Int64, right: Int64): Int64 {
    if (right < 0) { throw IllegalArgumentException("usage delta must not be negative") }
    if (left > Int64.Max - right) { Int64.Max } else { left + right }
}

func parseStoreInt(value: String, label: String): Int64 {
    try { Int64.parse(value) } catch (_: Exception) {
        throw IllegalStateException("invalid integer for " + label + ": " + value)
    }
}
