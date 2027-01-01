package agent_core

import agent_domain.*
import agent_runtime.*
import agent_ports.*
import std.collection.*
import std.sync.*

import tool_runtime.*
class CoreRunControl <: PaidExecutionFailureSink173 & PlanCopyDataConsumer204 {
    let runId: RunId
    let traceId: TraceId
    let source: CancellationSource
    let recoveryPolicy180: ModelAttemptRecoveryPolicy
    let runtime: AgentThreadRuntime
    let ledger: ResourceLedger
    let frozenInitialBudget: ResourceBudget
    private let boundEpochValue = AtomicInt64(0)
    prop boundEpoch: ?Int64 {
        get() {
            let value = boundEpochValue.load()
            if (value > 0) { Some(value) } else { None }
        }
    }
    private let lock = Mutex()
    private let eventLock = Mutex()
    private var settledTerminalState: ?RunState = None
    private var wallStartedAtMillisValue: Int64 = agentUtcMillis()
    private var pressureEventEmittedValue: Bool = false
    private var pressureNoticeCommittedValue: Bool = false
    private var requestCounter: Int64 = 0
    private var turnCounter: Int64 = 0
    private var batchCounter: Int64 = 0
    private var contextReadCounter: Int64 = 0
    private var activeRequestId = ""
    private var activeTurnId: ?TurnId = None
    private var activeBatchId: ?ToolBatchId = None
    private let preparationInputs = HashMap<String, CorePreparationReadInput>()
    private var pendingContextRead: ?CorePendingContextRead = None
    // Routing references only: Host retains all physical cleanup debt.
    private var pendingOwnedExecution: ?CorePendingOwnedExecution = None
    private var pendingOwnedParent: ?CorePendingOwnedParentApproval = None
    private let retainedResultAckDebts=ArrayList<CoreRetainedResultAckDebt>()
    private let retainedFailureCleanupDebts=ArrayList<CoreRetainedFailureCleanupDebt>()
    private var outerFailure333:?OwnedOuterErrorFailure333=None<OwnedOuterErrorFailure333>
    private let outerSupplements333=ArrayList<AgentError>()
    private var outerPublicationBlocked333=false
    private let canonicalDeliveryDebts=ArrayList<CoreOwnedCanonicalDeliveryResource>()
    private let checkpointFailures113 = CoreCheckpointFailureQueue113()
    private var modelInputHead159: ?CoreModelInput159 = None<CoreModelInput159>
    private var coreContextHead159: ?CoreContextFrame159 = None<CoreContextFrame159>
    private var coreContextCollectorActive159 = false
    private var modelInputCollectorActive159 = false
    private var planRequestHead204: ?CorePlanRequestConsumer204 = None<CorePlanRequestConsumer204>
    private var planRequestCollectorActive204 = false
    private var planCopyCatalog204: ?ToolCatalog = None<ToolCatalog>
    private var planCopyPayment204: ?LogicalJsonOwnerReservation = None<LogicalJsonOwnerReservation>
    private var planCopyReadHead204: ?CorePlanCopyAllocation204 = None<CorePlanCopyAllocation204>
    private var catalogSourceHead204: ?CoreCatalogSource204 = None<CoreCatalogSource204>
    private var planCopyHeaders204: Int64 = 0
    private var planCopyClosed204 = false
    private var checkpointReturnWitness113: ?OwnedTaskReturnWitness113 = None<OwnedTaskReturnWitness113>
    private var checkpointProducerQuiet113 = false
    private var contextUpdate: ?ContextReadUpdate = None
    private let scheduledToolSlots = ArrayList<NestedToolSlotFrames>()
    private var cancellationRegistration: ?CancellationRegistration = None
    private var runtimeCancellationRegistration: ?CancellationRegistration = None
    private var frontendCancellationRegistration180: ?CancellationRegistration = None<CancellationRegistration>
    private var closed = false

    init(
        runId: RunId,
        budget: ResourceBudget,
        runtime: AgentThreadRuntime,
        initial!: RunState = RunState.Running,
        turns!: Int64 = 0,
        modelRequests!: Int64 = 0,
        parentCancellation!: ?CancellationToken = None,
        callerCancellation180!: ?CancellationToken = None<CancellationToken>,
        recoveryPolicy180!: ModelAttemptRecoveryPolicy = ModelAttemptRecoveryPolicy(),
        requestCustody204!: ?PlanRequestCustody204 = None<PlanRequestCustody204>,
        initialBudget!: ?ResourceBudget = None
    ) {
        this.runId = runId
        this.traceId = TraceId("trace-" + runId.value)
        this.frozenInitialBudget = initialBudget ?? budget
        let ownedLedger = match (runtime.activeLedger()) {
            case Some(active) => active
            case None => ResourceLedger(budget: budget)
        }
        let deadline = ownedLedger.budget().deadlineMillis.getOrDefault({ => 0 })
        this.source = CancellationSource(parent: parentCancellation, deadlineMillis: deadline)
        this.runtime = runtime
        match (runtime.activeBinding()) {
            case Some(binding) => if (binding.runId.value == runId.value && binding.epoch > 0) {
                boundEpochValue.store(binding.epoch)
            }
            case None => ()
        }
        let _ = initial
        this.ledger = ownedLedger
        this.turnCounter = turns
        this.requestCounter = modelRequests
        this.recoveryPolicy180 = recoveryPolicy180
        retainPlanRequestCustody204(requestCustody204)
        let actualSource180 = source
        match (callerCancellation180) { case Some(token) =>
            frontendCancellationRegistration180 = Some(token.onCancelReturning159({ cause => let _ = actualSource180.cancel(reason: Some(cause)) }))
            case None => () }
    }

    // Sequence allocation, durable append, and live delivery form one ordered
    // event publication step. Parallel tool workers must not persist a later
    // sequence before an earlier worker reaches the repository.
    func serializeEvent(action: () -> Result<Unit>): Result<Unit> {
        eventLock.lock()
        try { action() } finally { eventLock.unlock() }
    }

    func retainContextUpdate(value: ContextReadUpdate): Result<Unit> {
        let currentState = state()
        lock.lock(); try {
            if (isSettledOrSuspendedRunState(currentState) || contextUpdate.isSome()) {
                return Result.Err(AgentError(AgentErrorKind.Conflict, "context.read_update_busy", "another update or settled/suspended Run owns this slot")) }
            // Cancellation can arrive between projection validation and publication.
            match (source.token.check()) {
                case Result.Err(error) => return Result.Err(error)
                case Result.Ok(_) => ()
            }
            contextUpdate = Some(value); Result.Ok(())
        } finally { lock.unlock() }
    }
    func peekContextUpdate(): ?ContextReadUpdate {
        lock.lock(); try { contextUpdate } finally { lock.unlock() }
    }
    func releaseContextUpdate(expected: ContextReadUpdate): Unit {
        lock.lock(); try {
            match (contextUpdate) { case Some(value) => if (refEq(value, expected)) { contextUpdate = None }; case None => () }
        } finally { lock.unlock() }
    }

    func takeContextUpdate(): ?ContextReadUpdate {
        lock.lock(); try { let value = contextUpdate; contextUpdate = None; value } finally { lock.unlock() }
    }

