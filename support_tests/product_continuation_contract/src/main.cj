package product_continuation_contract

import json_support.*

import oros.json.*

import agent_core.*
import agent_domain.*
import agent_product.*
import agent_store.*
import model_adapters.*
import persistence_runtime.*
import tool_runtime.*
import std.fs.*

main(): Int64 {
    match (childPlanWorkerMode204()) { case Some(mode) => return childPlanWorkerMain204(mode); case None => () }
    if (!exists(Path("target"))) { Directory.create("target", recursive: true) }
    let root = Directory.createTemp("target").toString()
    try {
        Directory.create(root + "/workspace", recursive: true)
        let config = ProductConfig(
            settingsRoot: root + "/config",
            stateRoot: root + "/state",
            workspaceRoot: root + "/workspace",
            fixture: true,
            asyncEnabled: false
        )
        let product = openProduct(config: config).value().getOrThrow()
        let runId = RunId("product-restart-run")
        let sessionId = SessionId("product-restart-session")
        let approval = ApprovalRequest(
            OperationId("product-restart-operation"),
            "product-restart-call",
            "write",
            Capability(CapabilityKind.WorkspaceWrite, resource: "result.txt"),
            sessionId: sessionId.value,
            argumentHash: "product-restart-arguments"
        )
        let schema = StructuredOutputSpec(
            "restart_result",
            objectValue([
                ValueField("type", textValue("object")),
                ValueField("properties", objectValue([
                    ValueField("answer", objectValue([
                        ValueField("type", textValue("string"))
                    ]))
                ]))
            ])
        )
        let request = AgentRunRequest(
            runId,
            sessionId,
            "fixture",
            "continue after restart",
            system: "stable system",
            capabilities: CapabilitySet(values: [
                Capability(CapabilityKind.WorkspaceRead),
                Capability(CapabilityKind.WorkspaceWrite),
                Capability(CapabilityKind.PeerMessage)
            ]),
            imageInputs: [ModelImage(
                ModelImageSourceKind.Url,
                "https://example.invalid/restart.png",
                detail: ModelImageDetail.High
            )],
            structuredOutput: Some(schema),
            cachePolicy: ModelCachePolicy.StablePrefix,
            cacheKey: "product-stable-prefix",
            serviceTier: "priority",
            parallelToolCalls: true
        )
        let database = SqliteDatabase(root + "/state/state.db")
        database.execute(
            "INSERT INTO threads VALUES ('product-restart-session',0,'workspace','open',1,'product-restart-turn')"
        )
        database.execute(
            "INSERT INTO turns VALUES ('product-restart-turn','product-restart-session',1,'active','pending','product-restart-run')"
        )
        database.execute(
            "INSERT INTO runs(id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage," +
                "started_at_millis,finished_at_millis,cancellation_reason) VALUES(" +
                "'product-restart-run','product-restart-session','product-restart-turn',1,'waiting_approval'," +
                "'{}','{}','{}','{}',0,NULL,NULL)"
        )
        let continuationRepository = SqliteRunRepository(database)
        continuationRepository.save(RunSnapshot(
            runId,
            sessionId,
            RunState.WaitingApproval
        )).value().getOrThrow()
        product.persistPendingApproval(request, approval).value().getOrThrow()
        let encodedContinuationRow = database.query(
            "SELECT f.payload,c.digest,f.request_snapshot_digest,s.payload FROM run_continuations c " +
                "JOIN run_continuation_facts f ON f.run_id=c.run_id AND f.revision=c.revision " +
                "LEFT JOIN run_request_snapshots s ON s.run_id=f.run_id AND s.snapshot_digest=f.request_snapshot_digest " +
                "WHERE c.run_id='product-restart-run'"
        )[0]
        let encodedContinuation = encodedContinuationRow.required(0)
        let decodedContinuation = decodeRunContinuationFact(
            encodedContinuation,
            requestPayload: encodedContinuationRow[3],
            expectedRequestDigest: encodedContinuationRow[2]
        )
        expect(database.scalarInt(
            "SELECT COUNT(*) FROM pragma_table_info('runs') WHERE name='continuation'"
        ) == 0 && database.scalarInt(
            "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='legacy_run_continuation_imports'"
        ) == 0 && decodedContinuation.approvalCheckpoint().isSome() &&
            decodedContinuation.digest == encodedContinuationRow.required(1),
            "new continuation writes use only the unified Option B pointer register and fact table")
        database.execute(
            "UPDATE run_continuation_facts SET payload='corrupt' " +
                "WHERE run_id='product-restart-run'"
        )
        expect(continuationRepository.continuation(runId).isError(),
            "corrupt continuation fact fails recovery closed")
        database.execute(
            "UPDATE run_continuation_facts SET payload=" + sqliteText(encodedContinuation) +
                " WHERE run_id='product-restart-run'"
        )
        expect(continuationRepository.continuation(runId).isOk(),
            "restored canonical continuation fact loads cleanly")
        database.close()
        product.close().value().getOrThrow()

        let rebuilt = openProduct(config: config).value().getOrThrow()
        let continuation = rebuilt.pendingContinuation(sessionId)
            .value().getOrThrow().getOrThrow()
        let restored = rebuilt.continuationRequest(continuation, SessionId("product-restart-session"), None).value().getOrThrow()
        expect(
            restored.runId.value == runId.value &&
                restored.sessionId.value == sessionId.value &&
                restored.system == "stable system" &&
                restored.imageInputs.size == 1 &&
                restored.imageInputs[0].data == "https://example.invalid/restart.png" &&
                restored.imageInputs[0].detail == ModelImageDetail.High &&
                restored.structuredOutput.isSome() &&
                restored.structuredOutput.getOrThrow().name == "restart_result" &&
                restored.cachePolicy == ModelCachePolicy.StablePrefix &&
                restored.cacheKey == "product-stable-prefix" &&
                restored.capabilities.allows(CapabilityKind.PeerMessage) &&
                restored.parallelToolCalls &&
                restored.toolContext.workspaceRoot == root + "/workspace",
            "product restart restores image, structured output, cache, parallel calls, and fresh ToolContext"
        )
        let originalReq = continuation.request.getOrThrow()
        let oldSchema = originalReq.contextSnapshotPayload.field("schema").getOrThrow().text
        let badContext = parseUnifiedJson(stringifyUnifiedJson(originalReq.contextSnapshotPayload))
        badContext.put("schema", textValue("axyndra.run-context/unsupported"))
        let badReq = RunRequestSnapshot(
            originalReq.model, originalReq.prompt, system: originalReq.system, thinking: originalReq.thinking,
            requestedPolicy: originalReq.requestedPolicy, modelCapabilitiesSnapshot: originalReq.modelCapabilitiesSnapshot,
            resolverVersion: originalReq.resolverVersion, capabilities: originalReq.capabilities,
            initialBudget: originalReq.initialBudget, approvalMode: originalReq.approvalMode,
            autoRetry: originalReq.autoRetry, serviceTier: originalReq.serviceTier, pricing: originalReq.pricing,
            imageInputs: originalReq.imageInputs, structuredOutput: originalReq.structuredOutput,
            cachePolicy: originalReq.cachePolicy, cacheKey: originalReq.cacheKey,
            parallelToolCalls: originalReq.parallelToolCalls, contextSnapshotPayload: badContext,
            contextWindow: originalReq.contextWindow, providerSafetyMargin: originalReq.providerSafetyMargin,
            toolContextPayload: originalReq.toolContextPayload, planContextFacts: originalReq.planContextFacts
        )
        let badContinuation = sealRunContinuation(RunContinuation(
            continuation.runId, continuation.laneId, continuation.turnId, continuation.stepOrdinal,
            continuation.phase, continuation.compositionSnapshotId, continuation.modelLaneSnapshotId,
            request: Some(badReq), contextManifestId: continuation.contextManifestId,
            toolBatch: continuation.toolBatch, toolLoopState: continuation.toolLoopState,
            workDebt: continuation.workDebt, recoveryPolicyVersion: continuation.recoveryPolicyVersion
        ))
        let invalid = rebuilt.continuationRequest(badContinuation, SessionId("product-restart-session"), None)
        expect(invalid.isError() && invalid.error().getOrThrow().code == "context.snapshot_unsupported_or_invalid",
            "public Product continuation decoder returns a typed unsupported context error")
        let corrupted = SqliteDatabase(root + "/state/state.db")
        let stored = SqliteRunRepository(corrupted)
        let originalPending = corrupted.query(
            "SELECT f.payload,c.digest,c.revision,f.request_snapshot_digest FROM run_continuations c JOIN run_continuation_facts f " +
                "ON f.run_id=c.run_id AND f.revision=c.revision WHERE c.run_id='product-restart-run'")[0]
        match (stored.saveContinuation(badContinuation)) {
            case Result.Err(error) => expect(error.kind == AgentErrorKind.Conflict,
                "public continuation writer rejects trusted context drift with typed Conflict: " + error.describe())
            case Result.Ok(_) => throw IllegalStateException("public writer accepted changed pending context")
        }
        expect(corrupted.query(
            "SELECT f.payload FROM run_continuations c JOIN run_continuation_facts f " +
                "ON f.run_id=c.run_id AND f.revision=c.revision WHERE c.run_id='product-restart-run'")[0].required(0) ==
            originalPending.required(0), "rejected pending context mutation preserves exact canonical bytes")
        // Deliberately inject the unsupported inner context schema into the persisted fact + snapshot rows.
        let (invalidEncoded, badReqPayloadOpt, badReqDigestOpt) = encodeRunContinuationFact(badContinuation)
        let badReqPayload = badReqPayloadOpt.getOrThrow()
        let badReqDigest = badReqDigestOpt.getOrThrow()
        let rev = originalPending.required(2)
        corrupted.transaction<Unit> { tx =>
            tx.execute(
                "INSERT OR IGNORE INTO run_request_snapshots(run_id,snapshot_digest,payload,created_at_millis) VALUES ('product-restart-run',?,?,1)",
                [SqlParameter.Text(badReqDigest), SqlParameter.Text(badReqPayload)]
            )
            tx.execute("UPDATE run_continuation_facts SET payload=?,digest=?,request_snapshot_digest=? WHERE run_id='product-restart-run' AND revision=" + rev,
                [SqlParameter.Text(invalidEncoded), SqlParameter.Text(badContinuation.digest), SqlParameter.Text(badReqDigest)])
            tx.execute("UPDATE run_continuations SET digest=? WHERE run_id='product-restart-run' AND revision=" + rev,
                [SqlParameter.Text(badContinuation.digest)])
        }
        let preserved = corrupted.query(
            "SELECT f.payload FROM run_continuations c JOIN run_continuation_facts f " +
                "ON f.run_id=c.run_id AND f.revision=c.revision WHERE c.run_id='product-restart-run'")[0].required(0)
        let approvalCount = corrupted.scalarInt("SELECT COUNT(*) FROM approvals")
        let application = rebuilt.applicationSession(sessionId: Some(sessionId))
        let refused = application.submit("must not replace unsupported continuation")
        expect(refused.isError() && refused.error().getOrThrow().code == "context.snapshot_unsupported_or_invalid" &&
            rebuilt.fixtureProbe.getOrThrow().lastRequest.isNone(),
            "Application construction survives invalid stored context and refuses startup without provider IO")
        expect(application.resumeStartup().isError() &&
            corrupted.scalarInt("SELECT COUNT(*) FROM approvals") == approvalCount &&
            corrupted.query(
                "SELECT f.payload FROM run_continuations c JOIN run_continuation_facts f " +
                    "ON f.run_id=c.run_id AND f.revision=c.revision WHERE c.run_id='product-restart-run'")[0].required(0) == preserved,
            "repeated startup preserves pending approval and exact historical bytes")
        let _ = oldSchema
        corrupted.transaction<Unit> { tx =>
            tx.execute("UPDATE run_continuation_facts SET payload=?,digest=?,request_snapshot_digest=? WHERE run_id='product-restart-run' AND revision=" + rev,
                [SqlParameter.Text(originalPending.required(0)), SqlParameter.Text(originalPending.required(1)), SqlParameter.Text(originalPending.required(3))])
            tx.execute("UPDATE run_continuations SET digest=? WHERE run_id='product-restart-run' AND revision=" + rev,
                [SqlParameter.Text(originalPending.required(1))])
        }
        match (stored.saveContinuation(continuation)) {
            case Result.Err(error) => throw IllegalStateException("restored original pending request is not idempotent: " + error.describe())
            case Result.Ok(_) => ()
        }
        corrupted.close()
        rebuilt.close().value().getOrThrow()
        startupRecoveryNeverFallsBackToStartContract(root)
        planChildInheritanceContract(root)
        planUnadmittedControlContract(root)
        println("product continuation contract passed")
        0
    } finally {
        let _ = removeIfExists(root, recursive: true)
    }
}

