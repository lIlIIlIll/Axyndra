package tool_runtime

import json_support.*

import oros.json.*

import agent_domain.*
import agent_runtime.*
import std.collection.*
import std.deriving.*
import std.sync.*

@Derive[Equatable]
public enum PreparedAuthorization {
    StaticPolicy | SessionGrant | ApprovalRequired | Approved | ParentIntent | ManagedJob
}

@Derive[Equatable]
public enum PreparedInvocationSourceKind {
    Direct | Committed | Derived
}

// Minted only by ToolPipeline. Direct identifies a host-prepared plan without
// a model Decision; it does not grant trusted-control authority. Derived keeps
// the canonical root attestation but cannot be reused as a committed root.
public class PreparedInvocationSource {
    public let kind: PreparedInvocationSourceKind
    public let runId: RunId
    public let sessionId: SessionId
    public let epoch: Int64
    public let operationRoot: ?OperationRootSource
    public prop rootToolCall: ?CommittedToolCallRef {
        get() {
            match (operationRoot) {
                case Some(OperationRootSource.Committed(value)) => Some(value)
                case _ => None
            }
        }
    }
    public let parentOperationId: ?OperationId
    public let requestKey: String
    // Immediate sealed parent identity; the canonical root call remains in operationRoot.
    public let parentCallId: String
    let contextReadFacts: Array<ContextReadFactLink>
    let contextReadAdmission: ?ContextReadAdmission
    public let contextReadPreparation: ?ToolPreparationRead
    let managedJobCeiling: ?CapabilitySet

    init(
        kind: PreparedInvocationSourceKind,
        context: ToolInvocationContext,
        rootToolCall!: ?CommittedToolCallRef = None,
        operationRoot!: ?OperationRootSource = None,
        parentOperationId!: ?OperationId = None,
        requestKey!: String = "", parentCallId!: String = "", contextReadAdmission!: ?ContextReadAdmission = None,
        contextReadFacts!: Array<ContextReadFactLink> = [],
        contextReadPreparation!: ?ToolPreparationRead = None, managedJobCeiling!: ?CapabilitySet = None
    ) {
        this.kind = kind
        this.runId = context.runId
        this.sessionId = context.sessionId
        this.epoch = context.epoch
        this.operationRoot = match (operationRoot) {
            case Some(value) => Some(value)
            case None => match (rootToolCall) {
                case Some(value) => Some(OperationRootSource.Committed(value))
                case None => None
            }
        }
        this.parentOperationId = parentOperationId
        this.requestKey = requestKey
        this.parentCallId = parentCallId
        this.contextReadAdmission = contextReadAdmission
        this.contextReadPreparation = contextReadPreparation
        this.managedJobCeiling = match (managedJobCeiling) { case Some(value) => Some(CapabilitySet(values: value.values.clone())); case None => None }
        this.contextReadFacts = validatedContextReadFactLinks(contextReadFacts)
    }
}

// These checks intentionally resolve different calls: service fingerprints use
// display arguments; delegated read-only execution uses the frozen arguments.
private enum PreparedDescriptorCheck { DisplayService(String) | FrozenReadonly(Bool) }

// This is the durable hand-off between preparation/approval and execution.
// Batch coordinators can collect these values, finish every approval decision,
// calculate conflict-free waves, and only then call the executor.
public class PreparedToolInvocation {
    public let operationId: OperationId
    // Identity/display only. Authority-relevant arguments live in
    // operationPlan.canonicalArguments.
    private var callData204: ?ToolCall
    public prop call: ToolCall { get() {
        match (detachedMetadata204) { case Some(value) => value.exportFromProducer204(this); case None => () }
        callData204.getOrThrow()
    } }
    private var concurrencyData204: ?ToolConcurrencyProfile = None<ToolConcurrencyProfile>
    public prop concurrency: ToolConcurrencyProfile {
        get() { requireMetadataExport204(); concurrencyData204.getOrThrow() }
    }
    public let authorization: PreparedAuthorization
    private var planStepIdData204: ?String = None<String>
    private var planActionIdData204: ?String = None<String>
    public prop planStepId: String { get() { requireMetadataExport204(); planStepIdData204.getOrThrow() } }
    public prop planActionId: String { get() { requireMetadataExport204(); planActionIdData204.getOrThrow() } }
    private var approvalData204: ?ApprovalRequest = None<ApprovalRequest>
    public prop approval: ?ApprovalRequest {
        get() { if (approvalData204.isSome()) { requireMetadataExport204() }; approvalData204 }
    }
    private var operationPlanData204: ?NormalizedOperationPlan = None<NormalizedOperationPlan>
    public prop operationPlan: NormalizedOperationPlan {
        get() { requireMetadataExport204(); operationPlanData204.getOrThrow() }
    }