    func preparationInput(item: ItemId): ?CorePreparationReadInput {
        lock.lock(); try { preparationInputs.get(item.value) } finally { lock.unlock() }
    }
    func retainPreparationInput(value: CorePreparationReadInput): Result<Unit> {
        lock.lock()
        try {
            if (preparationInputs.contains(value.parent.canonicalItemId.value) || preparationInputs.size >= 64) {
                return Result.Err(AgentError(AgentErrorKind.Conflict, "context.read_owner_conflict", "preparation owner is repeated or exceeds its bound")) }
            preparationInputs[value.parent.canonicalItemId.value] = value; Result.Ok(())
        } finally { lock.unlock() }
    }
    func releasePreparationInput(item: ItemId): Unit {
        lock.lock(); try { let _ = preparationInputs.remove(item.value) } finally { lock.unlock() }
    }
    func retainPendingRead(value: CorePendingContextRead): Result<Unit> {
        lock.lock(); try {
            if (pendingContextRead.isSome()) { return Result.Err(AgentError(AgentErrorKind.Conflict,
                "context.read_already_waiting", "another read owns the preparation approval slot")) }
            pendingContextRead = Some(value); Result.Ok(())
        } finally { lock.unlock() }
    }
    func pendingRead(operation: OperationId): ?CorePendingContextRead {
        lock.lock(); try {
            match (pendingContextRead) { case Some(value) => if (value.prepared.operationId.value == operation.value) { Some(value) } else { None }
                case None => None }
        } finally { lock.unlock() }
    }
    func releasePendingRead(operation: OperationId): Unit {
        lock.lock(); try {
            match (pendingContextRead) { case Some(value) => if (value.prepared.operationId.value == operation.value) { pendingContextRead = None }
                case None => () }
        } finally { lock.unlock() }
    }

    func retainPendingOwnedExecution(value:CorePendingOwnedExecution):Result<Unit> {
        let currentState = state()
        lock.lock();try {
            if (closed || currentState!=RunState.Running || source.token.isCancelled() ||
                pendingOwnedExecution.isSome() || pendingOwnedParent.isSome() || pendingContextRead.isSome() ||
                value.work.prepared.source.runId.value!=runId.value) { return Result.Err(coreOwnedLiveBusy()) }
            pendingOwnedExecution=Some(value);Result.Ok(())
        } finally { lock.unlock() }
    }
    func replacePendingOwnedExecution(expected:CorePendingOwnedExecution,next:CorePendingOwnedExecution):Result<Unit> {
        let currentState = state()
        lock.lock();try {
            if (closed || currentState!=RunState.Running || source.token.isCancelled() ||
                expected.work.prepared.operationId.value!=next.work.prepared.operationId.value ||
                expected.work.operationPlan204().bindingDigest!=next.work.operationPlan204().bindingDigest ||
                !refEq(expected.work.committed,next.work.committed) || next.work.prepared.source.runId.value!=runId.value) {
                return Result.Err(coreOwnedLiveBusy()) }
            match (pendingOwnedExecution) {
                case Some(value) => if (!refEq(value,expected)) { return Result.Err(coreOwnedLiveBusy()) }
                case None => return Result.Err(coreOwnedLiveBusy())
            }
            pendingOwnedExecution=Some(next);Result.Ok(())
        } finally { lock.unlock() }
    }
    func pendingOwnedExecutionFor(operation:OperationId):?CorePendingOwnedExecution {
        lock.lock();try { match (pendingOwnedExecution) {
            case Some(value) => if (value.publication.childOperationId.value==operation.value) { Some(value) } else { None }
            case None => None
        }} finally { lock.unlock() }
    }
    func releasePendingOwnedExecution(expected:CorePendingOwnedExecution):Unit {
        lock.lock();try { match (pendingOwnedExecution) {
            case Some(value) => if (refEq(value,expected)) { pendingOwnedExecution=None }
            case None => ()
        }} finally { lock.unlock() }
    }
    func retainPendingOwnedParent(value:CorePendingOwnedParentApproval):Result<Unit> {
        let currentState = state()
        lock.lock();try {
            if (closed || currentState!=RunState.Running || source.token.isCancelled() ||
                pendingOwnedExecution.isSome() || pendingOwnedParent.isSome() || pendingContextRead.isSome() ||
                value.work.prepared.source.runId.value!=runId.value) { return Result.Err(coreOwnedLiveBusy()) }
            pendingOwnedParent=Some(value);Result.Ok(())
        } finally { lock.unlock() }
    }
    func pendingOwnedParentFor(operation:OperationId):?CorePendingOwnedParentApproval {
        lock.lock();try { match (pendingOwnedParent) {
            case Some(value) => if (value.work.prepared.operationId.value==operation.value) { Some(value) } else { None }
            case None => None
        }} finally { lock.unlock() }
    }
    func releasePendingOwnedParent(expected:CorePendingOwnedParentApproval):Unit {
        lock.lock();try { match (pendingOwnedParent) {
            case Some(value) => if (refEq(value,expected)) { pendingOwnedParent=None }
            case None => ()
        }} finally { lock.unlock() }
    }
    func replacePendingOwnedParentWithExecution(expected:CorePendingOwnedParentApproval,next:CorePendingOwnedExecution):Result<Unit> {
        let currentState = state()
        lock.lock();try {
            if (closed || currentState!=RunState.Running || source.token.isCancelled() ||
                pendingOwnedExecution.isSome() || pendingContextRead.isSome() ||
                !refEq(expected.work.committed,next.work.committed) ||
                expected.work.prepared.operationId.value!=next.work.prepared.operationId.value ||
                expected.work.operationPlan204().bindingDigest!=next.work.operationPlan204().bindingDigest ||
                next.work.prepared.source.runId.value!=runId.value) { return Result.Err(coreOwnedLiveBusy()) }
            match (pendingOwnedParent) {
                case Some(value) => if (!refEq(value,expected)) { return Result.Err(coreOwnedLiveBusy()) }
                case None => return Result.Err(coreOwnedLiveBusy())
            }
            pendingOwnedParent=None;pendingOwnedExecution=Some(next);Result.Ok(())
        } finally { lock.unlock() }
    }