func startupRecoveryNeverFallsBackToStartContract(root: String): Unit {
    let stateRoot = root + "/startup-recovery-state"
    let config = ProductConfig(
        settingsRoot: root + "/startup-recovery-config",
        stateRoot: stateRoot,
        workspaceRoot: root + "/workspace",
        fixture: true,
        asyncEnabled: false
    )
    let initialized = openProduct(config: config).value().getOrThrow()
    initialized.close().value().getOrThrow()

    let runId = RunId("startup-recovery-run")
    let sessionId = SessionId("startup-recovery-session")
    let attemptId = ModelAttemptId("startup-recovery-attempt-1")
    let semanticId = SemanticModelRequestId("startup-recovery-semantic")
    let database = SqliteDatabase(stateRoot + "/state.db")
    database.execute(
        "INSERT INTO threads VALUES ('startup-recovery-session',0,'workspace','open',1," +
            "'startup-recovery-turn')"
    )
    database.execute(
        "INSERT INTO turns VALUES ('startup-recovery-turn','startup-recovery-session',1," +
            "'active','pending','startup-recovery-run')"
    )
    database.execute(
        "INSERT INTO runs(id,thread_id,turn_id,epoch,state,lane_snapshot,skill_snapshot,budget,usage," +
            "started_at_millis,finished_at_millis,cancellation_reason) VALUES(" +
            "'startup-recovery-run','startup-recovery-session','startup-recovery-turn',1,'running'," +
            "'{}','{}','{}','{}',0,NULL,NULL)"
    )
    database.execute(
        "INSERT INTO model_attempts(id,semantic_request_id,run_id,parent_attempt_id,attempt_no," +
            "lifecycle,policy,policy_reason,started_at_millis,last_activity_at_millis,completed_at_millis," +
            "provider_request_id,provider_response_id,failure_kind,semantic_request_digest,wire_policy_digest," +
            "dispatch_state,replay_barrier) VALUES ('startup-recovery-attempt-1','startup-recovery-semantic'," +
            "'startup-recovery-run',NULL,1,'created','{}','initial',0,0,NULL,'startup-recovery-request','',''," +
            "'intentionally-tampered-semantic-digest','startup-recovery-wire-digest','prepared','no_barrier')"
    )
    let repository = SqliteRunRepository(database)
    repository.save(RunSnapshot(
        runId, sessionId, RunState.Running, summary: "startup recovery"
    )).value().getOrThrow()
    let requested = RequestedModelPolicy(
        ThinkingLevel.Medium,
        RequestOutputBudget(16384, minVisibleResponseTokens: 1024)
    )
    let capabilities = ModelExecutionCapabilitiesSnapshot(
        "fixture",
        ThinkingCapabilities(
            ThinkingControlMode.Effort,
            supportedLevels: canonicalNonOffThinkingLevels()
        ),
        200000
    )
    let checkpoint = ModelCheckpoint(
        semanticId,
        objectValue([ValueField("model", textValue("fixture"))]),
        "intentionally-tampered-semantic-digest",
        "startup-recovery-wire-digest",
        attemptId,
        attemptId,
        ModelDecisionId("decision-" + attemptId.value),
        UsageRecordId("usage-" + attemptId.value),
        "startup-recovery-turn",
        "startup-recovery-request",
        0
    )
    repository.saveContinuation(RunContinuation(
        runId,
        LaneId("main"),
        SemanticTurnId("startup-recovery-turn"),
        0,
        RunExecutionPhase.ModelEffectPending(checkpoint),
        CompositionSnapshotId("comp-" + runId.value),
        ModelLaneSnapshotId("lane-" + runId.value),
        request: Some(RunRequestSnapshot(
            "fixture",
            "resume instead of starting a replacement run",
            thinking: ThinkingLevel.Medium,
            initialBudget: ResourceBudget(maxOutputTokens: Some(16384)),
            requestedPolicy: Some(requested),
            modelCapabilitiesSnapshot: Some(capabilities),
            contextWindow: 1000000
        ))
    )).value().getOrThrow()
    database.close()

    let recovered = openProduct(config: config).value().getOrThrow()
    let application = recovered.applicationSession(sessionId: Some(sessionId))
    let startupResult = application.submit("must not become a replacement start")
    expect(match (startupResult) {
        case Result.Err(error) => error.kind == AgentErrorKind.RecoveryRequired &&
            error.code == "model.checkpoint_digest_mismatch"
        case Result.Ok(_) => false
    } && recovered.fixtureProbe.getOrThrow().lastRequest.isNone(),
        "startup recovery traverses resume and never falls back to start or provider I/O")
    let repeated = application.resumeStartup()
    expect(match (repeated) {
        case Result.Err(error) => error.code == "model.checkpoint_digest_mismatch"
        case Result.Ok(_) => false
    } && recovered.fixtureProbe.getOrThrow().lastRequest.isNone(),
        "failed startup recovery remains fail-closed without a later start fallback")
    recovered.close().value().getOrThrow()
}

func expect(condition: Bool, message: String): Unit {
    if (!condition) { throw IllegalStateException("contract failed: " + message) }
}