    private var catalogConsumer204: ?ToolCatalogHostConsumer204 = None<ToolCatalogHostConsumer204>
    private var detachedMetadata204: ?PreparedMetadataOwner204 = None<PreparedMetadataOwner204>
    private var metadataReturned204 = false
    func textEqualsFrame(field: PreparedMetadataText, expected: String): Bool {
        match (field) {
            case PreparedMetadataText.CallId => callData204.getOrThrow().callId == expected
            case PreparedMetadataText.CallName => callData204.getOrThrow().name == expected
            case PreparedMetadataText.PlanToolName => operationPlanData204.getOrThrow().toolName == expected
            case PreparedMetadataText.PlanBindingDigest => operationPlanData204.getOrThrow().bindingDigest == expected
        }
    }
    // No DATA leaves this synchronous comparison. A caller that needs to read
    // after its producer returns must keep its own metadata consumer instead.
    public func textEquals(field: PreparedMetadataText, expected: String): Bool {
        match (detachedMetadata204) {
            case Some(owner) => owner.textEquals(field, expected, producer: Some(this))
            case None => match (catalogConsumer204) {
                case Some(owner) => owner.preparedTextEquals(this, field, expected)
                case None =>
                    if (metadataReturned204) { throw IllegalStateException("prepared DATA has returned") }
                    textEqualsFrame(field, expected)
            }
        }
    }
    // The attachment session already owns the complete SQL/codec working invoice.
    // Encode exactly the durable fields, not the extended in-memory copy envelope.
    // The consumer can compare its own row; even a saved matcher loses its data on return.
    public func withInputAttachmentPlanComparison<T>(work: LogicalJsonOwnerReservation,
        body: (PluginChildPlanMatch) -> T): T {
        work.ensureRetainedPeak(TOOL_INPUT_ATTACHMENT_WORKING_BYTES)
        let encoded = withClosedPlanComparison({ plan => encodeStoredValue204(storedOperationPlanValue204(plan)) })
        withPluginChildPlanBytes(Some(encoded), body)
    }