    // This is resource custody only. It cannot execute, resume, create Source,
    // amend a Receipt or release an uncommitted canonical result.
    func retainResultAckDebt(output:OwnedToolRetainedParentExecution):CoreRetainedResultAckDebt{
        lock.lock();try{
            for(value in retainedResultAckDebts where refEq(value.output,output)){return value}
            let value=CoreRetainedResultAckDebt(output);retainedResultAckDebts.add(value);value
        }finally{lock.unlock()}
    }
    func markResultCanonicalCommitted(value:CoreRetainedResultAckDebt):Unit{
        lock.lock();try{for(actual in retainedResultAckDebts where refEq(actual,value)){
            actual.canonicalCommitted=true}}
        finally{lock.unlock()}
    }
    func releaseResultAckDebt(value:CoreRetainedResultAckDebt):Unit{
        if(!value.output.isAcknowledged()){return}
        // Physical Session ACK does not retire the public canonical DOM
        // aliases retained by coordinator snapshots or extracted AgentValue.
        // Keep the SAME original high-water backing in this sole Run control.
        // No early-close API exists; complete alias retirement remains open.
        if(value.output.isCanonicalBackingRetained()){return}
        lock.lock();try{for(index in 0..retainedResultAckDebts.size){
            if(refEq(retainedResultAckDebts[index],value)){retainedResultAckDebts.remove(at:index);return}}}
        finally{lock.unlock()}
    }
    func retainFailureCleanupDebt(output:OwnedToolRetainedFailureExecution):CoreRetainedFailureCleanupDebt{
        lock.lock();try{
            for(value in retainedFailureCleanupDebts where refEq(value.output,output)){return value}
            let value=CoreRetainedFailureCleanupDebt(output);retainedFailureCleanupDebts.add(value);value
        }finally{lock.unlock()}
    }
    func outerErrorData333():?PluginLivePolicyOuterErrorDataOwner331{
        lock.lock();try{
            for(value in retainedFailureCleanupDebts){match(value.output.outerErrorData333()){
                case Some(data)=>return Some(data);case None=>()}}
            None<PluginLivePolicyOuterErrorDataOwner331>
        }finally{lock.unlock()}
    }
    func blockOuterPublication333():Unit{lock.lock();try{outerPublicationBlocked333=true}finally{lock.unlock()}}
    func isOuterPublicationBlocked333():Bool{lock.lock();try{outerPublicationBlocked333}finally{lock.unlock()}}
    func outerErrorSource333():?PluginLivePolicyPaidOuterErrorSource333{
        lock.lock();try{
            for(value in retainedFailureCleanupDebts){match(coreOwnedOuterErrorSource333(value.output)){
                case Some(source)=>return Some(source);case None=>()}}
            None<PluginLivePolicyPaidOuterErrorSource333>
        }finally{lock.unlock()}
    }
    func retainOuterSupplement333(error:AgentError):Result<Unit>{
        let source=match(outerErrorSource333()){case Some(value)=>value
            case None=>return ownedOuterErrorConsumerError333("run.owned_outer_error_source_missing")}
        match(coreOwnedOuterErrorPayAlias333(source,error)){
            case Result.Err(value)=>blockOuterPublication333();Result.Err(value)
            case Result.Ok(_)=>lock.lock();try{outerSupplements333.add(error);Result.Ok(())}finally{lock.unlock()}}
    }
    func publishOuterFailure333(value:OwnedOuterErrorFailure333):Result<Unit>{
        lock.lock();try{
            if(outerPublicationBlocked333 || outerFailure333.isSome() || !value.matchesRun(runId)){
                return ownedOuterErrorConsumerError333("run.owned_outer_error_binding_changed")}
            for(error in outerSupplements333){match(value.retainSupplement(error)){
                case Result.Err(failure)=>outerPublicationBlocked333=true;return Result.Err(failure);case Result.Ok(_)=>()}}
            outerFailure333=Some(value);Result.Ok(())
        }finally{lock.unlock()}
    }
    func outerFailureData333():?OwnedOuterErrorFailure333{lock.lock();try{outerFailure333}finally{lock.unlock()}}
    func closeOuterPhysicalDebt334(fund:(Int64)->Result<Unit>):Result<Unit>{
        // Count, prepay and capture under the same lock; another retained
        // failure cannot grow the snapshot between its invoice and allocation.
        lock.lock()
        let selected=try{
            match(fund(ownedOuterErrorAdd333(8192,ownedOuterErrorMultiply333(retainedFailureCleanupDebts.size,4096)))){
                case Result.Err(error)=>return Result.Err(error);case Result.Ok(_)=>()}
            retainedFailureCleanupDebts.toArray()
        }finally{lock.unlock()}
        for(value in selected where value.output.outerErrorData333().isSome()){
            match(value.output.closeAfterFailure()){case Result.Err(error)=>return Result.Err(error);case Result.Ok(_)=>()}}
        Result<Unit>.Ok(())
    }
    func releaseFailureCleanupDebt(value:CoreRetainedFailureCleanupDebt):Unit{
        // Physical ACK cannot retire the separately funded data/caller aliases.
        if(value.output.outerErrorData333().isSome()){return}
        if(!value.output.isAcknowledged()){return}
        lock.lock();try{for(index in 0..retainedFailureCleanupDebts.size){
            if(refEq(retainedFailureCleanupDebts[index],value)){retainedFailureCleanupDebts.remove(at:index);return}}}
        finally{lock.unlock()}
    }
    func retainCanonicalDelivery(value: CoreOwnedCanonicalDeliveryResource): Unit {
        lock.lock(); try { canonicalDeliveryDebts.add(value) } finally { lock.unlock() }
    }
    func releaseCanonicalDelivery(value: CoreOwnedCanonicalDeliveryResource): Unit {
        if (!value.isAcknowledged()) { return }
        lock.lock(); try {
            for (at in 0..canonicalDeliveryDebts.size) {
                match (canonicalDeliveryDebts[at] as Object) { case Some(actual) =>
                    match (value as Object) { case Some(expected) => if (refEq(actual, expected)) {
                        canonicalDeliveryDebts.remove(at: at); return }; case None => () }
                    case None => () }
            }
        } finally { lock.unlock() }
    }

    public func captureExecutionFailure173(context: ToolInvocationContext, callId: String,
        consumer: OwnedFailureDataConsumer113, dataOnly: Bool): Result<AgentError> {
        if (context.runId.value != runId.value) {
            return Result<AgentError>.Err(AgentError(AgentErrorKind.PermissionDenied,
                "run.paid_execution_context_mismatch", "paid failure must remain in its actual Run control")) }
        // Original 113 queue pays its holder before creation and preserves
        // the original kind. Its real Storage/Event/caller alias ACKs control
        // retirement. A recoverable Tool result adds DATA only, never fatal.
        Result<AgentError>.Ok(captureCheckpointFailure113(consumer,
            primary: !dataOnly, dataOnly113: dataOnly))
    }

    func captureCheckpointFailure113(consumer: OwnedFailureDataConsumer113, primary!: Bool = true, dataOnly113!: Bool = false): AgentError {
        checkpointFailures113.capture(consumer, primary, dataOnly113)
    }
    func isCheckpointFailureMarker113(error: AgentError): Bool { checkpointFailures113.isMarker(error) }
    func hasCheckpointFailure113(): Bool { checkpointFailures113.hasDebt() }
    func hasCheckpointConsumerFrame113(): Bool { checkpointFailures113.hasActiveConsumerFrame() }
    func checkpointFailureHead113(): ?CoreCheckpointFailureEntry113 { checkpointFailures113.head() }
    func retireCheckpointFailures113(): Result<Unit> { checkpointFailures113.retireReadyHeads() }

    func retainModelInput159(value: CoreModelInput159): Unit {
        lock.lock()
        try { value.next159 = modelInputHead159; modelInputHead159 = Some(value) }
        finally { lock.unlock() }
    }
    private func takeReturnedModelInputHead159(): ?LogicalJsonOwnerReservation {
        var cursor = try { lock.lock(); modelInputHead159 } finally { lock.unlock() }
        while (cursor.isSome()) {
            let value = cursor.getOrThrow()
            // The sole collector never holds the Run lock across the real
            // Future.get helper. Concurrent admission only prepends a node.
            let next = try { lock.lock(); value.next159 } finally { lock.unlock() }
            let payment = value.takeReturnedPayment159()
            if (payment.isSome()) {
                lock.lock()
                try {
                    var prior: ?CoreModelInput159 = None<CoreModelInput159>
                    var selected = modelInputHead159
                    while (selected.isSome()) {
                        let item = selected.getOrThrow()
                        if (refEq(item, value)) {
                            match (prior) { case Some(p) => p.next159 = item.next159
                                case None => modelInputHead159 = item.next159 }
                            item.next159 = None<CoreModelInput159>
                            break
                        }
                        prior = selected; selected = item.next159
                    }
                    removeReturnedModelInputDebt159(value)
                    return payment
                } finally { lock.unlock() }
            }
            // Held is a retained allocation, not an end-of-queue marker.
            cursor = next
        }
        None<LogicalJsonOwnerReservation>
    }
    func collectReturnedModelInputs159(): Unit {
        lock.lock()
        try {
            if (modelInputCollectorActive159) { return }
            modelInputCollectorActive159 = true
        } finally { lock.unlock() }
        try {
            while (true) {
                // All request/Future/action/holder traversal frames returned
                // before closing the selected original-bank invoice.
                match (takeReturnedModelInputHead159()) {
                    case Some(payment) => payment.close()
                    case None => return
                }
            }
        } finally {
            lock.lock()
            try { modelInputCollectorActive159 = false } finally { lock.unlock() }
            collectReturnedCoreContexts159()
            collectReturnedPlanRequests204()
        }
    }

    func retainCoreContextFrame159(frame: CoreContextFrame159): Unit {
        lock.lock()
        try { frame.next159 = coreContextHead159; coreContextHead159 = Some(frame) }
        finally { lock.unlock() }
    }
    private func collectReturnedCoreContexts159(): Unit {
        lock.lock()
        try {
            if (coreContextCollectorActive159) { return }
            coreContextCollectorActive159 = true
        } finally { lock.unlock() }
        try { collectReturnedCoreContextFrame159() }
        finally { lock.lock(); try { coreContextCollectorActive159 = false } finally { lock.unlock() } }
    }
    private func collectReturnedCoreContextFrame159(): Unit {
        // Terminal state alone is not a return proof. All existing pending
        // DATA consumers must be clear and the original task scope must have
        // completed its exact Future.get witnesses, in addition to each
        // concrete Context-producing helper having physically returned.
        if (!planRequestOtherConsumersReturned204()) { return }
        let witness = try { lock.lock(); checkpointReturnWitness113 } finally { lock.unlock() }
        let quiet = match (witness) { case Some(value) => value.allOwnedProducersReturned113()
            case None => try { lock.lock(); checkpointProducerQuiet113 } finally { lock.unlock() } }
        if (!quiet) { return }
        var cursor = try { lock.lock(); coreContextHead159 } finally { lock.unlock() }
        while (cursor.isSome()) {
            let current = cursor.getOrThrow()
            let next = try { lock.lock(); current.next159 } finally { lock.unlock() }
            if (current.returnAfterActualTasks159()) {
                lock.lock()
                try {
                    var previous: ?CoreContextFrame159 = None<CoreContextFrame159>
                    var selected = coreContextHead159
                    while (selected.isSome()) {
                        let actual = selected.getOrThrow()
                        if (refEq(actual, current)) {
                            match (previous) { case Some(value) => value.next159 = actual.next159
                                case None => coreContextHead159 = actual.next159 }
                            actual.next159 = None<CoreContextFrame159>; break
                        }
                        previous = selected; selected = actual.next159
                    }
                } finally { lock.unlock() }
            }
            cursor = next
        }
    }