    // A closed rule returns only Bool. Domain validation can inspect caller-owned
    // JSON, so do not hold a custody mutex while it runs.
    public func matchesFrozenPlan(rule: FrozenPluginPlanRule): Bool {
        match (detachedMetadata204) {
            case Some(owner) => owner.matchesFrozenPlan(this, rule)
            case None => match (catalogConsumer204) {
                case Some(owner) => owner.matchesFrozenPlan(this, rule)
                case None =>
                    if (metadataReturned204) { throw IllegalStateException("prepared DATA has returned") }
                    matchFrozenPlanFrame(rule)
            }
        }
    }
    func matchFrozenPlanFrame(rule: FrozenPluginPlanRule): Bool {
        rule.matches(operationPlanData204.getOrThrow())
    }
    // These comparisons cannot return Call/Plan DATA. No caller-provided action
    // enters this frame. A custom JSON exception is not proof that DATA returned.
    public func displayMatchesFrozenToolName(): Bool {
        withClosedPlanComparison({ plan => textEquals(PreparedMetadataText.CallName, plan.toolName) })
    }
    // A rejection filter, not an admission. Neither the display call nor the plan leaves this frame.
    public func matchesReadonlyOfflineCall(name: String): Bool {
        withClosedPlanComparison({ plan => callData204.getOrThrow().name == name &&
            plan.effectClass == OperationEffectClass.ReadOnly && networkPolicyModeIsDenied(plan.networkPolicy.mode) })
    }
    public func matchesRebuiltArguments(actual: ToolCanonicalArgumentsOwner204): Result<Bool> {
        withClosedPlanComparison({ plan => actual.matchesArguments204(plan.canonicalArguments) })
    }
    func isManagedChannelLeaf(): Bool {
        withClosedPlanComparison({ plan =>
            textEqualsFrame(PreparedMetadataText.CallName, plan.toolName) && isManagedChannelOwnedChildPlan(plan)
        })
    }
    public func isManagedChannelOwnedParent(): Bool {
        match (detachedMetadata204) {
            case Some(owner) =>
                owner.beginScopedRead204(this)
                try { isManagedChannelOwnedParentPlan(operationPlanData204.getOrThrow()) }
                catch (error: Exception) { owner.holdUnknown204(); throw error }
                finally { owner.consumerReturned204() }
            case None =>
                if (metadataReturned204) { throw IllegalStateException("prepared metadata has returned") }
                match (catalogConsumer204) {
                    case Some(owner) =>
                        let frame = owner.beginFrame204()
                        try { isManagedChannelOwnedParentPlan(operationPlanData204.getOrThrow()) }
                        catch (error: Exception) { owner.holdUnknown204(); throw error }
                        finally { frame.returnedWholeAction204() }
                    case None => isManagedChannelOwnedParentPlan(operationPlanData204.getOrThrow())
                }
        }
    }
    func nativeReadViewCapabilitiesWithin(parent: CapabilitySet, current: CapabilitySet): Bool {
        withClosedPlanComparison({ plan =>
            let name = callData204.getOrThrow().name
            for (required in plan.requiredCapabilities) {
                if ((required.kind != CapabilityKind.WorkspaceRead &&
                    !(required.kind == CapabilityKind.ExtensionInvoke && required.resource == name)) ||
                    !parent.allows(required.kind, resource: required.resource) ||
                    !current.allows(required.kind, resource: required.resource)) { return false }
            }
            true
        })
    }
    private func withClosedPlanComparison<T>(action: (NormalizedOperationPlan) -> T): T {
        match (detachedMetadata204) {
            case Some(owner) =>
                owner.beginScopedRead204(this)
                try { action(operationPlanData204.getOrThrow()) }
                catch (error: Exception) { owner.holdUnknown204(); throw error }
                finally { owner.consumerReturned204() }
            case None =>
                requireMetadataBorrow204()
                match (catalogConsumer204) {
                    case Some(owner) =>
                        let frame = owner.beginFrame204()
                        try { action(operationPlanData204.getOrThrow()) }
                        catch (error: Exception) { owner.holdUnknown204(); throw error }
                        finally { frame.returnedWholeAction204() }
                    case None => action(operationPlanData204.getOrThrow())
                }
        }
    }
    public func ordinaryPayloadShape(contribution: String): FrozenToolPayloadShape {
        withClosedPlanComparison({ plan => FrozenToolPayloadShape.inspect(plan, contribution) })
    }
    public func withScopedPlanAndCallId<T>(action: (String, NormalizedOperationPlan) -> T): T {
        withClosedPlanComparison({ plan =>
            let callId = String.fromUtf8(callData204.getOrThrow().callId.toArray())
            action(callId, plan)
        })
    }
    // Resolve the actual display call. None means the registration is absent.
    public func resolvedHostServiceMatches(catalog: ToolCatalog, fingerprint: String, threadId: ThreadId): ?Bool {
        compareResolvedDescriptor(catalog, threadId, PreparedDescriptorCheck.DisplayService(fingerprint))
    }
    // Use the frozen arguments, not the display arguments, for effect resolution.
    // Both ordinary targets and host-only previews must still match the plan.
    public func frozenReadonlyDescriptorMatches(catalog: ToolCatalog, threadId: ThreadId, hostServiceOnly!: Bool): ?Bool {
        compareResolvedDescriptor(catalog, threadId, PreparedDescriptorCheck.FrozenReadonly(hostServiceOnly))
    }
    private func compareResolvedDescriptor(catalog: ToolCatalog, threadId: ThreadId, check: PreparedDescriptorCheck): ?Bool {
        match (detachedMetadata204) {
            case Some(owner) =>
                owner.beginScopedRead204(this)
                try { resolvedDescriptorFrame(catalog, threadId, check) }
                catch (error: Exception) { owner.holdUnknown204(); throw error }
                finally { owner.consumerReturned204() }
            case None =>
                requireMetadataBorrow204()
                match (catalogConsumer204) {
                    case Some(owner) =>
                        let frame = owner.beginFrame204()
                        try { resolvedDescriptorFrame(catalog, threadId, check) }
                        catch (error: Exception) { owner.holdUnknown204(); throw error }
                        finally { frame.returnedWholeAction204() }
                    case None => resolvedDescriptorFrame(catalog, threadId, check)
                }
        }
    }
    private func resolvedDescriptorFrame(catalog: ToolCatalog, threadId: ThreadId, check: PreparedDescriptorCheck): ?Bool {
        let display = callData204.getOrThrow()
        let call = match (check) {
            case PreparedDescriptorCheck.DisplayService(_) => display
            case PreparedDescriptorCheck.FrozenReadonly(_) => ToolCall(display.callId, display.name, operationPlanData204.getOrThrow().canonicalArguments)
        }
        let query = match (check) {
            case PreparedDescriptorCheck.DisplayService(fingerprint) => CatalogResolutionQuery.DisplayService(fingerprint)
            case PreparedDescriptorCheck.FrozenReadonly(hostOnly) =>
                CatalogResolutionQuery.FrozenReadonly(hostOnly, operationPlanData204.getOrThrow().implementation)
        }
        catalog.compareResolution(call, Some(threadId), query)
    }
    // Only the scalar comparator crosses into the port. Revoke it before the
    // counted DATA reader / Catalog frame returns, including on exceptions.
    public func withReceiptBinding<T>(recordDigest: Bool, body: (DerivedReceiptBinding) -> T): T {
        match (detachedMetadata204) {
            case Some(owner) =>
                owner.beginScopedRead204(this)
                try { withDerivedReceiptBinding(operationId, operationPlanData204.getOrThrow().bindingDigest, recordDigest, body) }
                finally { owner.consumerReturned204() }
            case None =>
                requireMetadataBorrow204()
                match (catalogConsumer204) {
                    case Some(owner) =>
                        let frame = owner.beginFrame204()
                        try { withDerivedReceiptBinding(operationId, operationPlanData204.getOrThrow().bindingDigest, recordDigest, body) }
                        finally { frame.returnedWholeAction204() }
                    case None => withDerivedReceiptBinding(operationId, operationPlanData204.getOrThrow().bindingDigest, recordDigest, body)
                }
        }
    }
    public func retainMetadataConsumer204(): ?PreparedMetadataConsumer204 {
        match (detachedMetadata204) { case Some(value) => Some(value.retain204(this)); case None => None<PreparedMetadataConsumer204> }
    }
    // Only the projection crosses the callback boundary. Returning this temporary
    // read does not close any separately retained consumer or prior raw export.
    public func withCallInput<T>(body: (ToolResolverInput) -> T): T {
        withCallProjection204(false, body)
    }
    // Execution reads only the original frozen arguments, never display arguments.
    public func withCanonicalCallInput<T>(body: (ToolResolverInput) -> T): T {
        withCallProjection204(true, body)
    }
    private func withCallProjection204<T>(canonical: Bool, body: (ToolResolverInput) -> T): T {
        match (detachedMetadata204) {
            case Some(owner) =>
                owner.beginScopedRead204(this)
                try { projectCallFrame204(canonical, body) } finally { owner.consumerReturned204() }
            case None =>
                requireMetadataBorrow204()
                match (catalogConsumer204) {
                    case Some(owner) =>
                        let frame = owner.beginFrame204()
                        try { projectCallFrame204(canonical, body) } finally { frame.returnedWholeAction204() }
                    case None => projectCallFrame204(canonical, body)
                }
        }
    }
    private func projectCallFrame204<T>(canonical: Bool, body: (ToolResolverInput) -> T): T {
        let call = callData204.getOrThrow()
        if (canonical) { return withToolResolverInput(ToolCall(call.callId, call.name,
            operationPlanData204.getOrThrow().canonicalArguments), body) }
        withToolResolverInput(call, body)
    }
    // An independent result field, not an approval or an authorization decision.
    public func copyApprovalArgumentHash(): String {
        match (detachedMetadata204) {
            case Some(owner) =>
                owner.beginScopedRead204(this)
                try { copyApprovalArgumentHashFrame() } finally { owner.consumerReturned204() }
            case None =>
                requireMetadataBorrow204()
                match (catalogConsumer204) {
                    case Some(owner) =>
                        let frame = owner.beginFrame204()
                        try { copyApprovalArgumentHashFrame() } finally { frame.returnedWholeAction204() }
                    case None => copyApprovalArgumentHashFrame()
                }
        }
    }
    // The caller funds the copy and consumes it inside this callback. Only the
    // JSON wire text crosses the boundary; neither the plan nor its call graph
    // escapes, and the payment is still live for the whole use.
    public func withCanonicalArgumentsText<T>(payment: LogicalJsonOwnerReservation,
        body: (String) -> T): T {
        match (detachedMetadata204) {
            case Some(owner) =>
                owner.beginScopedRead204(this)
                try { copyCanonicalArgumentsFrame(payment, body) } finally { owner.consumerReturned204() }
            case None =>
                requireMetadataBorrow204()
                match (catalogConsumer204) {
                    case Some(owner) =>
                        let frame = owner.beginFrame204()
                        try { copyCanonicalArgumentsFrame(payment, body) } finally { frame.returnedWholeAction204() }
                    case None => copyCanonicalArgumentsFrame(payment, body)
                }
        }
    }
    private func copyCanonicalArgumentsFrame<T>(payment: LogicalJsonOwnerReservation,
        body: (String) -> T): T {
        let arguments = operationPlanData204.getOrThrow().canonicalArguments
        // Measure the JSON wire form without allocating it, pay the complete
        // retained peak, and only then materialize the independent copy.
        let counted = CanonicalArgumentsSink204(0)
        arguments.writeJson(counted)
        // The measured length is now a fixed bound: pay before allocating.
        payment.ensureRetainedPeak(1024 + counted.size * 16)
        let exact = CanonicalArgumentsSink204(counted.size)
        arguments.writeJson(exact)
        if (exact.size != counted.size) { throw IllegalStateException("canonical arguments changed during encoding") }
        body(String.fromUtf8(exact.bytes))
    }
    private func copyApprovalArgumentHashFrame(): String {
        match (approvalData204) {
            case Some(approval) => copyTextData204(approval.argumentHash)
            case None => ""
        }
    }
    public func borrowCallForCore204(actual: PaidExecutionFailureSink173): ToolCall {
        if (metadataReturned204) { throw IllegalStateException("prepared DATA has returned") }
        // The legacy display call had no Catalog metadata export hook. Only
        // the new independently copied call requires the exact Core owner.
        match (detachedMetadata204) { case Some(value) => value.requireCore204(actual); case None => () }
        callData204.getOrThrow()
    }
    // A Derived Source already retains its sealed root. Reuse that root's ID
    // only if the immediate parent actually has the same ID. A distinct
    // nested parent's string still escapes and keeps its original payment.
    func immediateParentCallId204(rootCallId: String, core: ?PaidExecutionFailureSink173): String {
        match (core) {
            case Some(actual) => borrowCallForCore204(actual).callId
            case None => if (textEquals(PreparedMetadataText.CallId, rootCallId)) { rootCallId } else { call.callId }
        }
    }
    // Only the unpublished constructor/copy producer may use this accessor.
    func borrowUnpublishedCall204(): ToolCall {
        if (detachedMetadata204.isSome() || metadataReturned204) { throw IllegalStateException("prepared DATA is already published") }
        callData204.getOrThrow()
    }
    func borrowDetachedCall204(): ToolCall { callData204.getOrThrow() }
    public func withOperationPlan204<T>(body: (NormalizedOperationPlan) -> T): T {
        // The receiver may keep the plan, including on a normal return.
        requireMetadataExport204(requireCatalogFrame: true)
        body(operationPlanData204.getOrThrow())
    }
    // Only the independently prepaid copy may be borrowed by the exact Core
    // DATA consumer which owns its whole Run frame. No Source is exported.
    public func borrowOperationPlanForCore204(actual: PaidExecutionFailureSink173): NormalizedOperationPlan {
        requireCoreMetadata204(actual); operationPlanData204.getOrThrow()
    }
    public func borrowConcurrencyForCore204(actual: PaidExecutionFailureSink173): ToolConcurrencyProfile {
        requireCoreMetadata204(actual); concurrencyData204.getOrThrow()
    }
    public func borrowApprovalForCore204(actual: PaidExecutionFailureSink173): ?ApprovalRequest {
        requireCoreMetadata204(actual); approvalData204
    }
    public func borrowPlanStepIdForCore204(actual: PaidExecutionFailureSink173): String {
        requireCoreMetadata204(actual); planStepIdData204.getOrThrow()
    }
    public func borrowPlanActionIdForCore204(actual: PaidExecutionFailureSink173): String {
        requireCoreMetadata204(actual); planActionIdData204.getOrThrow()
    }
    private func requireCoreMetadata204(actual: PaidExecutionFailureSink173): Unit {
        if (metadataReturned204) { throw IllegalStateException("prepared metadata has returned") }
        match (detachedMetadata204) { case Some(value) => value.requireCore204(actual)
            case None => requireMetadataExport204() }
    }
    func hasDetachedMetadata204(): Bool { detachedMetadata204.isSome() }
    func installDetachedMetadata204(owner: PreparedMetadataOwner204, call: ToolCall, plan: NormalizedOperationPlan,
        concurrency: ToolConcurrencyProfile, approval: ?ApprovalRequest): Unit {
        if (detachedMetadata204.isSome() || metadataReturned204) { throw IllegalStateException("prepared DATA already has an owner") }
        callData204 = Some(call)
        operationPlanData204 = Some(plan); concurrencyData204 = Some(concurrency); approvalData204 = approval
        detachedMetadata204 = Some(owner)
    }
    func borrowDetachedPlan204(): NormalizedOperationPlan { operationPlanData204.getOrThrow() }
    // Only the private freshly loaded approval coordinator may consume this
    // wrapper. The paid owner checks exact producer, Core, exports and loans.
    // Move fields, not DATA or authority; the old wrapper becomes unreadable.
    func tryMovePrivateAuthorization204(actual: PlanCopyDataConsumer204,
        headerPayment: LogicalJsonOwnerReservation, headerInvoice: Int64,
        authorization: PreparedAuthorization): ?PreparedToolInvocation {
        match (detachedMetadata204) {
            case Some(owner) => owner.movePrivateAuthorization204(this, actual, headerPayment, headerInvoice, authorization)
            case None => None<PreparedToolInvocation>
        }
    }
    func privateAuthorizationShell204(owner: PreparedMetadataOwner204,
        authorization: PreparedAuthorization): PreparedToolInvocation {
        if (metadataReturned204 || catalogConsumer204.isSome() || nextPrepared204.isSome() ||
            !refEq(detachedMetadata204.getOrThrow(), owner)) {
            throw IllegalStateException("private approval metadata producer changed")
        }
        let next = PreparedToolInvocation(operationId, callData204.getOrThrow(),
            concurrencyData204.getOrThrow(), authorization, operationPlanData204.getOrThrow(),
            source, approval: approvalData204)
        // These are already privately copied immutable identifiers. Do not
        // materialize another String merely to change an authorization tag.
        next.planStepIdData204 = planStepIdData204
        next.planActionIdData204 = planActionIdData204
        next.detachedMetadata204 = Some(owner)
        next
    }
    func clearDetachedMetadata204(): Unit {
        callData204 = None<ToolCall>
        operationPlanData204 = None<NormalizedOperationPlan>; concurrencyData204 = None<ToolConcurrencyProfile>
        approvalData204 = None<ApprovalRequest>; planStepIdData204 = None<String>; planActionIdData204 = None<String>
        detachedMetadata204 = None<PreparedMetadataOwner204>; metadataReturned204 = true
    }
    var nextPrepared204: ?PreparedToolInvocation = None<PreparedToolInvocation>
    func ownCatalogConsumer204(value: ToolCatalogHostConsumer204): Bool {
        if (metadataReturned204) { throw IllegalStateException("prepared metadata has returned") }
        match (catalogConsumer204) {
            case Some(existing) =>
                if (!refEq(existing, value)) { throw IllegalStateException("prepared metadata already belongs to another live consumer") }
                false
            case None => catalogConsumer204 = Some(value); true
        }
    }
    private func requireMetadataExport204(requireCatalogFrame!: Bool = false): Unit {
        if (metadataReturned204) { throw IllegalStateException("prepared metadata has returned") }
        match (detachedMetadata204) { case Some(value) => value.exportFromProducer204(this)
            case None => match (catalogConsumer204) {
                case Some(value) => value.holdPreparedExport204(this, requireFrame: requireCatalogFrame)
                case None => () } }
    }
    func borrowPlanStepIdFrame204(): String { requireMetadataBorrow204(); planStepIdData204.getOrThrow() }
    func borrowPlanActionIdFrame204(): String { requireMetadataBorrow204(); planActionIdData204.getOrThrow() }
    func borrowOperationPlanFrame204(): NormalizedOperationPlan {
        requireMetadataBorrow204(); operationPlanData204.getOrThrow()
    }
    func borrowConcurrencyFrame204(): ToolConcurrencyProfile {
        requireMetadataBorrow204(); concurrencyData204.getOrThrow()
    }
    func borrowApprovalFrame204(): ?ApprovalRequest {
        requireMetadataBorrow204(); approvalData204
    }
    private func requireMetadataBorrow204(): Unit {
        if (metadataReturned204) { throw IllegalStateException("prepared metadata has returned") }
        if (detachedMetadata204.isNone()) {
            match (catalogConsumer204) { case Some(value) => value.requirePreparedBorrow204(this); case None => () }
        }
    }
    func clearCatalogMetadataFrame204(): ?PreparedToolInvocation {
        operationPlanData204 = None<NormalizedOperationPlan>
        planStepIdData204 = None<String>; planActionIdData204 = None<String>
        concurrencyData204 = None<ToolConcurrencyProfile>; approvalData204 = None<ApprovalRequest>
        catalogConsumer204 = None<ToolCatalogHostConsumer204>; metadataReturned204 = true
        let next = nextPrepared204; nextPrepared204 = None<PreparedToolInvocation>; next
    }

    public let source: PreparedInvocationSource

    // Compatibility view: a derived child is never a top-level committed call.
    public prop committedToolCall: ?CommittedToolCallRef {
        get() {
            if (source.kind == PreparedInvocationSourceKind.Committed) {
                source.rootToolCall
            } else { None }
        }
    }
    init(
        operationId: OperationId,
        call: ToolCall,
        concurrency: ToolConcurrencyProfile,
        authorization: PreparedAuthorization,
        operationPlan: NormalizedOperationPlan,
        source: PreparedInvocationSource,
        approval!: ?ApprovalRequest = None,
        planStepId!: String = "", planActionId!: String = ""
    ) {
        this.operationId = operationId
        this.callData204 = Some(call)
        this.concurrencyData204 = Some(concurrency)
        this.authorization = authorization
        this.approvalData204 = approval
        this.operationPlanData204 = Some(operationPlan)
        this.source = source
        this.planStepIdData204 = Some(String.fromUtf8(planStepId.toArray()))
        this.planActionIdData204 = Some(String.fromUtf8(planActionId.toArray()))
    }
}

public enum ToolPreparation {
    Ready(PreparedToolInvocation)
    | NeedsApproval(PreparedToolInvocation, ApprovalRequest)
    | Completed(ToolResult)
    | Denied(ToolDenial)
}