    func retainPlanRequestCustody204(value: ?PlanRequestCustody204): Unit {
        match (value) { case None => return; case Some(actual) =>
            lock.lock(); try {
                var cursor = planRequestHead204
                while (cursor.isSome()) {
                    let item = cursor.getOrThrow()
                    if (item.matches204(actual)) { return }
                    cursor = item.next204
                }
                let consumer = actual.retainControl204(runId)
                consumer.bindWitness204(checkpointReturnWitness113)
                consumer.next204 = planRequestHead204; planRequestHead204 = Some(consumer)
            } finally { lock.unlock() }
        }
    }
    func bindPlanCopyCatalog204(actual: ToolCatalog): Unit {
        lock.lock(); try {
            if (closed || planCopyClosed204) { throw IllegalStateException("plan copy control has returned") }
            match (planCopyCatalog204) {
                case Some(value) => if (!refEq(value, actual)) { throw IllegalStateException("plan copy Catalog changed") }
                case None => planCopyCatalog204 = Some(actual) }
        } finally { lock.unlock() }
    }
    private func planCopyPayerLocked204(actualRun: RunId, currentState: RunState): LogicalJsonOwnerReservation {
        if (closed || planCopyClosed204 || planRequestCollectorActive204 || actualRun.value != runId.value ||
            isSettledOrSuspendedRunState(currentState)) {
            throw IllegalStateException("plan copy DATA consumer is not current") }
        match (planCopyPayment204) { case Some(value) => value
            case None =>
                let value = planCopyCatalog204.getOrThrow().reserveRegistryData180(16384).getOrThrow()
                planCopyPayment204 = Some(value); value }
    }
    public func derivePlanWireAllocation204(actualRun: RunId, invoice: Int64): LogicalJsonOwnerReservation {
        if (invoice < 1) { throw IllegalArgumentException("plan wire invoice must be positive") }
        let currentState = state()
        lock.lock(); try {
            let source = planCopyPayerLocked204(actualRun, currentState)
            let value = source.deriveRetainedLease()
            try { value.ensureRetainedPeak(invoice); value }
            catch (error: Exception) { value.close(); throw error }
        } finally { lock.unlock() }
    }
    public func retainPlanReadAllocation204(actualRun: RunId, payment: LogicalJsonOwnerReservation): Unit {
        let currentState = state()
        lock.lock(); try {
            let source = planCopyPayerLocked204(actualRun, currentState)
            if (!payment.paysSamePrivateBankData180(source)) {
                throw IllegalArgumentException("plan copies require their original Catalog bank") }
            if (planCopyHeaders204 > (Int64.Max - 16384) / 1024 - 1) {
                throw IllegalArgumentException("plan copy metadata invoice overflow") }
            source.ensureRetainedPeak(16384 + (planCopyHeaders204 + 1) * 1024)
            planCopyHeaders204++
            planCopyReadHead204 = Some(CorePlanCopyAllocation204(payment, planCopyReadHead204))
        } finally { lock.unlock() }
    }
    public func retainCatalogSource204(actualRun: RunId, scope: ToolCatalogCoreDataScope204): Unit {
        let currentState = state()
        lock.lock(); try {
            let payer = planCopyPayerLocked204(actualRun, currentState)
            var cursor = catalogSourceHead204
            while (cursor.isSome()) {
                let item = cursor.getOrThrow()
                if (refEq(item.scope, scope)) { return }
                cursor = item.next204
            }
            if (planCopyHeaders204 > (Int64.Max - 16384) / 1024 - 1) {
                throw IllegalArgumentException("catalog source metadata invoice overflow") }
            payer.ensureRetainedPeak(16384 + (planCopyHeaders204 + 1) * 1024)
            planCopyHeaders204++
            catalogSourceHead204 = Some(CoreCatalogSource204(scope, catalogSourceHead204))
        } finally { lock.unlock() }
    }
    private func takeCatalogSourceFrame204(): ?CoreCatalogSource204 {
        lock.lock(); try {
            let result = catalogSourceHead204; catalogSourceHead204 = None<CoreCatalogSource204>
            result
        } finally { lock.unlock() }
    }
    private func restoreCatalogSourceFrame204(value: ?CoreCatalogSource204): Unit {
        lock.lock(); try {
            if (catalogSourceHead204.isSome()) { throw IllegalStateException("catalog source changed during collection") }
            catalogSourceHead204 = value
        } finally { lock.unlock() }
    }
    private func closeReturnedCatalogSources204(): Bool {
        var cursor = takeCatalogSourceFrame204()
        while (cursor.isSome()) {
            let actual = cursor.getOrThrow()
            // No control lock spans Pipeline/Catalog source retirement.
            // A held/unknown source keeps both its node and the copy ledger.
            let returned = try { actual.scope.returnWholeCoreFrame204() }
                catch (error: Exception) { restoreCatalogSourceFrame204(cursor); throw error }
            if (!returned) { restoreCatalogSourceFrame204(cursor); return false }
            cursor = actual.next204; actual.next204 = None<CoreCatalogSource204>
        }
        true
    }
    private func allPlanRequestFramesReturned204(): Bool {
        var cursor = try { lock.lock(); planRequestHead204 } finally { lock.unlock() }
        if (cursor.isNone()) { return false }
        while (cursor.isSome()) {
            let actual = cursor.getOrThrow()
            if (!actual.coreFramesReturned204() || !actual.tasksReturnedFrame204()) { return false }
            cursor = actual.next204
        }
        true
    }
    private func takeReturnedPlanCopyData204(): (?CorePlanCopyAllocation204, ?LogicalJsonOwnerReservation) {
        lock.lock(); try {
            let copies = planCopyReadHead204; let payer = planCopyPayment204
            planCopyReadHead204 = None<CorePlanCopyAllocation204>; planCopyPayment204 = None<LogicalJsonOwnerReservation>
            planCopyCatalog204 = None<ToolCatalog>; planCopyClosed204 = true
            (copies, payer)
        } finally { lock.unlock() }
    }
    private func closeReturnedPlanCopyData204(): Unit {
        let actual = takeReturnedPlanCopyData204()
        var cursor = actual[0]
        while (cursor.isSome()) {
            let value = cursor.getOrThrow(); cursor = value.next204
            value.next204 = None<CorePlanCopyAllocation204>; value.payment.close()
        }
        match (actual[1]) { case Some(value) => value.close(); case None => () }
    }
    // Only the newly constructed control whose Registry.add was rejected
    // reaches this entry. No runtime admission, task or durable Run was tried.
    func rejectBeforeRuntimeInvocation204(): Unit {
        let selected = try { lock.lock(); let value = planRequestHead204
            planRequestHead204 = None<CorePlanRequestConsumer204>; value
        } finally { lock.unlock() }
        var cursor = selected
        while (cursor.isSome()) {
            let actual = cursor.getOrThrow(); cursor = actual.next204
            actual.returnConsumerFrame204(acceptedReturned: false)
        }
    }
    private func planRequestOtherConsumersReturned204(): Bool {
        let currentState = state()
        lock.lock(); try {
            isSettledOrSuspendedRunState(currentState) && activeRequestId == "" && activeBatchId.isNone() &&
                preparationInputs.isEmpty() && pendingContextRead.isNone() && pendingOwnedExecution.isNone() &&
                pendingOwnedParent.isNone() && contextUpdate.isNone() && scheduledToolSlots.isEmpty() &&
                retainedResultAckDebts.isEmpty() && retainedFailureCleanupDebts.isEmpty() && canonicalDeliveryDebts.isEmpty() &&
                !checkpointFailures113.hasDebt() && modelInputHead159.isNone()
        } finally { lock.unlock() }
    }
    private func collectReturnedPlanRequests204(): Unit {
        lock.lock(); try {
            if (planRequestCollectorActive204) { return }
            planRequestCollectorActive204 = true
        } finally { lock.unlock() }
        try {
            // The real Run task witness alone can become quiet inside
            // finish(). The complete Core callback must ALSO have returned
            // before copies in its prepared/local frames can be refunded.
            if (!planRequestOtherConsumersReturned204() || !allPlanRequestFramesReturned204()) { return }
            if (!closeReturnedCatalogSources204()) { return }
            closeReturnedPlanCopyData204()
            while (planRequestOtherConsumersReturned204()) {
                let selected = try { lock.lock(); planRequestHead204 } finally { lock.unlock() }
                let actual = match (selected) { case Some(value) => value; case None => return }
                // Query the real settlement witness without holding the
                // control lock. Terminal/control.close is not return proof.
                if (!actual.coreFramesReturned204() || !actual.tasksReturnedFrame204()) { return }
                lock.lock(); try {
                    if (planRequestHead204.isNone() || !refEq(planRequestHead204.getOrThrow(), actual)) {
                        throw IllegalStateException("request custody consumer changed during collection") }
                    planRequestHead204 = actual.next204
                } finally { lock.unlock() }
                actual.returnConsumerFrame204()
            }
        } finally { lock.lock(); try { planRequestCollectorActive204 = false } finally { lock.unlock() } }
    }
    private func bindModelInputTaskWitness180(settlement: RuntimeSettlement): Unit {
        let actual = settlement.ownedTaskReturnWitness113()
        lock.lock()
        try {
            checkpointReturnWitness113 = actual
            var cursor = modelInputHead159
            while (cursor.isSome()) {
                let owner = cursor.getOrThrow(); owner.bindOriginalTaskWitness180(actual); cursor = owner.next159
            }
            var requests = planRequestHead204
            while (requests.isSome()) {
                let consumer = requests.getOrThrow(); consumer.bindWitness204(actual); requests = consumer.next204
            }
        } finally { lock.unlock() }
        // This is the Run's actual settlement. The original collector checks
        // producer witness, provider return and complete Future.get before refund.
        collectReturnedModelInputs159()
    }


    func checkpointWaveCounts113(): (Bool, Int64, Int64) {
        collectReturnedModelInputs159()
        let witness = try { lock.lock(); checkpointReturnWitness113 } finally { lock.unlock() }
        let quiet = match (witness) { case Some(value) => value.allOwnedProducersReturned113()
            case None => try { lock.lock(); checkpointProducerQuiet113 } finally { lock.unlock() } }
        // The entire scope/task/get query has returned before the bounded cache.
        if (quiet) { lock.lock(); try { checkpointProducerQuiet113 = true } finally { lock.unlock() } }
        checkpointFailures113.waveCounts113(quiet)
    }