public enum ToolAuthorization {
    Ready(PreparedToolInvocation)
    | Completed(ToolResult)
    | Denied(ToolDenial)
}

public class ToolOutputChunk {
    public let callId: String
    public let channel: ToolOutputChannel
    public let content: String
    public let truncated: Bool

    public init(
        callId: String,
        channel: ToolOutputChannel,
        content: String,
        truncated!: Bool = false
    ) {
        if (callId.trimAscii() == "") {
            throw IllegalArgumentException("tool output call id must not be empty")
        }
        this.callId = callId
        this.channel = channel
        this.content = content
        this.truncated = truncated
    }
}

public interface ToolOutputSink {
    func emit(chunk: ToolOutputChunk): Result<Unit>
}

public class NoopToolOutputSink <: ToolOutputSink {
    public init() {}

    public func emit(chunk: ToolOutputChunk): Result<Unit> {
        let _ = chunk
        Result.Ok(())
    }
}

// A deterministic sink for executor/adapter contract tests. Production
// frontends provide their own bounded sink and map chunks to AgentEvent.
public class MemoryToolOutputSink <: ToolOutputSink {
    private let lock = Mutex()
    private let chunks = ArrayList<ToolOutputChunk>()

    public init() {}

    public func emit(chunk: ToolOutputChunk): Result<Unit> {
        lock.lock()
        try {
            chunks.add(chunk)
            Result.Ok(())
        } finally {
            lock.unlock()
        }
    }

    public func snapshot(): Array<ToolOutputChunk> {
        lock.lock()
        try {
            chunks.toArray()
        } finally {
            lock.unlock()
        }
    }
}

public func recoverableToolResult(
    callId: String,
    error: AgentError,
    receiptId!: String = ""
): ToolResult {
    let fields = ArrayList<ValueField>()
    // Keep the stable, model-facing error code at the top level. Additional
    // typed detail is additive, so existing consumers do not need to parse a
    // nested implementation-specific error envelope.
    fields.add(ValueField("error", textValue(error.code)))
    fields.add(ValueField("error_kind", textValue(toolErrorKindName(error.kind))))
    fields.add(ValueField("message", textValue(error.message)))
    fields.add(ValueField("retryable", boolValue(error.retryable)))
    fields.add(ValueField("failure_class", textValue(operationFailureClass(error))))
    fields.add(ValueField("error_detail", operationErrorValue(error)))
    let details = ArrayList<AgentValue>()
    for (field in error.fields) {
        details.add(objectValue([
            ValueField("name", textValue(field.name)),
            ValueField("value", textValue(field.value))
        ]))
    }
    fields.add(ValueField("fields", listValue(details.toArray())))
    ToolResult(
        callId,
        objectValue(fields.toArray()),
        isError: true,
        receiptId: receiptId
    )
}