    func checkpointEventExpectation113(sequence: Int64): ?Bool { checkpointFailures113.eventExpectation113(sequence) }

    // Called by the caller AFTER the complete Core/Service/Client/App query
    // frame returns. Cache is scalar; only this retained scope alias is dropped.
    func retireCheckpointReturnWitness113(): Unit {
        lock.lock(); try { if (checkpointProducerQuiet113) { checkpointReturnWitness113 = None<OwnedTaskReturnWitness113> } }
        finally { lock.unlock() }
    }

    func hasResultAckDebt():Bool{lock.lock();try{
        !retainedResultAckDebts.isEmpty() || !retainedFailureCleanupDebts.isEmpty() || !canonicalDeliveryDebts.isEmpty() || checkpointFailures113.hasDebt() || modelInputHead159.isSome() || coreContextHead159.isSome() || planRequestHead204.isSome() || planCopyPayment204.isSome() || planCopyReadHead204.isSome() || catalogSourceHead204.isSome()
    }finally{lock.unlock()}}
    func retryResultAckDebt():Result<Unit>{
        let values=try{lock.lock();retainedResultAckDebts.toArray()}finally{lock.unlock()}
        let unpublished=try{lock.lock();retainedFailureCleanupDebts.toArray()}finally{lock.unlock()}
        let deliveries=try{lock.lock();canonicalDeliveryDebts.toArray()}finally{lock.unlock()}
        var failure:?AgentError=None
        for (value in deliveries) {
            match (value.closeAfterFailure()) { case Result.Err(error) => if (failure.isNone()) { failure = Some(error) }
                case Result.Ok(_) => releaseCanonicalDelivery(value) }
        }
        for(value in unpublished){
            let closed=value.output.closeAfterFailure()
            match(closed){case Result.Err(error)=>if(failure.isNone()){failure=Some(error)}
                case Result.Ok(_)=>releaseFailureCleanupDebt(value)}}
        for(value in values){
            if(!value.canonicalCommitted){
                if(failure.isNone()){failure=Some(AgentError(AgentErrorKind.RecoveryRequired,
                    "tool.retained_canonical_commit_pending","actual result remains paid until its original canonical consumer commits"))}
                continue
            }
            match(value.output.closeAfterConsumption()){
                case Result.Err(error)=>if(failure.isNone()){failure=Some(error)}
                case Result.Ok(_)=>releaseResultAckDebt(value)
            }
        }
        match(failure){case Some(error)=>Result.Err(error);case None=>Result.Ok(())}
    }
    func bindEpoch(epoch: Int64): Unit {
        if (epoch > 0) {
            boundEpochValue.store(epoch)
        }
    }

    func state(): RunState {
        match (runtime.activeStateFor(runId, expectedEpoch: boundEpoch)) {
            case Some(live) => live
            case None =>
                lock.lock()
                try {
                    settledTerminalState.getOrDefault({ => RunState.Created })
                } finally {
                    lock.unlock()
                }
        }
    }

    func pauseForApproval(): Result<RunTransition> {
        runtime.pauseForApproval(expectedRunId: Some(runId), expectedEpoch: boundEpoch)
    }

    func resumeAfterApproval(): Result<RunTransition> {
        runtime.resumeAfterApproval(expectedRunId: Some(runId), expectedEpoch: boundEpoch)
    }

    func suspend(reason: SuspensionReason): Result<RunTransition> {
        let from = state()
        let settlement = match (runtime.suspend(
            reason, 1000, expectedRunId: Some(runId), expectedEpoch: boundEpoch
        )) {
            case Result.Ok(value) => value
            case Result.Err(error) => return Result.Err(error)
        }
        let transition = RunTransition(
            settlement.run.transitionSequence,
            from,
            settlement.run.state,
            suspensionReasonCode(reason)
        )
        recordSettledTerminal(settlement.run.state)
        bindModelInputTaskWitness180(settlement)
        settlement.run.returnOwnedLaneView159()
        Result.Ok(transition)
    }

    func markPressureEventEmitted(): Bool {
        lock.lock()
        try {
            if (pressureEventEmittedValue) { false } else { pressureEventEmittedValue = true; true }
        } finally { lock.unlock() }
    }

    func isPressureNoticeCommitted(): Bool {
        lock.lock()
        try { pressureNoticeCommittedValue } finally { lock.unlock() }
    }

    func markPressureNoticeCommitted(): Unit {
        lock.lock()
        try { pressureNoticeCommittedValue = true } finally { lock.unlock() }
    }

    func finish(
        terminal: RunState,
        reason!: String = ""
    ): Result<RunTransition> {
        let from = state()
        let settlement = match (runtime.finish(
            terminal, 1000, reason: reason, expectedRunId: Some(runId), expectedEpoch: boundEpoch
        )) {
            case Result.Ok(value) => value
            case Result.Err(error) => return Result.Err(error)
        }
        let result = finishSettlementFrame159(settlement, from, reason)
        settlement.run.returnOwnedLaneView159()
        result
    }
    private func finishSettlementFrame159(settlement: RuntimeSettlement, from: RunState,
        reason: String): Result<RunTransition> {
        let transition = RunTransition(
            settlement.run.transitionSequence,
            from,
            settlement.run.state,
            reason
        )
        recordSettledTerminal(settlement.run.state)
        bindModelInputTaskWitness180(settlement)
        Result.Ok(transition)
    }

    func beginCancellationSettlement(epoch: Int64): Result<Unit> {
        match (runtime.beginCancellationSettlement(runId, epoch)) {
            case Result.Err(error) => Result.Err(error)
            case Result.Ok(_) => Result.Ok(())
        }
    }

    func settleCancellation(reason: CancellationReason): Result<Array<RunTransition>> {
        let from = state()
        let settlement = match (runtime.cancel(
            1000, reason: Some(reason), expectedRunId: Some(runId), expectedEpoch: boundEpoch
        )) {
            case Result.Ok(value) => value
            case Result.Err(error) => return Result.Err(error)
        }
        let result = cancellationSettlementFrame159(settlement, from, reason)
        settlement.run.returnOwnedLaneView159()
        result
    }
    private func cancellationSettlementFrame159(settlement: RuntimeSettlement, from: RunState,
        reason: CancellationReason): Result<Array<RunTransition>> {
        let terminal = settlement.run.state
        let transitions = if (from == RunState.Cancelling || from == RunState.Suspended) {
            [RunTransition(
                settlement.run.transitionSequence,
                from,
                terminal,
                reason.code
            )]
        } else {
            [
                RunTransition(
                    settlement.run.transitionSequence - 1,
                    from,
                    RunState.Cancelling,
                    reason.code
                ),
                RunTransition(
                    settlement.run.transitionSequence,
                    RunState.Cancelling,
                    terminal,
                    reason.code
                )
            ]
        }
        recordSettledTerminal(terminal)
        bindModelInputTaskWitness180(settlement)
        Result.Ok(transitions)
    }