func toolErrorKindName(kind: AgentErrorKind): String {
    match (kind) {
        case AgentErrorKind.Configuration => "configuration"
        case AgentErrorKind.Authentication => "authentication"
        case AgentErrorKind.PermissionDenied => "permission_denied"
        case AgentErrorKind.InvalidInput => "invalid_input"
        case AgentErrorKind.RateLimited => "rate_limited"
        case AgentErrorKind.Timeout => "timeout"
        case AgentErrorKind.Transport => "transport"
        case AgentErrorKind.Provider => "provider"
        case AgentErrorKind.Protocol => "protocol"
        case AgentErrorKind.Cancelled => "cancelled"
        case AgentErrorKind.BudgetExceeded => "budget_exceeded"
        case AgentErrorKind.Conflict => "conflict"
        case AgentErrorKind.RecoveryRequired => "recovery_required"
        case AgentErrorKind.Internal => "internal"
    }
}

func recoverableExecutorError(error: AgentError): Bool {
    if (error.code == "network.address_denied" ||
        error.code == "network.mode_denied" ||
        error.code == "network.policy_invalid" ||
        error.code == "network.gateway_unavailable") {
        return false
    }
    match (error.kind) {
        case AgentErrorKind.Configuration | AgentErrorKind.Cancelled | AgentErrorKind.BudgetExceeded
            | AgentErrorKind.RecoveryRequired | AgentErrorKind.Internal => false
        case _ => true
    }
}