    private func recordSettledTerminal(value: RunState): Unit {
        lock.lock()
        try { settledTerminalState = Some(value) } finally { lock.unlock() }
    }

    func bindRuntimeCancellation(epoch: Int64): Result<Unit> {
        bindEpoch(epoch)
        let registration = match (runtime.bindCancellationParent(runId, epoch, source.token)) {
            case Result.Ok(value) => value
            case Result.Err(error) => return Result.Err(error)
        }
        lock.lock()
        let retained = try {
            if (closed || runtimeCancellationRegistration.isSome()) { false }
            else { runtimeCancellationRegistration = Some(registration); true }
        } finally { lock.unlock() }
        if (!retained) {
            registration.dispose()
            return Result.Err(AgentError(AgentErrorKind.Conflict, "run.cancellation_binding_unavailable",
                "the control is closed or already owns its Runtime cancellation registration"))
        }
        Result.Ok(())
    }

    func bindCancellation(model: ModelPort, tools: ToolPipeline): Unit {
        let registration = source.token.onCancel({ _ =>
            let requestId = currentRequestId()
            if (requestId != "") {
                let _ = model.cancel(requestId)
            }
            // Older provider adapters used runId as requestId. Keeping this
            // fallback makes cancellation safe during the v3 cut-over.
            if (requestId != runId.value) {
                let _ = model.cancel(runId.value)
            }
            let _ = tools.cancel(runId, threadId: Some(coreOwnedControlMetadata(runtime).thread.id))
        })
        lock.lock()
        let retained = try {
            if (closed || cancellationRegistration.isSome()) { false }
            else { cancellationRegistration = Some(registration); true }
        } finally { lock.unlock() }
        if (!retained) { registration.dispose() }
    }

    func close(): Unit {
        collectReturnedModelInputs159()

        match (takeContextUpdate()) { case Some(value) => value.cancel(); case None => () }
        lock.lock()
        let (registration, runtimeRegistration, frontendRegistration180) = try {
            closed = true
            let value = cancellationRegistration
            let runtimeValue = runtimeCancellationRegistration
            let frontendValue180 = frontendCancellationRegistration180
            frontendCancellationRegistration180 = None<CancellationRegistration>
            cancellationRegistration = None
            runtimeCancellationRegistration = None
            (value, runtimeValue, frontendValue180)
        } finally {
            lock.unlock()
        }
        match (registration) {
            case Some(value) => value.dispose()
            case None => ()
        }
        match (runtimeRegistration) { case Some(value) => value.dispose(); case None => () }
        match (frontendRegistration180) { case Some(value) => value.dispose(); case None => () }
        source.close()
    }

    // The actual live Run owns this serial. Approval resume creates a new
    // ToolInvocationContext whose audit counter may start at zero; that view
    // must never mint a previously used ContextRead request identity.
    func nextContextReadRequestId(): Result<String> {
        lock.lock()
        try {
            if (closed || contextReadCounter == Int64.Max) {
                return Result.Err(AgentError(AgentErrorKind.Conflict,
                    "context.read_sequence_exhausted", "live context read identity cannot be allocated")) }
            contextReadCounter += 1
            Result.Ok("context-update-read-" + runId.value + "-" + contextReadCounter.toString())
        } finally { lock.unlock() }
    }

    func nextTurnId(): TurnId {
        lock.lock()
        try {
            turnCounter += 1
            let value = TurnId(runId.value + "-turn-" + turnCounter.toString())
            activeTurnId = Some(value)
            value
        } finally {
            lock.unlock()
        }
    }

    func nextRequestId(): RequestId {
        lock.lock()
        try {
            requestCounter += 1
            RequestId(runId.value + "-request-" + requestCounter.toString())
        } finally {
            lock.unlock()
        }
    }

    func nextBatchId(): ToolBatchId {
        lock.lock()
        try {
            batchCounter += 1
            let value = ToolBatchId(runId.value + "-tools-" + batchCounter.toString())
            activeBatchId = Some(value)
            value
        } finally {
            lock.unlock()
        }
    }

    func setActiveRequest(requestId: String): Unit {
        lock.lock()
        try { activeRequestId = requestId } finally { lock.unlock() }
    }

    func clearActiveRequest(requestId: String): Unit {
        lock.lock()
        try {
            if (activeRequestId == requestId) { activeRequestId = "" }
        } finally {
            lock.unlock()
        }
    }

    // A routing fence only: permission still comes from the current SQL/Thread.
    private var boundaryPrepareRequired = false
    func requireContextBoundaryPrepare(): Unit { lock.lock(); try { boundaryPrepareRequired = true } finally { lock.unlock() } }
    func contextBoundaryPrepareRequired(): Bool { lock.lock(); try { boundaryPrepareRequired } finally { lock.unlock() } }
    func didPrepareContextBoundary(): Unit { lock.lock(); try { boundaryPrepareRequired = false } finally { lock.unlock() } }

    // Captures live control serials into typed ContextBoundaryState; no
    // physical debt is acknowledged by data capture.
    func captureContextBoundaryState(
        point: ContextBoundaryPoint,
        threadId: ThreadId,
        epoch: Int64,
        contextDigest: String,
        laneDigest: String,
        wallStartMillis: Int64,
        usageOverride!: ?ExecutionUsage = None
    ): ContextBoundaryState {
        let liveState = state()
        lock.lock(); try {
            if (closed || liveState != RunState.Running || activeRequestId != "" || activeBatchId.isSome() ||
                !scheduledToolSlots.isEmpty() || pendingContextRead.isSome() || pendingOwnedExecution.isSome() || pendingOwnedParent.isSome()) {
                throw IllegalStateException("context boundary control is not settled") }
            let usage = usageOverride.getOrDefault({ => ledger.snapshot() })
            ContextBoundaryState(
                point, threadId, epoch, contextDigest, laneDigest, wallStartMillis, usage,
                recentStats: ledger.recentStats(),
                requestSerial: requestCounter,
                turnSerial: turnCounter,
                batchSerial: batchCounter,
                contextReadSerial: contextReadCounter,
                activeTurnId: match (activeTurnId) { case Some(v) => Some(v.value); case None => None }
            )
        } finally { lock.unlock() }
    }

    func restoreContextBoundaryState(boundary: ContextBoundaryState): Unit {
        let liveState = state()
        lock.lock(); try {
            if (closed || liveState != RunState.Running || activeRequestId != "" || activeBatchId.isSome() ||
                !scheduledToolSlots.isEmpty() || !preparationInputs.isEmpty() || pendingContextRead.isSome() ||
                pendingOwnedExecution.isSome() || pendingOwnedParent.isSome() || contextUpdate.isSome()) {
                throw IllegalStateException("context boundary cannot replace a live physical owner") }
            requestCounter = boundary.requestSerial
            turnCounter = boundary.turnSerial
            batchCounter = boundary.batchSerial
            contextReadCounter = boundary.contextReadSerial
            if (let Some(turn) <- boundary.activeTurnId) {
                if (turn != runId.value + "-turn-" + turnCounter.toString()) {
                    throw IllegalArgumentException("context boundary stable turn identity changed") }
                activeTurnId = Some(TurnId(turn))
            } else {
                activeTurnId = None
            }
            let _ = ledger.restore(boundary.usage, stats: boundary.recentStats)
        } finally { lock.unlock() }
    }

    func atModelLaneSafeCut(): Bool {
        let liveState = state()
        lock.lock()
        try { liveState == RunState.Running && activeRequestId == "" &&
            activeBatchId.isNone() && scheduledToolSlots.isEmpty() }
        finally { lock.unlock() }
    }

    func currentRequestId(): String {
        lock.lock()
        try { activeRequestId } finally { lock.unlock() }
    }

    func currentTurnId(): ?TurnId {
        lock.lock()
        try { activeTurnId } finally { lock.unlock() }
    }

    func currentBatchId(): ?ToolBatchId {
        lock.lock()
        try { activeBatchId } finally { lock.unlock() }
    }

    func clearBatch(batchId: ToolBatchId): Unit {
        lock.lock()
        try {
            match (activeBatchId) {
                case Some(value) => if (value.value == batchId.value) { activeBatchId = None }
                case None => ()
            }
        } finally {
            lock.unlock()
        }
    }

    private func scheduledFrames(operationId: OperationId): ?NestedToolSlotFrames {
        for (owner in scheduledToolSlots where owner.contains(operationId)) { return Some(owner) }
        None
    }

    private func removeScheduledFrames(owner: NestedToolSlotFrames): Unit {
        for (index in 0..scheduledToolSlots.size where refEq(scheduledToolSlots[index], owner)) {
            scheduledToolSlots.remove(at: index); return
        }
    }

    func registerScheduledToolSlot(operationId: OperationId, toolName: String): Result<Unit> {
        lock.lock()
        try {
            if (scheduledFrames(operationId).isSome()) {
                return Result.Err(AgentError(AgentErrorKind.Conflict, "run.tool_slot_duplicate",
                    "an Operation already owns a Run scheduler slot"))
            }
            scheduledToolSlots.add(NestedToolSlotFrames(operationId, toolName)); Result.Ok(())
        } finally { lock.unlock() }
    }

    func unregisterScheduledToolSlot(operationId: OperationId): Bool {
        lock.lock()
        try {
            let owner = match (scheduledFrames(operationId)) { case Some(value) => value; case None => return true }
            // Only the root scheduler owns ledger release. A child executor
            // cannot unregister the shared root reservation.
            if (owner.rootOperationId.value != operationId.value) { return false }
            owner.finishRoot()
            if (owner.takeRelease()) { removeScheduledFrames(owner); true } else { false }
        } finally { lock.unlock() }
    }

    private func transitionNested(operationId: OperationId,
        action: (NestedToolSlotFrames) -> Result<Unit>): Result<Unit> {
        var release = false
        lock.lock()
        let outcome = try {
            let owner = match (scheduledFrames(operationId)) {
                case Some(value) => value
                case None => return Result.Err(AgentError(AgentErrorKind.RecoveryRequired,
                    "run.tool_slot_not_active", "nested work requires its actual Run reservation"))
            }
            let result = action(owner)
            release = owner.takeRelease()
            if (release) { removeScheduledFrames(owner) }
            result
        } finally { lock.unlock() }
        if (release) {
            match (ledger.releaseTools()) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
        }
        outcome
    }

    func beginNestedToolSlot(operationId: OperationId): Result<Unit> {
        transitionNested(operationId, { owner => owner.begin(operationId) })
    }
    func activateNestedToolSlot(operationId: OperationId): Result<Unit> {
        transitionNested(operationId, { owner => owner.activate(operationId) })
    }
    func restoreYieldedToolSlot(operationId: OperationId): Result<Unit> {
        transitionNested(operationId, { owner => owner.restore(operationId) })
    }
    func returnNestedToolSlot(operationId: OperationId): Result<Unit> {
        transitionNested(operationId, { owner => owner.returnChild(operationId) })
    }
    func derivedToolFrame(parent: OperationId, child: OperationId, name: DerivedToolFrameName, entering: Bool): Result<Unit> {
        transitionNested(if (entering) { parent } else { child }, { owner =>
            if (entering) { owner.enter(parent, child, name) } else { owner.leave(child) }
        })
    }

    func reserve(charge: BudgetCharge): Result<ExecutionUsage> {
        ledger.reserve(charge)
    }

    func wallStartedAtMillis(): Int64 {
        lock.lock(); try { wallStartedAtMillisValue } finally { lock.unlock() }
    }

    func restoreWallStart(startedAtMillis: Int64): Unit {
        lock.lock(); try {
            if (startedAtMillis > 0 && startedAtMillis < wallStartedAtMillisValue) {
                wallStartedAtMillisValue = startedAtMillis
            }
        } finally { lock.unlock() }
    }

    func wallElapsedMillis(): Int64 {
        max(0, agentUtcMillis() - wallStartedAtMillis())
    }

    func budgetMode(): BudgetMode {
        ledger.mode()
    }

    func requestCancel(
        kind: CancellationReasonKind,
        code: String,
        message: String
    ): Bool {
        let result = source.cancel(reason: Some(CancellationReason(
            kind,
            code,
            message,
            cancelledAtMillis: agentUtcMillis()
        )))
        result
    }
}

class CoreRunControlRegistry {
    private let lock = Mutex()
    private let values = ArrayList<CoreRunControl>()

    func add(value: CoreRunControl): Result<Unit> {
        lock.lock()
        try {
            for (existing in values where existing.runId.value == value.runId.value) {
                return Result.Err(AgentError(
                    AgentErrorKind.Conflict,
                    "run.already_active",
                    "run already has an active control plane"
                ))
            }
            values.add(value)
            Result.Ok(())
        } finally {
            lock.unlock()
        }
    }

    func collectReturnedModelInputs159(): Unit {
        // A scalar upper bound avoids a new snapshot allocation. Concurrent
        // admission/removal cannot invalidate a held control; later calls may
        // observe any shifted index. No registry lock spans Future.get.
        let count = try { lock.lock(); values.size } finally { lock.unlock() }
        for (index in 0..count) { collectModelInputControlFrame159(index) }
    }
    private func collectModelInputControlFrame159(index: Int64): Unit {
        let selected = try { lock.lock();
            if (index < values.size) { Some(values[index]) } else { None<CoreRunControl> }
        } finally { lock.unlock() }
        match (selected) { case Some(value) => value.collectReturnedModelInputs159(); case None => () }
    }
    func find(runId: RunId): ?CoreRunControl {
        lock.lock()
        try {
            for (value in values where value.runId.value == runId.value) {
                return Some(value)
            }
            None
        } finally {
            lock.unlock()
        }
    }

    func remove(runId: RunId): ?CoreRunControl {
        lock.lock()
        try {
            for (index in 0..values.size where values[index].runId.value == runId.value) {
                let value = values[index]
                // An actual unacknowledged resource owner remains in this
                // same control registry even after a failed/cancelled Run.
                if(value.hasResultAckDebt()){return None}
                values.remove(at: index)
                return Some(value)
            }
            None
        } finally {
            lock.unlock()
        }
    }
}
