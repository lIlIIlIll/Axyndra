package agent_host_runtime

import agent_plugin_registry.*
import agent_ports.*


import agent_domain.*
import agent_extension_runtime.*
import agent_sdk.{PluginContributionKind, PluginToolExecutionProfile, PLUGIN_VIEW_MAX_BYTES}
import oros.json.*
import json_support.*
import tool_runtime.*
import agent_runtime.*
import process4cj as process
import std.collection.*
import std.fs.Path
import sandbox4cj.*
import std.sync.*
import std.time.*

// Only the two readonly profiles have a check that never publishes business data.
// Data-only and primitive Tools retain their existing preparation and error results.
private enum HostOrdinaryInputSelection { Resolved(AgentValue) | ReadonlyDelegation | ReadView }

private func resolvedOrdinaryInput(input: Result<AgentValue>): Result<HostOrdinaryInputSelection> {
    match (input) {
        case Result.Err(error) => Result.Err(error)
        case Result.Ok(value) => Result.Ok(HostOrdinaryInputSelection.Resolved(value))
    }
}

// Shared lifecycle owner for the process-backed JavaScript host. The
// extension runtime owns the wire protocol; this layer owns activation,
// cancellation bridging, tool registration, and canonical host error semantics.
public class HostJavaScriptPluginInvocationResult {
    public let value: AgentValue
    public let isError: Bool
    private let payloadRelease: () -> Unit

    public init(value: AgentValue, isError: Bool, releasePayload!: () -> Unit = { => () }) {
        this.value = value
        this.isError = isError
        this.payloadRelease = releasePayload
    }
    public func releasePayload(): Unit { payloadRelease() }
    func payloadRetirementCallback(): () -> Unit { payloadRelease }
}
// A published view identity. The host decides how (and whether) to render it;
// a plugin never receives terminal control or an approval surface through it.
public class HostJavaScriptPluginView {
    public let extensionId: String
    public let name: String
    public let description: String
    public let instanceGeneration: UInt64

    public init(extensionId: String, name: String, description: String,
        instanceGeneration!: UInt64 = 0u64) {
        this.extensionId = extensionId
        this.name = name
        this.description = description
        this.instanceGeneration = instanceGeneration
    }

    public prop routeName: String {
        get() { "plugin." + extensionId + "." + name }
    }
}
public class HostJavaScriptPluginCommand {
    public let extensionId: String
    public let name: String
    public let description: String
    public let instanceGeneration: UInt64

    public init(extensionId: String, name: String, description: String,
        instanceGeneration!: UInt64 = 0u64) {
        this.extensionId = extensionId
        this.name = name
        this.description = description
        this.instanceGeneration = instanceGeneration
    }

    public prop routeName: String {
        get() { "plugin." + extensionId + "." + name }
    }
}

public class HostJavaScriptPluginHook {
    public let extensionId: String
    public let descriptor: JavaScriptHookDescriptor

    public init(extensionId: String, descriptor: JavaScriptHookDescriptor) {
        this.extensionId = extensionId
        this.descriptor = descriptor
    }
}
// Freeze the actual protected directory, not portable components of a relative
// spelling. In particular, ../home must never become the absolute /home prefix.
private func hostCanonicalReadProtectionRoot217(root: String): String {
    if (root == "") { return "" }
    hostResolveThroughExistingAncestor(Path(root)).toString()
}

// A fresh CLI invocation owns only the two stateless Native connections
// selected by its actual primitive preparation. No service, daemon lease,
// result payload or session state is owned by this scope.
private class CliProcessWorkers180 {
    let thread: String
    let name: String
    var namespace = ""
    var generation: UInt64 = 0
    var callId = ""
    var provider = ""
    var localTool = ""
    let workers = ArrayList<(HostJavaScriptPluginGeneration, HostJavaScriptPluginThreadHost, JavaScriptExtensionHost)>()
    init(thread: String, name: String) { this.thread = thread; this.name = name }

    func matches(identity: JavaScriptHostInvocationIdentity, plugin: String, version: UInt64,
        tool: String, authority: String): Bool {
        callId != "" && thread == identity.threadId && namespace == plugin && generation == version &&
            callId == identity.callId && ((identity.kind == "tool" && tool == localTool) ||
            (identity.kind == "provider" && authority == "pure-policy" && tool == provider))
    }

    func finish(): Bool {
        var complete = true
        for ((mounted, entry, worker) in workers) {
            if (!finishProcessWorker180(mounted, entry, worker)) { complete = false }
        }
        complete
    }
}

private func tryReclaimIdleNativeWorker159(mounted: HostJavaScriptPluginGeneration,
    entry: HostJavaScriptPluginThreadHost, worker: JavaScriptExtensionHost): Bool {
    if (!entry.invokeLock.tryLock()) { return false }
    try {
        if (!entry.dataTransferLock.tryLock()) { return false }
        try {
            if (!refEq(entry.host, worker) || entry.pinned) { return false }
            worker.close()
            match (worker.awaitCleanup()) {
                case JavaScriptHostResult.Err(_) => false
                case JavaScriptHostResult.Ok(_) =>
                    if (!worker.collectCompletedDispatchData159()) { return false }
                    mounted.removeReturnedCliWorker180(entry, worker)
                    true
            }
        } finally { entry.dataTransferLock.unlock() }
    } finally { entry.invokeLock.unlock() }
}

private func finishProcessWorker180(mounted: HostJavaScriptPluginGeneration,
    entry: HostJavaScriptPluginThreadHost, worker: JavaScriptExtensionHost): Bool {
    entry.invokeLock.lock()
    try {
        if (!refEq(entry.host, worker) || entry.pinned) { return false }
        worker.close()
        match (worker.awaitCleanup()) {
            case JavaScriptHostResult.Err(_) => false
            case JavaScriptHostResult.Ok(_) =>
                if (!worker.collectCompletedDispatchData159()) { return false }
                mounted.removeReturnedCliWorker180(entry, worker)
                true
        }
    } finally { entry.invokeLock.unlock() }
}

public open class HostJavaScriptPluginHost {
    private let cliWorkers = HashMap<String, CliProcessWorkers180>()
    private var nextProcessWorker180: UInt64 = 0

    public func withCliProcessWorkers180(thread: String, name: String, invoke: () -> Int64): Result<Int64> {
        let scope = CliProcessWorkers180(thread, name)
        lock.lock()
        try {
            if (cliWorkers.contains(thread)) {
                return hostPluginResourceError("plugin.cli_scope_busy", "the CLI Thread already has an invocation")
            }
            cliWorkers[thread] = scope
        } finally { lock.unlock() }
        var complete = false
        let status = try { invoke() } finally {
            synchronized(lock) { cliWorkers.remove(thread) }
            complete = scope.finish()
        }
        if (!complete) { return hostPluginResourceError("plugin.cleanup_pending", "CLI process worker cleanup is pending") }
        Result.Ok(status)
    }

    func bindCliProcessWorkers180(thread: String, call: ToolCall, namespace: String,
        generation: UInt64, localTool: String, provider: String): Unit {
        synchronized(lock) {
            match (cliWorkers.get(thread)) {
                case Some(scope) =>
                    if (scope.name == call.name && scope.callId == "") {
                        scope.namespace = namespace; scope.generation = generation
                        scope.callId = call.callId; scope.provider = provider; scope.localTool = localTool
                    }
                case None => ()
            }
        }
    }
    // Same-bank payment remains in the actual Host even if reservation or
    // constructor/list registration throws after canonical handoff.
    private let pendingProcessPayments180 = ArrayList<HostPaidValueProjection151>()
    private let retainedProcessServices180 = ArrayList<HostHubDerivedProcessLease180>()
    func holdProcessPaymentBeforeAllocation180(value: HostPaidValueProjection151): Unit {
        synchronized(lock) { pendingProcessPayments180.add(value) }
    }
    func registerActualProcessLease180(value: HostHubDerivedProcessLease180, payment: HostPaidValueProjection151): Unit {
        lock.lock()
        try {
            for (index in 0..pendingProcessPayments180.size) {
                if (refEq(pendingProcessPayments180[index], payment)) {
                    retainedProcessServices180.add(value)
                    pendingProcessPayments180.remove(at: index)
                    return
                }
            }
            throw IllegalStateException("actual process lease has no retained original payment")
        } finally { lock.unlock() }
    }
    private let childBackendLock111 = Mutex()
    private var childBackend111: ?HostPluginChildBackend111 = None
    func bindChildBackend111(value: HostPluginChildBackend111): Result<Unit> {
        childBackendLock111.lock()
        try {
            if (childBackend111.isSome()) { return hostPluginResourceError("child.backend_already_bound", "child backend is already installed") }
            childBackend111 = Some(value)
            Result.Ok(())
        } finally { childBackendLock111.unlock() }
    }
    func childOptions111(context: ToolInvocationContext): Result<AgentValue> {
        let backend: ?HostPluginChildBackend111
        childBackendLock111.lock()
        try { backend = childBackend111 } finally { childBackendLock111.unlock() }
        let actual = match (backend) {
            case Some(value) => value
            case None => return hostPluginResourceError<AgentValue>("child.backend_missing",
                "actual controlled child backend is unavailable")
        }
        match (actual.backgroundEnabledFor(context)) {
            case Result.Err(error) => Result.Err(error)
            case Result.Ok(enabled) => Result.Ok(objectValue([ValueField("background_enabled", boolValue(enabled))]))
        }
    }
    func processOptions180(context:ToolInvocationContext,meter:HostPaidValueProjection151):Result<AgentValue>{
        let backend:?HostPluginChildBackend111
        childBackendLock111.lock();try{backend=childBackend111}finally{childBackendLock111.unlock()}
        let actual=match(backend){case Some(value)=>value;case None=>return hostPluginResourceError<AgentValue>(
            "child.backend_missing","actual process resource owner is unavailable")}
        let facts=match(actual.processFacts180(context,meter)){case Result.Err(error)=>return Result.Err(error);case Result.Ok(value)=>value}
        // The backend paid for the facts. Only the outer two fields, the
        // reference and background flag are new; fund before construction.
        meter.fundProcessStorage180(4096)
        meter.fundAdditional151(0, 16)
        let enabled = match (actual.backgroundEnabledFor(context)) {
            case Result.Err(error) => return Result.Err(error)
            case Result.Ok(value) => value
        }
        Result.Ok(objectValue([ValueField("background_enabled",boolValue(enabled)),ValueField("process_facts",facts)]))
    }
    func observeProcessPreparation180(context:ToolInvocationContext,request:AgentValue,
        meter:HostPaidValueProjection151):Result<AgentValue>{
        let backend:?HostPluginChildBackend111
        childBackendLock111.lock();try{backend=childBackend111}finally{childBackendLock111.unlock()}
        match(backend){case Some(value)=>value.observeProcessPreparation180(context,request,meter)
            case None=>hostPluginResourceError("child.backend_missing","actual process resource owner is unavailable")}
    }
    func observeResultSlot150(context: ToolInvocationContext, consume: (Bool, Int64, Bool) -> Unit): Result<Unit> {
        let backend: ?HostPluginChildBackend111
        childBackendLock111.lock()
        try { backend = childBackend111 } finally { childBackendLock111.unlock() }
        match (backend) {
            case Some(value) => value.observeResultSlot150(context, consume)
            case None => hostPluginResourceError("child.backend_missing", "actual controlled child backend is unavailable") }
    }
    func observePeerPreparation111(context:ToolInvocationContext,recipient:String,
        scope:HostPluginPeerPreparationSnapshot111):Result<AgentValue> {
        let backend:?HostPluginChildBackend111
        childBackendLock111.lock()
        try {backend=childBackend111}finally{childBackendLock111.unlock()}
        match(backend){case Some(value)=>value.observeMember(context,recipient,scope)
            case None=>hostPluginResourceError("peer.backend_missing","the actual member owner is unavailable")}
    }
    func readPeerMember111(context:ToolInvocationContext,request:AgentValue,
        read:HostPluginPeerReadCustody111):Result<AgentValue> {
        let backend:?HostPluginChildBackend111
        childBackendLock111.lock()
        try {backend=childBackend111}finally{childBackendLock111.unlock()}
        match(backend){case Some(value)=>value.readMember(context,request,read)
            case None=>hostPluginResourceError("peer.backend_missing","the actual member owner is unavailable")}
    }
    func primitiveParentResultPersisted111(context:ToolInvocationContext,result:ToolResult):Result<Unit> {
        let backend:?HostPluginChildBackend111
        childBackendLock111.lock()
        try {backend=childBackend111}finally{childBackendLock111.unlock()}
        match(backend){case Some(value)=>value.parentResultPersisted(context,result);case None=>Result<Unit>.Ok(())}
    }
    private let lock = Mutex()
    private let serviceEndpointSeal = HostServiceEndpointSeal()
    private let generations = ArrayList<HostJavaScriptPluginGeneration>()
    // Cleanup-only owners, never dispatch candidates. This also accounts for
    // failed bootstrap processes that never acquired an active generation.
    private let retainedCleanup = ArrayList<JavaScriptExtensionHost>()
    private let primitiveConfigurations111 = HostPrimitiveConfigurationCache111()
    private let canonicalProjectionConfigurations173 = HostCanonicalProjectionConfigurationCache173()
    private var closed = false
    private var nextInstanceGeneration: UInt64 = 1u64

    private let launcher: JavaScriptHostProcessLauncher
    private let settingsRoot: String
    private var installedRegistry: ?PluginRegistry = None
    private let configureDocumentBackends: (HostPluginDocumentConfiguration)->Result<Unit>
    private let readViewStateRoot: String
    private let readTargetInspectors: HostReadTargetInspectorFactory
    private var contextReadComponents: ?() -> RegistryContextComponentSnapshot = None
    private var readViewCleanup: ?() -> Result<Unit> = None
    private var contextReadCleanup: ?() -> Result<Unit> = None
    private var documentPayloadFactory: ?(RunId,OperationId,OperationId,() -> Result<Unit>) -> Result<HostDocumentPayloadCommitReader> = None
    private var documentDataFactory: ?(?LogicalJsonOwnerReservation) -> Result<HostDocumentDataSession> = None
    private var nextDocumentQuerySequence:Int64=1
    private var toolInputAttachmentOwner: ?HostToolInputAttachmentOwner = None
    public init(readTargetInspectors: HostReadTargetInspectorFactory,
        settingsRoot!: String = "", readViewStateRoot!: String = "",
        documentBackends!: (HostPluginDocumentConfiguration)->Result<Unit> = {_=>Result.Ok(())}) {
        this.settingsRoot = hostCanonicalReadProtectionRoot217(settingsRoot)
        this.configureDocumentBackends=documentBackends
        this.readViewStateRoot = hostCanonicalReadProtectionRoot217(readViewStateRoot)
        this.readTargetInspectors = readTargetInspectors
        launcher = HostSandboxedJavaScriptHostLauncher()
    }
    public func ownRegistry(registry: PluginRegistry): Result<Unit> {
        lock.lock(); try {
            if (closed || installedRegistry.isSome() || !generations.isEmpty() ||
                hostCanonicalReadProtectionRoot217(registry.settingsRoot) != settingsRoot) {
                return hostPluginResourceError("plugin.registry_owner_conflict", "host must bind its actual installed registry before activation")
            }
            installedRegistry = Some(registry); Result.Ok(())
        } finally { lock.unlock() }
    }
    public func bindLifecycleService(configuration: HostPluginLifecycleConfiguration, serviceId: String,
        targetThread: ThreadId, workspaceRoot: String, hostLimits: ExecutionResourceLimits,
        permissionDomain: String, expectedGeneration: UInt64): Result<HostPluginLifecycleLaunchGrant> {
        let identity = match (serviceInstanceIdentity(configuration.namespace, expectedGeneration)) {
            case Result.Err(error) => return Result.Err(error)
            case Result.Ok(value) => value
        }
        configuration.bindService(serviceId, targetThread, identity, workspaceRoot, hostLimits, permissionDomain,
            registryAdmission: Some({ => enterRegistryEffect(configuration.namespace, expectedGeneration) }))
    }
    func ownToolInputAttachments(artifacts: HostArtifactStore): Result<Unit> {
        lock.lock(); try {
            if (closed || toolInputAttachmentOwner.isSome()) { return hostPluginResourceError("input_attachment.owner_conflict", "input owner is already bound or closed") }
            toolInputAttachmentOwner = Some(HostToolInputAttachmentOwner(artifacts)); Result.Ok(())
        } finally { lock.unlock() }
    }
    func prepareToolInputAttachment(context: ToolInvocationContext, prepared: PreparedToolInvocation,
        namespace: String, contribution: String, generation: UInt64): Result<?HostToolInputAttachmentSession> {
        if (!prepared.matchesFrozenPlan(FrozenPluginPlanRule.ReadonlyInputAttachment)) { return Result.Ok(Option<HostToolInputAttachmentSession>.None) }
        lock.lock()
        let actual: ?HostToolInputAttachmentOwner = try { if (closed) { None } else { toolInputAttachmentOwner } } finally { lock.unlock() }
        let owner = match (actual) { case Some(value) => value
            case None => return hostPluginResourceError("input_attachment.owner_missing", "input owner is not available") }
        let session = match (owner.acquire(this, context, prepared, namespace, contribution, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        match (session.stage()) {
            case Result.Err(error) => session.abort(); Result.Err(error)
            case Result.Ok(_) => Result.Ok(Some(session)) }
    }
    public func toolInputAttachmentDeclaration(namespace: String, tool: String, generation: UInt64): Result<AgentValue> {
        let descriptor = match (servicePackageData81(namespace, generation)) { case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        if (descriptor.entryKind != PluginEntryKind.NativeExecutable) { return hostPluginResourceError("input_attachment.native_required", "input attachment requires an actual native Tool") }
        lock.lock(); try {
            let active = match (findLocked(namespace)) { case Some(value) => value
                case None => return hostPluginResourceError("input_attachment.instance_stale", "input contribution is no longer active") }
            if (generation == 0u64 || active.isClosing() || active.instanceGeneration != generation || active.descriptor.contentDigest != descriptor.contentDigest) {
                return hostPluginResourceError("input_attachment.instance_stale", "input contribution changed generation or package") }
            for (declared in descriptor.contributions where declared.kind == PluginContributionKind.Tool && declared.name == tool &&
                declared.executionProfile == PluginToolExecutionProfile.Brokered && declared.inputAttachmentField != "") {
                for (ready in active.tools where ready.name == tool && ready.executionProfile == declared.executionProfile &&
                    ready.inputAttachmentField == declared.inputAttachmentField && ready.inputAttachmentMaxBytes == declared.inputAttachmentMaxBytes) {
                    return Result.Ok(objectValue([ValueField("field", textValue(declared.inputAttachmentField)), ValueField("max_bytes", integerValue(declared.inputAttachmentMaxBytes))])) }
            }
            hostPluginResourceError("input_attachment.declaration_missing", "actual manifest and ready Tool have no matching input declaration")
        } finally { lock.unlock() }
    }
    public func readTargetInspector(workspaceRoot: String): HostReadTargetInspector {
        readTargetInspectors(workspaceRoot)
    }
    public func ownReadViewCleanup(cleanup: () -> Result<Unit>): Result<Unit> {
        lock.lock()
        try {
            if (closed || readViewCleanup.isSome()) { return hostPluginResourceError("read_view.owner_conflict", "read-view cleanup owner is already bound or closed") }
            readViewCleanup = Some(cleanup); Result.Ok(())
        } finally { lock.unlock() }
    }
    public func ownContextReadCleanup(cleanup: () -> Result<Unit>): Result<Unit> {
        lock.lock()
        try {
            if (closed || contextReadCleanup.isSome()) {
                return hostPluginResourceError("context.read_owner_conflict", "context read cleanup owner is already bound or closed")
            }
            contextReadCleanup = Some(cleanup); Result.Ok(())
        } finally { lock.unlock() }
    }
    public func ownDocumentPayloadFactory(factory: (RunId,OperationId,OperationId,() -> Result<Unit>) -> Result<HostDocumentPayloadCommitReader>): Result<Unit> {
        lock.lock();try {
            if(closed || documentPayloadFactory.isSome()) { return hostPluginResourceError("plugin.document_payload_owner_conflict", "document payload factory is already bound or closed") }
            documentPayloadFactory=Some(factory);Result.Ok(())
        } finally { lock.unlock() }
    }
    public func documentPayloadCommitReader(run: RunId,parent: OperationId,operation: OperationId,
        guard: () -> Result<Unit>): Result<HostDocumentPayloadCommitReader> {
        lock.lock()
        let selected: ?(RunId,OperationId,OperationId,() -> Result<Unit>) -> Result<HostDocumentPayloadCommitReader> =
            try { if(closed) { None } else { documentPayloadFactory } } finally { lock.unlock() }
        match(selected) { case Some(factory) => factory(run,parent,operation,guard)
            case None => hostPluginResourceError("plugin.document_payload_owner_missing", "document payload owner is unavailable") }
    }
    public func ownDocumentDataFactory(factory:()->Result<HostDocumentDataSession>):Result<Unit>{
        bindDocumentDataFactory({ payment =>
            if (payment.isSome()) {
                return hostPluginResourceError<HostDocumentDataSession>("plugin.document_query_owner_missing",
                    "managed terminal requires the installed session collector")
            }
            factory()
        })
    }
    func bindDocumentDataFactory(factory:(?LogicalJsonOwnerReservation)->Result<HostDocumentDataSession>):Result<Unit>{
        lock.lock();try{
            if(closed || documentDataFactory.isSome()){return hostPluginResourceError("plugin.document_query_owner_conflict","document data owner is already bound or closed")}
            documentDataFactory=Some(factory);Result.Ok(())
        }finally{lock.unlock()}
    }
    public func documentDataSession():Result<HostDocumentDataSession>{ documentDataSession(None) }
    func documentDataSession(payment: ?LogicalJsonOwnerReservation):Result<HostDocumentDataSession>{
        lock.lock()
        let selected = try { if (closed) { None<(?LogicalJsonOwnerReservation) -> Result<HostDocumentDataSession>> }
            else { documentDataFactory } } finally { lock.unlock() }
        match(selected){case Some(factory)=>factory(payment);case None=>hostPluginResourceError("plugin.document_query_owner_missing","document data owner is unavailable")}
    }
    public func documentDataWorker(namespace:String,generation:UInt64,thread:String,scope:String):Result<HostDocumentDataWorker>{
        let selected=match(find(namespace)){case Some(value)=>value;case None=>return hostPluginResourceError("plugin.document_query_owner_stale","document worker generation is unavailable")}
        if(selected.instanceGeneration!=generation){return hostPluginResourceError("plugin.document_query_owner_stale","document worker generation changed")}
        let key=stringifyUnifiedJson(objectValue([ValueField("thread",textValue(thread)),ValueField("authority",textValue(scope)),
            ValueField("provider_sequence",textValue("provider-invoke-i63-v1"))]))
        let entry=match(acquireThreadHostReclaimingIdle159(selected,key,launcher,providerSequence:true)){
            case JavaScriptHostResult.Err(error)=>retainCleanupError(error);return Result.Err(hostJavascriptPluginAgentError(error))
            case JavaScriptHostResult.Ok(value)=>value}
        entry.dataTransferLock.lock()
        var transferred=false
        try{
            let current=match(acquireThreadHostReclaimingIdle159(selected,key,launcher,providerSequence:true)){
                case JavaScriptHostResult.Err(error)=>retainCleanupError(error);return Result.Err(hostJavascriptPluginAgentError(error))
                case JavaScriptHostResult.Ok(value)=>value}
            if(!refEq(entry,current)){return hostPluginResourceError("plugin.document_query_worker_changed","pure data worker changed during selection")}
            let result=HostDocumentDataWorker(entry,entry.host);transferred=true;Result.Ok(result)
        }finally{if(!transferred){entry.dataTransferLock.unlock()}}
    }
    public func contextDataWorker(namespace:String,generation:UInt64,thread:String,scope:String):Result<HostDocumentDataWorker>{
        let selected=match(find(namespace)){case Some(value)=>value;case None=>return hostPluginResourceError("plugin.document_query_owner_stale","document worker generation is unavailable")}
        if(selected.instanceGeneration!=generation){return hostPluginResourceError("plugin.document_query_owner_stale","document worker generation changed")}
        if(thread=="" || !scope.startsWith("pure-context-data:")){
            return hostPluginResourceError("context.document_worker_scope","typed context data worker requires its private pure scope")}
        let key=stringifyUnifiedJson(objectValue([ValueField("thread",textValue(thread)),ValueField("authority",textValue(scope))]))
        let entry=match(acquireThreadHostReclaimingIdle159(selected,key,launcher,providerSequence:false)){
            case JavaScriptHostResult.Err(error)=>retainCleanupError(error);return Result.Err(hostJavascriptPluginAgentError(error))
            case JavaScriptHostResult.Ok(value)=>value}
        entry.dataTransferLock.lock()
        var transferred=false
        try{
            let current=match(acquireThreadHostReclaimingIdle159(selected,key,launcher,providerSequence:false)){
                case JavaScriptHostResult.Err(error)=>retainCleanupError(error);return Result.Err(hostJavascriptPluginAgentError(error))
                case JavaScriptHostResult.Ok(value)=>value}
            if(!refEq(entry,current)){return hostPluginResourceError("plugin.document_query_worker_changed","pure data worker changed during selection")}
            let result=HostDocumentDataWorker(entry,entry.host);transferred=true;Result.Ok(result)
        }finally{if(!transferred){entry.dataTransferLock.unlock()}}
    }
    // Only the distinct v3 operator journal purpose selects this worker.
    // The profile discriminator is part of its actual process address, not
    // an alias or a reset of an old4096 context connection's counter.
    public func contextJournalDataWorker(namespace:String,generation:UInt64,thread:String,scope:String):Result<HostDocumentDataWorker>{
        let selected=match(find(namespace)){case Some(value)=>value;case None=>return hostPluginResourceError("plugin.document_query_owner_stale","document worker generation is unavailable")}
        if(selected.instanceGeneration!=generation){return hostPluginResourceError("plugin.document_query_owner_stale","document worker generation changed")}
        if(thread=="" || !scope.startsWith("pure-context-journal-data:")){
            return hostPluginResourceError("context.document_worker_scope","typed journal context worker requires its separate private pure scope")}
        let key=stringifyUnifiedJson(objectValue([ValueField("thread",textValue(thread)),ValueField("authority",textValue(scope)),
            ValueField("context_sequence",textValue("context-invoke-i63-v1"))]))
        let entry=match(acquireThreadHostReclaimingIdle159(selected,key,launcher,contextSequence:true)){
            case JavaScriptHostResult.Err(error)=>retainCleanupError(error);return Result.Err(hostJavascriptPluginAgentError(error))
            case JavaScriptHostResult.Ok(value)=>value}
        entry.dataTransferLock.lock();var transferred=false
        try{
            let current=match(acquireThreadHostReclaimingIdle159(selected,key,launcher,contextSequence:true)){
                case JavaScriptHostResult.Err(error)=>retainCleanupError(error);return Result.Err(hostJavascriptPluginAgentError(error))
                case JavaScriptHostResult.Ok(value)=>value}
            if(!refEq(entry,current)){return hostPluginResourceError("plugin.document_query_worker_changed","pure context journal worker changed during selection")}
            let result=HostDocumentDataWorker(entry,entry.host);transferred=true;Result.Ok(result)
        }finally{if(!transferred){entry.dataTransferLock.unlock()}}
    }
    public func allocateDocumentDataSequence():Result<Int64>{
        lock.lock();try{
            if(closed || nextDocumentQuerySequence==9223372036854775807){return hostPluginResourceError("plugin.document_query_sequence_exhausted","document data sequence cannot wrap")}
            let value=nextDocumentQuerySequence;nextDocumentQuerySequence++;Result.Ok(value)
        }finally{lock.unlock()}
    }
    public func readViewSensitive(source: String): Bool {
        if (hostSensitiveReadPath(source)) { return true }
        for (root in [settingsRoot, readViewStateRoot] where root != "") {
            if (hostPathComponentsContain(Path(root).normalize().toString(), source)) { return true }
        }
        for (part in source.split("/") where
            [".axyndra", ".git", ".hg", ".svn", ".ssh", ".gnupg", ".aws", ".kube"].contains(part.toAsciiLower())) { return true }
        Path(source).fileName.toAsciiLower().startsWith(".env.")
    }
    public func ownContextReadComponents(capture: () -> RegistryContextComponentSnapshot): Result<Unit> {
        lock.lock()
        try {
            if (closed || contextReadComponents.isSome()) {
                return hostPluginResourceError("context.read_scope_owner_conflict", "data root projection is already bound or closed") }
            contextReadComponents = Some(capture); Result.Ok(())
        } finally { lock.unlock() }
    }
    public func contextReadHardSensitive(source: String): Bool {
        if (hostSensitiveReadPath(source) || (readViewStateRoot != "" &&
            hostPathComponentsContain(Path(readViewStateRoot).normalize().toString(), source))) { return true }
        for (part in source.split("/") where
            [".git", ".hg", ".svn", ".ssh", ".gnupg", ".aws", ".kube"].contains(part.toAsciiLower())) { return true }
        Path(source).fileName.toAsciiLower().startsWith(".env.")
    }
    private var taskContextReadBoundary: ?((RunId, String) -> Result<Unit>) = None

    // Trusted composition seam. The callback reads the existing immutable Run
    // binding; providers cannot supply a scope, approval or replacement root.
    public func ownTaskContextReadBoundary(validate: (RunId, String) -> Result<Unit>): Result<Unit> {
        lock.lock()
        try {
            if (closed || taskContextReadBoundary.isSome()) {
                return hostPluginResourceError("context.task_scope_owner_conflict", "task context scope boundary is already bound or closed") }
            taskContextReadBoundary = Some(validate)
            Result.Ok(())
        } finally { lock.unlock() }
    }

    public func validateTaskContextResource(runId: RunId, source: String): Result<Unit> {
        lock.lock(); let validate = try { taskContextReadBoundary } finally { lock.unlock() }
        match (validate) {
            case Some(check) => check(runId, source)
            case None => Result.Ok(())
        }
    }

    public func captureContextReadScopes(): Result<HostContextReadScopes> {
        // Never hold the process-host lock while entering the existing registry.
        lock.lock(); let provider = try { contextReadComponents } finally { lock.unlock() }
        let components: ?RegistryContextComponentSnapshot = try {
            match (provider) { case Some(capture) => Some(capture()); case None => None }
        } catch (_: Exception) { return hostPluginResourceError("context.read_scopes_changed", "installed data roots are unavailable") }
        try { hostLoadContextReadScopes(this, settingsRoot, components) }
        finally { match (components) { case Some(value) => value.close(); case None => () } }
    }

    public func withContextReadScopes<T>(action: (HostContextReadScopes) -> Result<T>): Result<T> {
        lock.lock(); let provider = try { contextReadComponents } finally { lock.unlock() }
        let components: ?RegistryContextComponentSnapshot = try {
            match (provider) { case Some(capture) => Some(capture()); case None => None }
        } catch (_: Exception) { return hostPluginResourceError("context.read_scopes_changed", "installed data roots are unavailable") }
        let scopes = try {
            match (hostLoadContextReadScopes(this, settingsRoot, components, scoped: true)) {
                case Result.Ok(value) => value
                case Result.Err(error) => return Result.Err(error)
            }
        } finally {
            match (components) { case Some(value) => value.close(); case None => () }
        }
        try { action(scopes) } finally { scopes.closeScoped104() }
    }
    public func prepareHttp(context: ToolInvocationContext, call: ToolCall,
        namespace: String, tool: String, generation: UInt64): Result<AgentValue> {
        hostPreparePluginHttpInvocation(this, settingsRoot, namespace, tool, generation, context, call)
    }
    public func prepareReadView(context: ToolInvocationContext, call: ToolCall,
        namespace: String, tool: String, generation: UInt64): Result<AgentValue> {
        hostPreparePluginReadViewInvocation(this, settingsRoot, namespace, tool, generation, context, call)
    }
    func prepareReadViewOwned204(context: ToolInvocationContext, call: ToolCall,
        namespace: String, tool: String, generation: UInt64): Result<ToolCanonicalArgumentsOwner204> {
        hostPrepareReadViewOwned204(this, settingsRoot, namespace, tool, generation, context, call)
    }
    public func readonlyDelegationTool(name: String): Bool {
        lock.lock()
        try {
            for (generation in generations where !generation.isClosing() &&
                generation.descriptor.requestedCapabilities.contains("tool.readonly")) {
                for (tool in generation.toolNames() where name == "plugin." + generation.extensionId + "." + tool) { return true }
            }
            false
        } finally { lock.unlock() }
    }
    public func prepareReadonlyDelegation(context: ToolInvocationContext, call: ToolCall,
        namespace: String, tool: String, generation: UInt64): Result<AgentValue> {
        hostPreparePluginReadonlyDelegation(this, settingsRoot, namespace, tool, generation, context, call)
    }
    func prepareReadonlyDelegationOwned204(context: ToolInvocationContext, call: ToolCall,
        namespace: String, tool: String, generation: UInt64): Result<ToolCanonicalArgumentsOwner204> {
        hostPrepareReadonlyDelegationOwned204(this, settingsRoot, namespace, tool, generation, context, HostReadonlyDelegationInput.Raw(call.name, call.arguments))
    }

    public func delegationInput(context: ToolInvocationContext, prepared: PreparedToolInvocation,
        namespace: String, tool: String, generation: UInt64): Result<AgentValue> {
        hostValidatePluginReadonlyDelegation(this, settingsRoot, namespace, tool, generation, context, prepared)
    }
    func checkReadonlyDelegation(context: ToolInvocationContext, prepared: PreparedToolInvocation,
        namespace: String, tool: String, generation: UInt64): Result<Unit> {
        hostCheckPluginReadonlyDelegation(this, settingsRoot, namespace, tool, generation, context, prepared)
    }
    // Classifies an actual current inspected contribution; this is not a grant.
    public func toolExecutionProfile(namespace: String, tool: String,
        generation: UInt64): Result<PluginToolExecutionProfile> {
        let descriptor = match (servicePackageData81(namespace, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        // Pi registers its actual Tools in the ready handshake. Read that
        // same current generation; manifest absence never grants a native Tool.
        if (descriptor.ecosystem == PluginEcosystem.Pi && descriptor.entryKind == PluginEntryKind.JavaScript) {
            lock.lock()
            try {
                match (findLocked(namespace)) {
                    case Some(current) =>
                        if (generation == 0u64 || current.instanceGeneration != generation || current.isClosing() ||
                            current.descriptor.contentDigest != descriptor.contentDigest) {
                            return hostPluginResourceError("plugin.instance_stale", "plugin Tool instance was replaced or revoked")
                        }
                        for (entry in current.tools where entry.name == tool) {
                            if (entry.executionProfile != PluginToolExecutionProfile.Brokered) {
                                return hostPluginResourceError("plugin.tool_profile_changed", "Pi Tool cannot change its brokered execution profile")
                            }
                            return Result.Ok(entry.executionProfile)
                        }
                    case None => return hostPluginResourceError("plugin.instance_stale", "plugin Tool instance was replaced or revoked")
                }
                return hostPluginResourceError("plugin.tool_contribution_missing", "no current registered Pi Tool exists")
            } finally { lock.unlock() }
        }
        for (entry in descriptor.contributions where entry.kind == PluginContributionKind.Tool && entry.name == tool) {
            return Result.Ok(entry.executionProfile) }
        hostPluginResourceError("plugin.tool_contribution_missing", "no current inspected Tool contribution exists")
    }
    public func prepareDataOnlyTool(context: ToolInvocationContext, call: ToolCall,
        namespace: String, tool: String, generation: UInt64): Result<AgentValue> {
        dataOnlyArguments(context, call.name == "plugin." + namespace + "." + tool, call.arguments, namespace, tool, generation)
    }
    private func dataOnlyArguments(context: ToolInvocationContext, nameMatches: Bool, arguments: AgentValue,
        namespace: String, tool: String, generation: UInt64): Result<AgentValue> {
        match (toolExecutionProfile(namespace, tool, generation)) {
            case Result.Err(error) => return Result.Err(error)
            case Result.Ok(profile) => if (profile != PluginToolExecutionProfile.DataOnly) {
                return hostPluginResourceError("plugin.tool_profile_changed", "Tool no longer has its frozen data-only restriction") }
        }
        if (context.epoch < 1 || !nameMatches ||
            arguments.field(CONTEXT_READ_INPUT_FIELD).isSome() || arguments.field("host_plan").isSome()) {
            return hostPluginResourceError("plugin.data_tool_input_invalid", "data-only Tools cannot supply a context fact or Host plan") }
        Result.Ok(arguments)
    }
    public func ordinaryToolInput(context: ToolInvocationContext, prepared: PreparedToolInvocation,
        namespace: String, tool: String, generation: UInt64): Result<AgentValue> {
        match (selectOrdinaryInput(context, prepared, namespace, tool, generation)) {
            case Result.Err(error) => Result.Err(error)
            case Result.Ok(HostOrdinaryInputSelection.Resolved(value)) => Result.Ok(value)
            case Result.Ok(HostOrdinaryInputSelection.ReadonlyDelegation) => delegationInput(context, prepared, namespace, tool, generation)
            case Result.Ok(HostOrdinaryInputSelection.ReadView) => readViewInput(prepared, namespace, tool, generation)
        }
    }

    func checkOrdinaryToolInput(context: ToolInvocationContext, prepared: PreparedToolInvocation,
        namespace: String, tool: String, generation: UInt64): Result<Unit> {
        match (selectOrdinaryInput(context, prepared, namespace, tool, generation)) {
            case Result.Err(error) => Result.Err(error)
            case Result.Ok(HostOrdinaryInputSelection.Resolved(_)) => Result.Ok(())
            case Result.Ok(HostOrdinaryInputSelection.ReadonlyDelegation) => checkReadonlyDelegation(context, prepared, namespace, tool, generation)
            case Result.Ok(HostOrdinaryInputSelection.ReadView) => checkReadViewInput(prepared, namespace, tool, generation)
        }
    }

    private func selectOrdinaryInput(context: ToolInvocationContext, prepared: PreparedToolInvocation,
        namespace: String, tool: String, generation: UInt64): Result<HostOrdinaryInputSelection> {
        let descriptor = match (servicePackageData81(namespace, generation)) { case Result.Ok(value) => value; case Result.Err(error) => return Result.Err(error) }
        let profile = match (toolExecutionProfile(namespace, tool, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        if (profile == PluginToolExecutionProfile.DataOnly) {
            let plan = prepared.operationPlan
            let version = match (instanceExecutorVersion(namespace, generation)) {
                case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
            if (plan.toolName != "plugin." + namespace + "." + tool ||
                plan.implementation.toolVersion != version ||
                plan.implementation.implementationFingerprint != namespace + ":" + descriptor.contentDigest ||
                plan.requiredCapabilities.size != 1 || plan.requiredCapabilities[0].kind != CapabilityKind.WorkspaceRead ||
                plan.effectClass != OperationEffectClass.ReadOnly || !networkPolicyModeIsDenied(plan.networkPolicy.mode) ||
                !plan.networkPolicy.egress.isEmpty() || !plan.networkPolicy.publish.isEmpty() ||
                !plan.resolvedHosts.isEmpty() || !plan.contextReadFacts.isEmpty()) {
                return hostPluginResourceError("plugin.tool_profile_changed", "data-only Tool lost its exact current contribution and restricted plan") }
            return resolvedOrdinaryInput(dataOnlyArguments(context, prepared.textEquals(PreparedMetadataText.CallName, "plugin." + namespace + "." + tool),
                plan.canonicalArguments, namespace, tool, generation))
        }
        let primitive = match (primitiveSelected191(namespace, tool, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        if (primitive || prepared.matchesFrozenPlan(FrozenPluginPlanRule.PrimitiveChildParent)) {
            return resolvedOrdinaryInput(hostChildInvocationInput111(this, context, prepared, namespace, tool, generation)) }
        Result.Ok(if (descriptor.requestedCapabilities.contains("tool.readonly")) { HostOrdinaryInputSelection.ReadonlyDelegation }
            else { HostOrdinaryInputSelection.ReadView })
    }
    // Borrowed DATA only. The exact original data-only profile predicates
    // are consumed completely; no canonical arguments escape this frame.
    func ordinaryPlainDataOnlyFrame204(context: ToolInvocationContext, plan: NormalizedOperationPlan,
        prepared: PreparedToolInvocation, namespace: String, tool: String, generation: UInt64): Result<Unit> {
        let descriptor = match (servicePackageData81(namespace, generation)) { case Result.Ok(value) => value; case Result.Err(error) => return Result.Err(error) }
        let profile = match (toolExecutionProfile(namespace, tool, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        if (profile != PluginToolExecutionProfile.DataOnly) {
            return hostPluginResourceError("plugin.tool_profile_changed", "Tool no longer has its frozen data-only restriction") }
        let version = match (instanceExecutorVersion(namespace, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        if (plan.toolName != "plugin." + namespace + "." + tool ||
            plan.implementation.toolVersion != version ||
            plan.implementation.implementationFingerprint != namespace + ":" + descriptor.contentDigest ||
            plan.requiredCapabilities.size != 1 || plan.requiredCapabilities[0].kind != CapabilityKind.WorkspaceRead ||
            plan.effectClass != OperationEffectClass.ReadOnly || !networkPolicyModeIsDenied(plan.networkPolicy.mode) ||
            !plan.networkPolicy.egress.isEmpty() || !plan.networkPolicy.publish.isEmpty() ||
            !plan.resolvedHosts.isEmpty() || !plan.contextReadFacts.isEmpty()) {
            return hostPluginResourceError("plugin.tool_profile_changed", "data-only Tool lost its exact current contribution and restricted plan") }
        match (dataOnlyArguments(context, prepared.textEquals(PreparedMetadataText.CallName, "plugin." + namespace + "." + tool),
            plan.canonicalArguments, namespace, tool, generation)) {
            case Result.Err(error) => Result.Err(error); case Result.Ok(_) => Result.Ok(()) }
    }
    func plainDataOnlyReadViewFrame204(plan: NormalizedOperationPlan, namespace: String,
        tool: String, generation: UInt64): Result<Unit> {
        // Preserve the original read-view package predicate. For a plain
        // data-only plan the same validator rejects a requested resource view.
        match (hostCheckCurrentReadViewParent(this, settingsRoot, namespace, tool, generation, { rule => rule.matches(plan) })) {
            case Result.Err(error) => Result.Err(error); case Result.Ok(_) => Result.Ok(()) }
    }

    func readViewInvocationWindow(context: ToolInvocationContext, prepared: PreparedToolInvocation,
        namespace: String, tool: String, generation: UInt64): Result<?HostReadViewCallWindow> {
        let descriptor = match (servicePackageData81(namespace, generation)) { case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        if (!descriptor.requestedCapabilities.contains("process.readview")) { return Result<?HostReadViewCallWindow>.Ok(Option<HostReadViewCallWindow>.None) }
        match (checkReadViewInput(prepared, namespace, tool, generation)) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
        let configuration = match (loadHostPluginHttpConfiguration(settingsRoot, namespace, descriptor.contentDigest)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        match (prepared.withCanonicalCallInput(frozenReadViewDeadlineText)) { case None => Result<?HostReadViewCallWindow>.Ok(Option<HostReadViewCallWindow>.None)
            case Some(value) => Result<?HostReadViewCallWindow>.Ok(Some(HostReadViewCallWindow(this, context, prepared,
                namespace, tool, generation, configuration.digest, value))) }
    }
    func captureReadonlyReadViewTarget(catalog: ToolCatalog, context: ToolInvocationContext,
        name: String): Result<HostReadOnlyExecReadView> {
        let namespace = namespaceForQualifiedTool(name)
        let contribution = contributionForQualifiedTool(name)
        let generation = instanceGeneration(namespace)
        let descriptor = match (servicePackageData81(namespace, generation)) { case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        let profile = match (toolExecutionProfile(namespace, contribution, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        if (descriptor.entryKind != PluginEntryKind.NativeExecutable || !descriptor.requestedCapabilities.contains("process.readview") ||
            descriptor.requestedCapabilities.any({cap => cap != "process.readview" && cap != "workspace.read"}) ||
            profile != PluginToolExecutionProfile.Brokered) {
            return hostPluginResourceError("extension.exec_target_family", "readonly exec requires an actual native brokered read-view publication") }
        let configuration = match (loadHostPluginHttpConfiguration(settingsRoot, namespace, descriptor.contentDigest)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        if (!configuration.ordinaryReadTools.contains(contribution)) {
            return hostPluginResourceError("extension.exec_grant_missing", "actual operator has not granted this ordinary read-view contribution") }
        match (configuration.stillCurrent()) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
        let version = match (instanceExecutorVersion(namespace, generation)) { case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        let schema = match (currentToolSchemaDigest(namespace, contribution, generation)) { case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        let published = match (catalog.publishedDescriptor(name, threadId: Some(ThreadId(context.sessionId.value)))) {
            case None => return hostPluginResourceError("extension.exec_target_missing", "readonly exec target is not published to the actual Thread"); case Some(value) => value }
        if (published.implementationVersion != version || published.implementationFingerprint != namespace + ":" + descriptor.contentDigest ||
            published.schemaDigest != schema || published.capability.kind != CapabilityKind.ExtensionInvoke || published.capability.resource != name ||
            published.controlOnly || published.hostServiceOnly) {
            return hostPluginResourceError("extension.exec_target_changed", "readonly exec target differs from actual ready package, schema and generation") }
        Result.Ok(HostReadOnlyExecReadView(this, namespace, contribution, generation, descriptor.contentDigest, configuration.digest))
    }
    public func readViewInput(prepared: PreparedToolInvocation, namespace: String, tool: String,
        generation: UInt64): Result<AgentValue> {
        hostValidatePluginReadViewParent(this, settingsRoot, prepared.operationPlan, namespace, tool, generation)
    }
    func validateFrozenReadViewPlan(plan: NormalizedOperationPlan, namespace: String, tool: String,
        generation: UInt64): Result<Unit> {
        if (isFrozenReadonlyDelegationParentPlan(plan)) {
            let descriptor = match (servicePackageData81(namespace, generation)) {
                case Result.Ok(value) => value; case Result.Err(error) => return Result.Err(error)
            }
            let configuration = match (loadHostPluginHttpConfiguration(settingsRoot, namespace, descriptor.contentDigest)) {
                case Result.Ok(value) => value; case Result.Err(error) => return Result.Err(error)
            }
            match (plan.canonicalArguments.field("host_plan")) {
                case Some(hostPlan) =>
                    if (httpIntentText(hostPlan, "plugin") != namespace ||
                        httpIntentText(hostPlan, "contribution") != tool ||
                        httpIntentText(hostPlan, "generation") != generation.toString() ||
                        httpIntentText(hostPlan, "package_digest") != descriptor.contentDigest ||
                        httpIntentText(hostPlan, "configuration_digest") != configuration.digest) {
                        return hostPluginResourceError("tool.approval_context_changed",
                            "readonly delegation configuration or generation changed while approval was pending")
                    }
                    let selectedPayload = match (configuration.toolPayloadLimits(tool)) { case Some(v) => v.value(); case None => nullValue() }
                    match (hostPlan.field("tool_payload_limits")) {
                        case Some(frozenPayload) =>
                            if (canonicalAgentValue(frozenPayload) != canonicalAgentValue(selectedPayload)) {
                                return hostPluginResourceError("tool.approval_context_changed",
                                    "readonly delegation payload profile changed while approval was pending")
                            }
                        case None => ()
                    }
                case None => ()
            }
            match (configuration.stillCurrent()) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
            return Result.Ok(())
        }
        if (!FrozenPluginPlanRule.ReadViewParent.matches(plan)) { return Result.Ok(()) }
        match (hostCheckCurrentReadViewParent(this, settingsRoot, namespace, tool, generation, { rule => rule.matches(plan) })) {
            case Result.Err(error) => return Result.Err(error)
            case Result.Ok(_) => ()
        }
        match (plan.canonicalArguments.field("host_plan")) {
            case Some(hostPlan) => match (hostPlan.field("intents")) {
                case Some(intents) where intents.unifiedKind == ValueKind.List =>
                    for (intent in intents.items) {
                        match (intent.field("resources")) {
                            case Some(resources) where resources.unifiedKind == ValueKind.List =>
                                for (item in resources.items) {
                                    let kind = httpIntentText(item, "kind")
                                    let source = httpIntentText(item, "source")
                                    let witness = httpIntentText(item, "witness")
                                    if (kind != "reference" && source != "" && witness != "") {
                                        match (hostReadResourceWitness(source)) {
                                            case Result.Ok(current) =>
                                                if (current != witness) {
                                                    return hostPluginResourceError("read_view.resource_changed",
                                                        "read resource identity changed while approval was pending")
                                                }
                                            case Result.Err(error) => return Result.Err(error)
                                        }
                                    }
                                }
                            case _ => ()
                        }
                    }
                case _ => ()
            }
            case None => ()
        }
        Result.Ok(())
    }

    func checkReadViewInput(prepared: PreparedToolInvocation, namespace: String, tool: String,
        generation: UInt64): Result<Unit> {
        match (hostCheckCurrentReadViewParent(this, settingsRoot, namespace, tool, generation,
            { rule => prepared.matchesFrozenPlan(rule) })) {
            case Result.Err(error) => Result.Err(error)
            case Result.Ok(_) => Result.Ok(())
        }
    }
    public func mount(record: ProductPluginRecord,
        startup!: ?PluginRegistryStartupTransaction = None): Result<Array<JavaScriptToolDescriptor>> {
        // Registry locking/reload is outside the Host lock. The same object is
        // shared with management; the captured pin never calls back into it.
        let registry = synchronized(lock) { installedRegistry }
        let actualRegistry = match (registry) { case Some(value) => value; case None =>
            return hostPluginResourceError("plugin.registry_owner_missing", "activation requires the actual installed registry") }
        let pin = match (actualRegistry.captureExecutionPin(record, startup: startup)) {
            case PluginRegistryResult.Err(error) => return hostRegistryOwnedError81(error)
            case PluginRegistryResult.Ok(value) => value
        }
        var retained = false
        try {
            let actual = match (pin.capturedRecord()) {
                case PluginRegistryResult.Err(error) => return hostRegistryOwnedError81(error)
                case PluginRegistryResult.Ok(value) => value
            }
            let result = try { mountCaptured(actual, pin) } finally { actual.close() }
            match (result) { case Result.Ok(_) => retained = true; case Result.Err(_) => () }
            result
        } finally { if (!retained) { pin.close() } }
    }
    private func mountCaptured(record: ProductPluginRecord, pin: PluginRegistryExecutionPin): Result<Array<JavaScriptToolDescriptor>> {
        if (!cleanupCapacityAvailable()) {
            return hostPluginResourceError("plugin.cleanup_capacity", "failed native worker cleanup still occupies host capacity")
        }
        let owner = match (hostRegistryMountDescriptorCopy159(record.descriptor)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        let result = try { mountDescriptorFrame159(record, pin, owner) }
        catch (error: Exception) { owner.retainLegacy159(); owner.returnedMountFrame159(); throw error }
        match (result) {
            case Result.Ok(_) => () // Ownership transferred to HostJavaScriptPluginGeneration until closeHosts().
            case Result.Err(_) => owner.returnedMountFrame159()
        }
        result
    }
    private func mountDescriptorFrame159(record: ProductPluginRecord, pin: PluginRegistryExecutionPin,
        owner: HostRegistryMountDescriptor159): Result<Array<JavaScriptToolDescriptor>> {
        let descriptor = owner.mountDescriptor159()
        let dependencies = match (captureComponentDependencies(descriptor)) {
            // This original branch constructs a dynamic dependency diagnostic.
            // Its raw error has no consumer retirement contract yet.
            case Result.Err(error) => owner.retainLegacy159(); return Result.Err(error)
            case Result.Ok(value) => value
        }
        if (descriptor.ecosystem != PluginEcosystem.Pi &&
            !(descriptor.ecosystem == PluginEcosystem.Axyndra &&
                descriptor.entryKind == PluginEntryKind.NativeExecutable)) {
            return Result.Err(AgentError(
                AgentErrorKind.Configuration,
                "plugin.ecosystem_unsupported",
                "plugin activation requires a supported process protocol or Pi adapter"
            ))
        }
        if (descriptor.entrypoint.trimAscii() == "") {
            return Result.Err(AgentError(
                AgentErrorKind.Configuration,
                "plugin.entrypoint_missing",
                "JavaScript plugin activation requires an entrypoint"
            ))
        }
        for (capability in descriptor.requestedCapabilities) {
            if (capability != "workspace.read" && capability != "workspace.write" &&
                !((capability == "network.http" || capability == "process.channel" || capability == "process.readview" || capability == "tool.readonly" || capability == "document.store") && descriptor.entryKind == PluginEntryKind.NativeExecutable)) {
                return Result.Err(AgentError(
                    AgentErrorKind.PermissionDenied,
                    "plugin.capability_unsupported",
                    "process host supports workspace access; HTTP requests additionally require the native preparation protocol"
                ))
            }
        }
        // A process-local sequence is not an executor identity: it repeats after
        // restart. Mint fresh host entropy for every successful mount and never
        // derive it from package input or a plugin-provided generation.
        let instanceIdentity = match (hostNewPluginInstanceIdentity()) {
            case Result.Ok(value) => value
            case Result.Err(error) => return Result.Err(error)
        }
        // Ownership of `owner` transfers to HostJavaScriptPluginGeneration on
        // successful mount and is released in closeHosts() (or immediately on
        // error return in mountCaptured).
        let firstBootstrap = hostStartRegistryJavaScriptHost159(descriptor, 1u64, launcher, pin)
        let bootstrapAttempt = match (firstBootstrap) {
            case JavaScriptHostResult.Err(error) =>
                if (error.code == "plugin.runtime_copy_capacity" && error.cleanupHost.isNone() &&
                    reclaimIdleNativeWorkers159() > 0) {
                    hostStartRegistryJavaScriptHost159(descriptor, 1u64, launcher, pin)
                } else { firstBootstrap }
            case JavaScriptHostResult.Ok(_) => firstBootstrap
        }
        let bootstrap = match (bootstrapAttempt) {
            case JavaScriptHostResult.Ok(value) => value
            case JavaScriptHostResult.Err(error) =>
                retainCleanupError(error)
                return Result.Err(hostJavascriptPluginAgentError(error))
        }
        let tools = bootstrap.tools
        let commands = bootstrap.commands
        let views = bootstrap.views
        let hooks = bootstrap.hooks
        let services = bootstrap.services
        let modelProviders = bootstrap.modelProviders
        let contextProviders = bootstrap.contextProviders
        let resourceProviders = bootstrap.resourceProviders
        let policyProviders = bootstrap.policyProviders
        bootstrap.close()
        retainCleanupOwner(bootstrap)
        lock.lock()
        try {
            if (closed) {
                return Result.Err(AgentError(
                    AgentErrorKind.Configuration,
                    "plugin.host_closed",
                    "JavaScript plugin host is closed"
                ))
            }
            if (findLocked(descriptor.namespace).isSome()) {
                return Result.Err(AgentError(
                    AgentErrorKind.Conflict,
                    "plugin.already_active",
                    "the plugin already has an active JavaScript generation"
                ))
            }
            for (dependency in dependencies) {
                let current = findLocked(dependency.extensionId)
                if (dependency.isClosing() || current.isNone() ||
                    !refEq(current.getOrThrow(), dependency)) {
                    return hostPluginResourceError("plugin.component_dependency_changed", "dependency changed while the candidate instance initialized")
                }
            }
            match (pin.current()) { case PluginImportResult.Err(error) => return hostRegistryFenceError90(descriptor, error); case PluginImportResult.Ok(_) => () }
            generations.add(HostJavaScriptPluginGeneration(
                descriptor, pin, installedRegistry.getOrThrow(), tools, commands, views, hooks, 2u64, nextInstanceGeneration, instanceIdentity, services: services, modelProviders: modelProviders, contextProviders: contextProviders, resourceProviders: resourceProviders, policyProviders: policyProviders, mountDescriptorOwner159: Some(owner)
            ))
            nextInstanceGeneration += 1u64
            Result.Ok(tools)
        } finally {
            lock.unlock()
        }
    }

    public func currentToolSchemaDigest(namespace: String, contribution: String,
        expectedGeneration: UInt64): Result<String> {
        lock.lock()
        try {
            match (findLocked(namespace)) {
                case Some(current) =>
                    if (expectedGeneration == 0u64 || current.instanceGeneration != expectedGeneration || current.isClosing()) {
                        return hostPluginResourceError("plugin.instance_stale", "actual ready Tool generation is no longer current")
                    }
                    for (tool in current.tools where tool.name == contribution) {
                        let schema = match (decodeAgentValue(tool.inputSchemaJson, maxBytes: JAVASCRIPT_EXTENSION_MAX_FRAME_BYTES)) {
                            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
                        return Result.Ok(modelPolicySha256Text(canonicalAgentValue(schema)))
                    }
                case None => ()
            }
            hostPluginResourceError("plugin.tool_contribution_missing", "actual ready Tool contribution is absent")
        } finally { lock.unlock() }
    }

    public func toolNames(extensionId: String): Array<String> {
        lock.lock()
        try {
            match (findLocked(extensionId.trimAscii())) {
                case Some(value) => value.toolNames()
                case None => []
            }
        } finally {
            lock.unlock()
        }
    }
    // Frozen executors and command routes bind the mounted instance, not just
    // its package name. Reinstalling identical bytes still creates a new scope.
    public func instanceGeneration(extensionId: String): UInt64 {
        lock.lock()
        try {
            match (findLocked(extensionId)) {
                case Some(value) => value.instanceGeneration
                case None => 0u64
            }
        } finally { lock.unlock() }
    }

    public func instanceGeneration(descriptor: OwnedPluginPackageDescriptor): UInt64 {
        lock.lock()
        try {
            for (current in generations) {
                if (descriptor.textEquals(PluginDescriptorText.Namespace, current.extensionId)) { return current.instanceGeneration }
            }
            0u64
        } finally { lock.unlock() }
    }
    public func instanceExecutorVersion(extensionId: String, expectedGeneration: UInt64): Result<String> {
        lock.lock()
        try {
            match (findLocked(extensionId)) {
                case Some(value) =>
                    if (expectedGeneration != 0u64 &&
                        value.instanceGeneration == expectedGeneration && !value.isClosing()) {
                        return Result.Ok("native-adapter-v1:" + value.descriptor.version + ":" + value.instanceIdentity)
                    }
                case None => ()
            }
            hostPluginResourceError("plugin.instance_stale", "plugin executor instance is no longer active")
        } finally { lock.unlock() }
    }

    // Same installed generation registry; querying content creates no new
    // catalog, Tool route, Run, Operation or permission grant.
    public func contentProviderBinding(namespace: String, contribution: String,
        resource: Bool): Result<HostPluginContentBinding> {
        let generation = match (find(namespace)) {
            case Some(value) => value
            case None => return hostPluginResourceError("context.provider_missing", "content provider package is not active")
        }
        if (generation.isClosing()) { return hostPluginResourceError("context.provider_revoked", "content provider was revoked") }
        let packageMatches = match (registryPackageMatches81(generation.descriptor.root, namespace: Some(namespace),
            digest: Some(generation.descriptor.contentDigest))) {
            case Result.Err(_) => return hostPluginResourceError("context.provider_changed", "content package can no longer be verified")
            case Result.Ok(value) => value }
        if (!packageMatches) {
            return hostPluginResourceError("context.provider_changed", "content package bytes differ from the enabled snapshot")
        }
        let providers = if (resource) { generation.resourceProviders } else { generation.contextProviders }
        for (item in providers where item.name == contribution) {
            return Result.Ok(HostPluginContentBinding(generation.descriptor.namespace, generation.descriptor.contentDigest,
                generation.descriptor.version, generation.instanceGeneration, contribution, resource))
        }
        hostPluginResourceError("context.provider_missing", "the installed package has no exact typed content contribution")
    }

    // A pure policy is selected from the same immutable installed generation.
    // It has no Tool, Run, service, state-write or model-dispatch authority.
    public func policyProviderBinding(namespace: String, contribution: String): Result<HostPluginPolicyBinding> {
        let diagnosticStarted = MonoTime.now()
        try {
        let generation = match (find(namespace)) {
            case Some(value) => value
            case None => return hostPluginResourceError("policy.provider_missing", "policy provider package is not active") }
        match (generation.closingCause()) {
            case None => ()
            case Some(code) =>
                if (code == "plugin.registry_metadata_capacity") {
                    return hostPluginResourceError("policy.query_limit",
                        "policy package cannot be inspected within the original aggregate")
                }
                return hostPluginResourceError("policy.provider_revoked", "policy provider was revoked")
        }
        let packageMatches = match (registryPackageMatches81(generation.descriptor.root, namespace: Some(namespace),
            digest: Some(generation.descriptor.contentDigest))) {
            case Result.Err(error) =>
                // Registry inspection needs the same shared metadata bank as the
                // caller's own bounded query. When the bank is exhausted the
                // inspection fails with the capacity code, which is a bounded
                // resource limit, not evidence that the installed package
                // changed. Preserve that fact so a caller under pressure still
                // observes the limit it actually hit; every other inspection
                // failure keeps the existing changed-package classification.
                if (error.code == "plugin.registry_metadata_capacity") {
                    return hostPluginResourceError("policy.query_limit", "policy package cannot be inspected within the original aggregate")
                }
                return hostPluginResourceError("policy.provider_changed", "policy package cannot be verified")
            case Result.Ok(value) => value }
        if (!packageMatches) {
            return hostPluginResourceError("policy.provider_changed", "policy package differs from the installed snapshot") }
        for (item in generation.policyProviders where item.name == contribution) {
            return Result.Ok(HostPluginPolicyBinding(namespace, contribution, generation.descriptor.contentDigest, generation.instanceGeneration)) }
        hostPluginResourceError("policy.provider_missing", "installed package has no exact pure policy contribution")
        } finally { hostCompactionDiagnosticRecord("binding", diagnosticStarted) }
    }
    public func viewBinding(namespace: String, contribution: String): Result<HostPluginViewBinding> {
        let generation = match (find(namespace)) {
            case Some(value) => value
            case None => return hostPluginResourceError("view.missing", "View package is not active")
        }
        match (generation.closingCause()) {
            case None => ()
            case Some(code) =>
                return hostPluginResourceError(
                    if (code == "plugin.registry_metadata_capacity") { "view.query_limit" } else { "view.revoked" },
                    "View package is no longer available")
        }
        let unchanged = match (registryPackageMatches81(generation.descriptor.root, namespace: Some(namespace),
            digest: Some(generation.descriptor.contentDigest))) {
            case Result.Err(error) =>
                return hostPluginResourceError(
                    if (error.code == "plugin.registry_metadata_capacity") { "view.query_limit" } else { "view.changed" },
                    "View package cannot be verified")
            case Result.Ok(value) => value
        }
        if (!unchanged) { return hostPluginResourceError("view.changed", "View package differs from its installed snapshot") }
        for (item in generation.views where item.name == contribution) {
            return Result.Ok(HostPluginViewBinding(namespace, contribution,
                generation.descriptor.contentDigest, generation.instanceGeneration))
        }
        hostPluginResourceError("view.missing", "package has no exact View contribution")
    }


    // Synchronous data consumption only; this fence grants no Source,
    // capability, operation or cut. The action may enter the canonical DB,
    // but must not reenter this Host, launch a worker or await another task.
    // Unmount uses the same mutex; Registry mutation uses the held SH fence.
    public func withCurrentPolicyData(namespace: String, contribution: String,
        expectedGeneration: UInt64, packageDigest: String, action: () -> Result<Unit>): Result<Unit> {
        let checked = match (policyProviderBinding(namespace, contribution)) {
            case Result.Err(error) => return Result<Unit>.Err(error); case Result.Ok(value) => value }
        if (checked.generation != expectedGeneration || checked.digest != packageDigest) {
            return hostPluginResourceError<Unit>("policy.provider_changed", "policy package differs from its current data loan") }
        lock.lock()
        try {
            if (closed || expectedGeneration == 0u64) {
                return hostPluginResourceError<Unit>("policy.provider_revoked", "policy data owner is closed") }
            for (current in generations where current.extensionId == namespace) {
                var selected = false
                for (item in current.policyProviders where item.name == contribution) { selected = true }
                if (current.instanceGeneration != expectedGeneration || current.isClosing() ||
                    current.descriptor.contentDigest != packageDigest || !selected) {
                    return hostPluginResourceError<Unit>("policy.provider_changed", "actual policy generation differs from its data loan") }
                let fence = match (current.enterRegistryEffect()) {
                    case Result.Err(error) => return Result<Unit>.Err(error); case Result.Ok(value) => value }
                try { return action() } finally { fence.close() }
            }
            hostPluginResourceError<Unit>("policy.provider_revoked", "policy data package is no longer mounted")
        } finally { lock.unlock() }
    }

    // Same installed generation registry, no model-specific mutable catalog.
    public func modelProviderDeclaration(namespace: String, expectedGeneration: UInt64,
        contribution: String): Result<PluginModelProviderDescriptor> {
        let generation = match (find(namespace)) {
            case Some(value) => value
            case None => return hostPluginResourceError("model.provider_plugin_missing", "ModelProvider package is not enabled")
        }
        if (expectedGeneration == 0u64 || generation.instanceGeneration != expectedGeneration || generation.isClosing()) {
            return hostPluginResourceError("model.provider_instance_stale", "ModelProvider instance was replaced or revoked")
        }
        for (item in generation.modelProviders where item.name == contribution) { return Result.Ok(item) }
        hostPluginResourceError("model.provider_contribution_missing", "installed package has no exact ModelProvider contribution")
    }

    func servicePackageData81(extensionId: String, expectedGeneration: UInt64): Result<PluginPackageDescriptor> {
        let generation = match (find(extensionId)) {
            case Some(value) => value
            case None => return hostPluginResourceError("plugin.not_active", "plugin service instance is no longer active")
        }
        if (expectedGeneration == 0u64 || generation.instanceGeneration != expectedGeneration || generation.isClosing()) {
            return hostPluginResourceError("plugin.instance_stale", "plugin service instance was replaced or revoked")
        }
        Result.Ok(generation.descriptor)
    }

    public func servicePackage(extensionId: String, expectedGeneration: UInt64): Result<OwnedPluginPackageDescriptor> {
        let generation = match (find(extensionId)) {
            case Some(value) => value
            case None => return hostPluginResourceError("plugin.not_active", "plugin service instance is no longer active")
        }
        if (expectedGeneration == 0u64 || generation.instanceGeneration != expectedGeneration || generation.isClosing()) {
            return hostPluginResourceError("plugin.instance_stale", "plugin service instance was replaced or revoked")
        }
        generation.ownedDescriptor81()
    }

    public func registryPackageMatches81(root: String, namespace!: ?String = None, version!: ?String = None,
        digest!: ?String = None, entrypoint!: ?String = None): Result<Bool> {
        let registry = synchronized(lock) { installedRegistry }
        match (registry) {
            case None => hostPluginResourceError("plugin.registry_owner_missing", "package inspection requires the actual installed registry")
            case Some(value) => hostRegistryPackageMatches81(value, root, namespace: namespace, version: version,
                digest: digest, entrypoint: entrypoint)
        }
    }

    // This fence proves installed-state freshness only. Actual source, intent,
    // Run, Operation and capability checks remain at each caller.
    func enterRegistryEffect(namespace: String, expectedGeneration: UInt64): Result<PluginRegistryExecutionFence> {
        lock.lock(); try {
            let current = match (findLocked(namespace)) { case Some(value) => value; case None =>
                return hostPluginResourceError("plugin.instance_stale", "plugin instance is not mounted") }
            if (closed || expectedGeneration == 0u64 || current.instanceGeneration != expectedGeneration) {
                return hostPluginResourceError("plugin.instance_stale", "plugin instance was replaced or closed")
            }
            current.enterRegistryEffect()
        } finally { lock.unlock() }
    }

    // Only package-private host code can enter this gate. Unmount/beginClose
    // uses this same mutex. Callback may acquire the canonical database, but
    // must not reenter this host or the Runtime lock.
    public func commitDocumentEffect(namespace: String, expectedGeneration: UInt64,
        packageDigest: String, commit: () -> Result<Unit>): Result<Unit> {
        lock.lock()
        try {
            if (closed || expectedGeneration == 0u64) {
                return hostPluginResourceError("plugin.document_owner_stale", "document invocation owner is closed") }
            for (current in generations where current.extensionId == namespace) {
                if (current.instanceGeneration != expectedGeneration || current.isClosing() ||
                    current.descriptor.contentDigest != packageDigest ||
                    !current.descriptor.requestedCapabilities.contains("document.store")) {
                    return hostPluginResourceError("plugin.document_owner_stale", "document invocation package was replaced or revoked") }
                let fence = match (current.enterRegistryEffect()) { case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
                try { return commit() } finally { fence.close() }
            }
            hostPluginResourceError("plugin.document_owner_stale", "document invocation package is no longer mounted")
        } finally { lock.unlock() }
    }

    public func documentJournalStorageConfiguration(namespace:String,packageDigest:String):Result<HostPluginDocumentJournalStorageConfiguration>{
        loadHostPluginDocumentJournalStorageConfiguration(settingsRoot,namespace,packageDigest)
    }
    public func documentJournalReadConfiguration(namespace:String,packageDigest:String,provider:String,
        contribution:String,contextRead:Bool):Result<HostPluginDocumentJournalReadConfiguration>{
        loadHostPluginDocumentJournalReadConfiguration(settingsRoot,namespace,packageDigest,provider,contribution,contextRead)
    }
    public func livePolicyConfiguration(namespace:String,packageDigest:String,contribution:String):Result<?HostPluginLivePolicyConfiguration>{
        loadHostPluginLivePolicyConfiguration(settingsRoot,namespace,packageDigest,contribution)
    }
    public func documentContextWindowConfiguration(namespace:String,packageDigest:String,provider:String):Result<HostPluginDocumentContextWindowConfiguration>{
        loadHostPluginDocumentContextWindowConfiguration(settingsRoot,namespace,packageDigest,provider)
    }
    public func documentContextConfiguration(namespace:String,packageDigest:String,provider:String):Result<HostPluginDocumentContextConfiguration>{
        loadHostPluginDocumentContextConfiguration(settingsRoot,namespace,packageDigest,provider)
    }
    func primitiveConfiguration111(namespace: String, localTool: String,
        generation: UInt64): Result<?HostPrimitiveConfiguration111> {
        match (primitiveConfigurationOwned191(namespace, localTool, generation)) {
            case Result.Err(error) => return Result.Err(error)
            case Result.Ok(None) => return Result<?HostPrimitiveConfiguration111>.Ok(None<HostPrimitiveConfiguration111>)
            case Result.Ok(Some(selected)) =>
                // Only an actual Raw consumer keeps the backing. Return the private
                // view after the complete export helper has registered that debt.
                let raw = selected.exportCompatibilityHeld191()
                selected.returnOwnedPrimitive191()
                return Result.Ok(Some(raw))
        }
    }
    func primitiveConfigurationOwned191(namespace: String, localTool: String,
        generation: UInt64): Result<?HostOwnedPrimitiveConfiguration191> {
        let (kind, selected) = match (loadPrimitiveSelection191(namespace, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        match (selected) {
            case Some(value) =>
                let accepted = if (value.permits(localTool)) { validatePrimitiveProfile191(namespace, localTool, generation, kind)
                    } else { Result<Bool>.Ok(false) }
                match (accepted) {
                    case Result.Ok(true) => return Result.Ok(Some(value))
                    case Result.Ok(false) => value.returnOwnedPrimitive191()
                    case Result.Err(error) => value.returnOwnedPrimitive191(); return Result.Err(error)
                }
            case None => () }
        Result<?HostOwnedPrimitiveConfiguration191>.Ok(None<HostOwnedPrimitiveConfiguration191>)
    }
    private func loadPrimitiveSelection191(namespace: String, generation: UInt64): Result<(PluginEntryKind, ?HostOwnedPrimitiveConfiguration191)> {
        let descriptor = match (servicePackageData81(namespace, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        let selected = match (primitiveConfigurations111.loadOwned191(this, settingsRoot, namespace, descriptor.contentDigest, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        Result.Ok((descriptor.entryKind, selected))
    }
    func validateMountedPrimitiveDigest191(namespace: String, localTool: String, generation: UInt64, expectedDigest: String): Result<Unit> {
        let selected = match (primitiveConfigurationOwned191(namespace, localTool, generation)) {
            case Result.Err(error) => return Result.Err(error)
            case Result.Ok(Some(value)) => value
            case Result.Ok(None) => return hostPluginResourceError("plugin.primitive_selection_changed",
                "complete operator primitive selection changed before handoff")
        }
        try {
            match (selected.validateCurrent()) {
                case Result.Err(error) => return Result.Err(error)
                case Result.Ok(_) => ()
            }
            if (selected.configurationDigest() != expectedDigest) {
                return hostPluginResourceError("plugin.primitive_selection_changed",
                    "complete operator primitive selection changed before handoff")
            }
            Result.Ok(())
        } finally {
            selected.returnOwnedPrimitive191()
        }
    }
    func checkPreparedPrimitiveService(namespace: String, generation: UInt64, prepared: PreparedToolInvocation, service: String): Result<Bool> {
        let (kind, selected) = match (loadPrimitiveSelection191(namespace, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        match (selected) {
            case None => Result<Bool>.Ok(false)
            case Some(view) =>
                try { view.checkPreparedService(this, kind, namespace, generation, prepared, service) }
                finally { view.returnOwnedPrimitive191() }
        }
    }
    func validatePrimitiveProfile191(namespace: String, localTool: String, generation: UInt64, kind: PluginEntryKind): Result<Bool> {
        let profile = match (toolExecutionProfile(namespace, localTool, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(actual) => actual }
        if (kind != PluginEntryKind.NativeExecutable || profile != PluginToolExecutionProfile.Brokered) {
            return hostPluginResourceError("child.profile_invalid", "primitive selection requires an actual Native brokered Tool") }
        Result<Bool>.Ok(true)
    }
    private func primitiveSelected191(namespace: String, localTool: String, generation: UInt64): Result<Bool> {
        let selected = match (primitiveConfigurationOwned191(namespace, localTool, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        let result = primitiveSelectedFrame191(selected)
        match (selected) { case Some(value) => value.returnOwnedPrimitive191(); case None => () }
        Result<Bool>.Ok(result)
    }
    private func primitiveSelectedFrame191(selected: ?HostOwnedPrimitiveConfiguration191): Bool { selected.isSome() }
    // Readonly numeric observation of this Host's actual linked DATA cells.
    // It cannot fabricate a Source, response, physical ACK or retirement.
    public func canonicalProjectionPublicTextDebtCount193(): Int64 {
        // Read-only diagnostics: this grants no retirement, Source or permit.
        canonicalProjectionConfigurations173.publicTextDebtCount186()
    }
    public func canonicalProjectionExecutionCellCount173(): Int64 {
        canonicalProjectionConfigurations173.retainedExecutionCellCount173()
    }
    func canonicalProjectionConfiguration173(namespace: String, localTool: String,
        generation: UInt64): Result<?HostCanonicalProjectionSelection173> {
        let descriptor = match (servicePackageData81(namespace, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        let profile = match (toolExecutionProfile(namespace, localTool, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        if (descriptor.entryKind != PluginEntryKind.NativeExecutable || profile != PluginToolExecutionProfile.DataOnly) {
            return hostPluginResourceError("plugin.canonical_projection_profile_invalid", "canonical-data projection requires its actual Native data-only contribution") }
        canonicalProjectionConfigurations173.load(this, settingsRoot, namespace, descriptor.contentDigest, localTool, generation)
    }
    func canonicalProjectionConfigurationOwned186(namespace: String, localTool: String,
        generation: UInt64): Result<?HostOwnedCanonicalProjectionSelection186> {
        let descriptor = match (servicePackageData81(namespace, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        let profile = match (toolExecutionProfile(namespace, localTool, generation)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        if (descriptor.entryKind != PluginEntryKind.NativeExecutable || profile != PluginToolExecutionProfile.DataOnly) {
            return hostPluginResourceError("plugin.canonical_projection_profile_invalid", "canonical-data projection requires its actual Native data-only contribution") }
        canonicalProjectionConfigurations173.loadOwned186(this, settingsRoot, namespace, descriptor.contentDigest, localTool, generation)
    }
    public func documentConfiguration(namespace: String, packageDigest: String): Result<HostPluginDocumentConfiguration> {
        let selected=match(loadHostPluginDocumentConfiguration(settingsRoot,namespace,packageDigest)){
            case Result.Err(error)=>return Result.Err(error);case Result.Ok(value)=>value}
        match(configureDocumentBackends(selected)){case Result.Err(error)=>return Result.Err(error);case Result.Ok(_)=>()}
        Result.Ok(selected)
    }

    public func observeServiceRevocation(
        extensionId: String, expectedGeneration: UInt64, callback: () -> Unit
    ): Result<process.CancellationRegistration> {
        let generation = match (find(extensionId)) {
            case Some(value) => value
            case None => return hostPluginResourceError("plugin.not_active", "plugin service instance is no longer active")
        }
        if (expectedGeneration == 0u64 || generation.instanceGeneration != expectedGeneration) {
            return hostPluginResourceError("plugin.instance_stale", "plugin service instance was replaced")
        }
        generation.observeRevocation(callback)
    }

    // Paired with the actual Returning159 cancellation implementation. This
    // sibling preserves the original mounted generation lookup/current test.
    public func observeServiceRevocationReturning180(extensionId:String,
        expectedGeneration:UInt64,callback:()->Unit):Result<process.CancellationRegistration>{
        let generation=match(find(extensionId)){case Some(value)=>value;case None=>
            return hostPluginResourceError("plugin.not_active","plugin service instance is no longer active")}
        if(expectedGeneration==0u64 || generation.instanceGeneration!=expectedGeneration){
            return hostPluginResourceError("plugin.instance_stale","plugin service instance was replaced")}
        generation.observeRevocationReturning180(callback)
    }

    public func serviceInstanceIdentity(extensionId: String, expectedGeneration: UInt64): Result<String> {
        match (find(extensionId)) {
            case Some(value) =>
                if (expectedGeneration > 0u64 && value.instanceGeneration == expectedGeneration && !value.isClosing()) {
                    return Result.Ok(value.instanceIdentity)
                }
            case None => ()
        }
        hostPluginResourceError("plugin.instance_stale", "service instance is no longer mounted")
    }

    // Trusted composition only: creates the powerless package adapter, not the
    // configured backend. Selection/grant data never attests an Operation or
    // authorizes broker I/O. The lifecycle manager owns admission and quotas.
    public func pinServiceEndpoint(grant: HostNativeServiceEndpointGrant, targetContext: ToolInvocationContext, maintenanceThread: ThreadId,
        route: String, expectedGeneration: UInt64,
        startupContext!: ?ToolInvocationContext = None,
        leaseCancellation!: ?CancellationToken = None): HostServiceEndpointSelection {
        if (targetContext.cancellation.isCancelled()) {
            return hostServiceSelectionError("extension.cancelled", "endpoint selection was cancelled before spawn")
        }
        let plan = grant.endpointBinding()
        let namespace = hostLifecycleText(plan, "namespace")
        let generation = match (find(namespace)) {
            case Some(value) => value
            case None => return hostServiceSelectionError("plugin.instance_stale", "service instance is no longer mounted")
        }
        if (expectedGeneration == 0u64 || generation.instanceGeneration != expectedGeneration || generation.isClosing() ||
            generation.descriptor.entryKind != PluginEntryKind.NativeExecutable ||
            generation.descriptor.contentDigest != hostLifecycleText(plan, "package_digest") ||
            generation.instanceIdentity != grant.endpointInstanceIdentity() || maintenanceThread.value == grant.endpointTargetThread().value ||
            targetContext.sessionId.value != grant.endpointTargetThread().value ||
            targetContext.workspaceRoot != hostLifecycleText(plan, "workspace_root") ||
            hostPluginInvocationAuthorityScope(targetContext) != hostLifecycleText(plan, "permission_domain") ||
            !hostJavascriptPluginLimitsFitHost(targetContext.budget.budget().processLimits) ||
            maintenanceThread.value.size > 256 || grant.endpointTargetThread().value.size > 256 ||
            maintenanceThread.value.contains("\u{0}")) {
            return hostServiceSelectionError("plugin.service_binding_invalid", "service endpoint requires an exact native instance and distinct host Threads")
        }
        var declared = false
        for (service in generation.services where service.name == route) { declared = true }
        if (!declared) { return hostServiceSelectionError("extension.service_not_registered", "service route is not declared by this instance") }
        match (grant.stillCurrent()) { case Result.Err(error) => return HostServiceEndpointSelection.Rejected(error); case Result.Ok(_) => () }
        let nonce = match (hostNewPluginInstanceIdentity()) {
            case Result.Ok(value) => value
            case Result.Err(error) => return HostServiceEndpointSelection.Rejected(error)
        }
        // Package verification belongs to the real startup/lease window. The
        // much shorter endpoint handshake begins only after that verification.
        let now = agentUtcMillis()
        var launchDeadline = now + hostLifecycleInt(plan, "lifetime_ms", 3600000)
        for (deadline in [targetContext.cancellation.deadlineMillis, ledgerDeadlineMillis(targetContext.budget)] where deadline > 0) {
            launchDeadline = min(launchDeadline, deadline)
        }
        match (startupContext) {
            case Some(context) =>
                for (deadline in [context.cancellation.deadlineMillis, ledgerDeadlineMillis(context.budget)] where deadline > 0) {
                    launchDeadline = min(launchDeadline, deadline)
                }
            case None => ()
        }
        if (launchDeadline <= now) { return hostServiceSelectionError("extension.cancelled", "parent deadline expired before endpoint spawn") }
        let launchCancellation = process.CancellationSource(deadlineMillis: launchDeadline)
        let registrations = ArrayList<CancellationRegistration>()
        registrations.add(targetContext.cancellation.onCancel({ _ => let _ = launchCancellation.cancel() }))
        match (startupContext) {
            case Some(context) => registrations.add(context.cancellation.onCancel({ _ => let _ = launchCancellation.cancel() }))
            case None => ()
        }
        match (leaseCancellation) {
            case Some(token) => registrations.add(token.onCancel({ _ => let _ = launchCancellation.cancel() }))
            case None => ()
        }
        let started = try {
            let serviceLimits = serviceProtocolLimits(grant.endpointBinding()).value().getOrThrow()
            let servicePayload = servicePayloadLimits(grant.endpointBinding()).value().getOrThrow()
            let firstPin = generation.pinServiceHost("pinned-service:" + nonce, launcher, launchCancellation.token,
                serviceLimits, servicePayload)
            match (firstPin) {
                case JavaScriptHostResult.Err(error) =>
                    if (error.code == "plugin.runtime_copy_capacity" && error.cleanupHost.isNone() &&
                        reclaimIdleNativeWorkers159() > 0) {
                        generation.pinServiceHost("pinned-service:" + nonce, launcher, launchCancellation.token,
                            serviceLimits, servicePayload)
                    } else { firstPin }
                case JavaScriptHostResult.Ok(_) => firstPin
            }
        } finally {
            for (registration in registrations) { registration.dispose() }
            launchCancellation.close()
        }
        let entry = match (started) {
            case JavaScriptHostResult.Ok(value) => value
            case JavaScriptHostResult.Err(error) =>
                match (error.cleanupHost) {
                    case Some(failedHost) =>
                        let retained = generation.retainFailedPinnedHost("pinned-service:" + nonce, failedHost)
                        let failed = HostPinnedNativeServiceEndpoint(serviceEndpointSeal, generation, retained, grant,
                            maintenanceThread, route, nonce)
                        return hostFailedServiceSelection(failed, hostJavascriptPluginAgentError(error))
                    case None => return HostServiceEndpointSelection.Rejected(hostJavascriptPluginAgentError(error))
                }
        }
        let endpoint = HostPinnedNativeServiceEndpoint(serviceEndpointSeal, generation, entry, grant,
            maintenanceThread, route, nonce)
        match (generation.observeRevocation({ => endpoint.revoke() })) {
            case Result.Ok(registration) => endpoint.attachRevocation(registration)
            case Result.Err(error) => return hostFailedServiceSelection(endpoint, error)
        }
        if (!endpoint.available()) {
            return hostFailedServiceSelection(endpoint, AgentError(AgentErrorKind.Cancelled,
                "plugin.service_endpoint_stale", "service instance was revoked while selecting its endpoint"))
        }
        HostServiceEndpointSelection.Ready(endpoint)
    }

    public func prepareService(endpoint: HostPinnedNativeServiceEndpoint, argumentsJson: String,
        identity: JavaScriptHostInvocationIdentity, context: ToolInvocationContext,
        timeoutMillis!: Int64 = 5000, decodedData180!: ?LogicalJsonOwnerReservation = None<LogicalJsonOwnerReservation>): Result<HostJavaScriptPluginInvocationResult> {
        invokePinnedService(endpoint, argumentsJson, identity, context, "service_prepare", timeoutMillis, Option<JavaScriptHostObserver>.None, Option<PreparedToolInvocation>.None, decodedData180)
    }

    public func invokeService(endpoint: HostPinnedNativeServiceEndpoint, argumentsJson: String,
        identity: JavaScriptHostInvocationIdentity, context: ToolInvocationContext,
        timeoutMillis!: Int64 = 30000,
        observer!: ?JavaScriptHostObserver = None,
        prepared!: ?PreparedToolInvocation = None): Result<HostJavaScriptPluginInvocationResult> {
        invokePinnedService(endpoint, argumentsJson, identity, context, "service", timeoutMillis, observer, prepared, None<LogicalJsonOwnerReservation>)
    }

    private func invokePinnedService(endpoint: HostPinnedNativeServiceEndpoint, argumentsJson: String,
        identity: JavaScriptHostInvocationIdentity, context: ToolInvocationContext, kind: String,
        timeoutMillis: Int64,
        observer: ?JavaScriptHostObserver, prepared: ?PreparedToolInvocation, decodedData180: ?LogicalJsonOwnerReservation): Result<HostJavaScriptPluginInvocationResult> {
        if (!refEq(endpoint.seal, serviceEndpointSeal)) {
            return hostPluginResourceError("plugin.service_endpoint_foreign", "endpoint belongs to a different host owner")
        }
        match (find(endpoint.namespace)) {
            case Some(value) => if (!refEq(value, endpoint.generation)) {
                return hostPluginResourceError("plugin.service_endpoint_stale", "selected service instance was replaced")
            }
            case None => return hostPluginResourceError("plugin.service_endpoint_stale", "selected service instance was removed")
        }
        if (identity.kind != kind || !hostJavascriptPluginLimitsFitHost(context.budget.budget().processLimits)) {
            return hostPluginResourceError("plugin.service_invocation_invalid", "service kind or adapter resource envelope does not match")
        }
        endpoint.invoke(argumentsJson, identity, context, timeoutMillis, observer, prepared: prepared, decodedData180: decodedData180)
    }

    public func closeServiceEndpoint(endpoint: HostPinnedNativeServiceEndpoint,
        timeoutMillis!: Int64 = 1000): Result<Unit> {
        if (!refEq(endpoint.seal, serviceEndpointSeal)) {
            return hostPluginResourceError("plugin.service_endpoint_foreign", "endpoint belongs to a different host owner")
        }
        endpoint.close(timeoutMillis: timeoutMillis)
    }
    public func views(): Array<HostJavaScriptPluginView> {
        lock.lock()
        try {
            let output = ArrayList<HostJavaScriptPluginView>()
            for (generation in generations) {
                for (view in generation.views) {
                    output.add(HostJavaScriptPluginView(
                        generation.extensionId, view.name, view.description,
                        instanceGeneration: generation.instanceGeneration
                    ))
                }
            }
            output.toArray()
        } finally {
            lock.unlock()
        }
    }

    public func commands(): Array<HostJavaScriptPluginCommand> {
        lock.lock()
        try {
            let output = ArrayList<HostJavaScriptPluginCommand>()
            for (generation in generations) {
                for (command in generation.commands) {
                    output.add(HostJavaScriptPluginCommand(
                        generation.extensionId, command.name, command.description,
                        instanceGeneration: generation.instanceGeneration
                    ))
                }
            }
            output.toArray()
        } finally {
            lock.unlock()
        }
    }

    // Private catalog DATA snapshot. The original public raw API stays
    // unchanged. Count/payment and copying share this exact generation lock.
    func hookDescriptorsPaid159(payment: HostRegistryCatalogIdentity159): Array<HostJavaScriptPluginHook> {
        lock.lock()
        try {
            payment.reserveCatalogData159(8192)
            for (generation in generations) {
                for (hook in generation.hooks) {
                    payment.reserveHook159(generation.extensionId, hook.event)
                }
            }
            let output = ArrayList<HostJavaScriptPluginHook>()
            for (generation in generations) {
                for (hook in generation.hooks) {
                    output.add(HostJavaScriptPluginHook(generation.extensionId, hook))
                }
            }
            output.toArray()
        } finally { lock.unlock() }
    }
    public func hookDescriptors(): Array<HostJavaScriptPluginHook> {
        lock.lock()
        try {
            let output = ArrayList<HostJavaScriptPluginHook>()
            for (generation in generations) {
                for (hook in generation.hooks) {
                    output.add(HostJavaScriptPluginHook(generation.extensionId, hook))
                }
            }
            output.toArray()
        } finally {
            lock.unlock()
        }
    }
    // The graph is derived from this same mounted instance registry. Native
    // requirements cannot create a separate activation or permission catalog.
    private func captureComponentDependencies(descriptor: PluginPackageDescriptor): Result<Array<HostJavaScriptPluginGeneration>> {
        lock.lock()
        try {
            let dependencies = ArrayList<HostJavaScriptPluginGeneration>()
            for (requirement in descriptor.componentDependencies) {
                let dependency = match (findLocked(requirement.namespace)) {
                    case Some(value) => value
                    case None => return hostPluginResourceError("plugin.component_dependency_not_active", "required component is not active: " + requirement.identity())
                }
                if (dependency.isClosing() || !requirement.matches(dependency.descriptor)) {
                    return hostPluginResourceError("plugin.component_dependency_incompatible", "active component does not satisfy " + requirement.identity())
                }
                dependencies.add(dependency)
            }
            Result.Ok(dependencies.toArray())
        } finally { lock.unlock() }
    }

    private func deactivationNamespacesLocked(extensionId: String): Array<String> {
        let names = ArrayList<String>(); names.add(extensionId.trimAscii())
        var changed = true
        while (changed) {
            changed = false
            for (generation in generations where !names.contains(generation.extensionId)) {
                for (dependency in generation.descriptor.componentDependencies where names.contains(dependency.namespace)) {
                    names.add(generation.extensionId); changed = true; break
                }
            }
        }
        names.toArray()
    }

    public func deactivationNamespaces(extensionId: String): Array<String> {
        lock.lock(); try { deactivationNamespacesLocked(extensionId) } finally { lock.unlock() }
    }

    public func unmount(extensionId: String): Result<Unit> {
        let removed = ArrayList<HostJavaScriptPluginGeneration>()
        lock.lock()
        try {
            let affected = deactivationNamespacesLocked(extensionId)
            var index = generations.size
            while (index > 0) {
                index--
                if (affected.contains(generations[index].extensionId)) {
                    let generation = generations.remove(at: index)
                    generation.beginClose()
                    removed.add(generation)
                }
            }
        } finally {
            lock.unlock()
        }
        for (value in removed) { for (host in value.closeHosts()) { retainCleanupOwner(host) } }
        Result.Ok(())
    }

    public func close(): Result<Unit> {
        let removed = ArrayList<HostJavaScriptPluginGeneration>()
        lock.lock()
        try {
            closed = true
            while (generations.size > 0) {
                removed.add(generations.remove(at: generations.size - 1))
            }
        } finally {
            lock.unlock()
        }
        for (generation in removed) {
            for (host in generation.closeHosts()) { retainCleanupOwner(host) }
        }
        let deadline = MonoTime.now() + Duration.second * 2
        while (pendingCleanupCount() > 0 && MonoTime.now() < deadline) { sleep(Duration.millisecond) }
        // Both fixed resource owners must receive close even if native cleanup
        // is pending. Their release may also let a retained worker terminate.
        let nativePending = pendingCleanupCount() > 0
        lock.lock()
        let callbacks = try { [readViewCleanup, contextReadCleanup] } finally { lock.unlock() }
        var failure: ?AgentError = if (nativePending) {
            Some(AgentError(AgentErrorKind.PermissionDenied, "plugin.cleanup_pending",
                "native worker cleanup remains retained by the host"))
        } else { None }
        for (callback in callbacks) {
            match (callback) {
                case Some(cleanup) =>
                    try {
                        match (cleanup()) {
                            case Result.Err(error) => if (failure.isNone()) { failure = Some(error) }
                            case Result.Ok(_) => ()
                        }
                    } catch (_: Exception) {
                        if (failure.isNone()) {
                            failure = Some(AgentError(AgentErrorKind.Configuration, "plugin.resource_cleanup_failed",
                                "a private resource cleanup owner has not acknowledged release"))
                        }
                    }
                case None => ()
            }
        }
        lock.lock()
        let attachmentOwner = try { toolInputAttachmentOwner } finally { lock.unlock() }
        match (attachmentOwner) { case Some(value) => match (value.close()) {
            case Result.Err(error) => if (failure.isNone()) { failure = Some(error) }; case Result.Ok(_) => () }; case None => () }
        // Keep the original callbacks, including failed owners, for retry.
        match (failure) { case Some(error) => Result.Err(error); case None => Result.Ok(()) }
    }
    // Trusted generic data transport only. Callers must run their actual
    // Store proof inside action; this loan itself grants no data or Source.
    // The SQL body receives only direct calls to the already captured worker.
    public func withPureDocumentDataLoan(configuration:HostPluginDocumentJournalReadConfiguration,
        expectedGeneration:UInt64,context:ToolInvocationContext,requestId:String,deadline:MonoTime,
        owner:HostDocumentDataSession,localCurrent:()->Result<Unit>,fullCurrent:()->Result<Unit>,
        action:(HostPluginPureDataLoan)->Result<Unit>,callerUnbounded!:Bool=false):Result<Unit>{
        if(expectedGeneration==0u64 || requestId=="" || context.cancellation.isCancelled() ||
            (!callerUnbounded && MonoTime.now()>=deadline) || (callerUnbounded && (!configuration.contextRead ||
            context.cancellation.deadlineMillis!=0 || ledgerDeadlineMillis(context.budget)!=0)) || !hostJavascriptPluginLimitsFitHost(context.budget.budget().processLimits) ||
            !context.capabilities.allows(CapabilityKind.ExtensionInvoke,resource:configuration.namespace)){
            return hostPluginResourceError<Unit>("plugin.pure_loan_scope","pure data loan lost its actual caller or process ceiling")}
        match(fullCurrent()){case Result.Err(error)=>return Result.Err(error);case Result.Ok(_)=>()}
        match(configuration.validateCurrent()){case Result.Err(error)=>return Result.Err(error);case Result.Ok(_)=>()}
        if(configuration.contextRead){
            let binding=match(contentProviderBinding(configuration.namespace,configuration.provider,false)){
                case Result.Err(error)=>return Result.Err(error);case Result.Ok(value)=>value}
            if(binding.generation!=expectedGeneration || binding.digest!=configuration.packageDigest){
                return hostPluginResourceError<Unit>("plugin.pure_loan_owner","actual typed context provider changed")}
        }else{
            let binding=match(policyProviderBinding(configuration.namespace,configuration.provider)){
                case Result.Err(error)=>return Result.Err(error);case Result.Ok(value)=>value}
            if(binding.generation!=expectedGeneration || binding.digest!=configuration.packageDigest){
                return hostPluginResourceError<Unit>("plugin.pure_loan_owner","actual typed policy provider changed")}
        }
        let generation=match(find(configuration.namespace)){case Some(value)=>value
            case None=>return hostPluginResourceError<Unit>("plugin.pure_loan_owner","actual package generation is no longer active")}
        if(generation.instanceGeneration!=expectedGeneration || generation.descriptor.contentDigest!=configuration.packageDigest ||
            !generation.descriptor.requestedCapabilities.contains("document.store") || generation.isClosing()){
            return hostPluginResourceError<Unit>("plugin.pure_loan_owner","actual package generation or document capability changed")}
        let authority=if(configuration.contextRead){"pure-context-journal-data:"+configuration.digest+":"+configuration.provider}
            else{"pure-document-data:"+configuration.digest}
        let selected=match(if(configuration.contextRead){contextJournalDataWorker(configuration.namespace,expectedGeneration,context.sessionId.value,authority)}
            else{documentDataWorker(configuration.namespace,expectedGeneration,context.sessionId.value,authority)}){
            case Result.Err(error)=>return Result.Err(error);case Result.Ok(value)=>value}
        let debt=HostPluginPureWorkerDebt(owner)
        try{
            let execute:()->Result<Unit>={=>
            // Existing session owns process cleanup before begin can retain
            // any cache. Failed physical collection remains with that owner.
            match(debt.adopt({=>selected.abortAndCollect()})){
                case Result.Err(error)=>return Result<Unit>.Err(error);case Result.Ok(_)=>()}
            let sequence=!configuration.contextRead
            let contextSequence=configuration.contextRead
            let scopeKey=stringifyUnifiedJson(objectValue([ValueField("thread",textValue(context.sessionId.value)),
                ValueField("authority",textValue(authority))]))
            let actualScope=if(sequence){
                let scope=parseUnifiedJson(scopeKey,maxBytes:16384);scope.put("provider_sequence",textValue("provider-invoke-i63-v1"));stringifyUnifiedJson(scope)
            }else{
                let scope=parseUnifiedJson(scopeKey,maxBytes:16384);scope.put("context_sequence",textValue("context-invoke-i63-v1"));stringifyUnifiedJson(scope)
            }
            let entry=match(generation.threadHost(actualScope,launcher,providerSequence:sequence,contextSequence:contextSequence)){
                case JavaScriptHostResult.Err(error)=>return Result<Unit>.Err(hostJavascriptPluginAgentError(error));case JavaScriptHostResult.Ok(value)=>value}
            if(!refEq(entry.host,selected.actual)){
                return hostPluginResourceError<Unit>("plugin.pure_loan_worker","actual selected worker is not this frozen generation connection")}
            let processCancellation=match(generation.invocationCancellation(context.cancellation.deadlineMillis)){
                case Some(value)=>value;case None=>return hostPluginResourceError<Unit>("plugin.pure_loan_owner","actual generation was revoked")}
            try{
            entry.invokeLock.lock()
            try{
                // All registry/generation lookups end before the action may
                // take artifact/SQL locks. No replacement worker is adopted.
                let again=match(generation.threadHost(actualScope,launcher,providerSequence:sequence,contextSequence:contextSequence)){
                    case JavaScriptHostResult.Err(error)=>return Result<Unit>.Err(hostJavascriptPluginAgentError(error));case JavaScriptHostResult.Ok(value)=>value}
                if(!refEq(again.host,entry.host) || !refEq(entry.host,selected.actual)){
                    return hostPluginResourceError<Unit>("plugin.pure_loan_worker","actual worker changed before materialization")}
                match(fullCurrent()){case Result.Err(error)=>return Result<Unit>.Err(error);case Result.Ok(_)=>()}
                match(configuration.validateCurrent()){case Result.Err(error)=>return Result<Unit>.Err(error);case Result.Ok(_)=>()}
                let revoked=AtomicBool(false)
                let revocation=match(observeServiceRevocation(configuration.namespace,expectedGeneration,{=>revoked.store(true)})){
                    case Result.Err(error)=>return Result<Unit>.Err(error);case Result.Ok(value)=>value}
                let registration=context.cancellation.onCancel({_=>let _=processCancellation.cancel();entry.host.close()})
                let identity=JavaScriptHostInvocationIdentity(threadId:context.sessionId.value,runId:"",epoch:0,
                    operationId:"",callId:requestId,kind:if(configuration.contextRead){"context_provider"}else{"provider"})
                let current={=>
                    if(revoked.load() || context.cancellation.isCancelled() || (!callerUnbounded && MonoTime.now()>=deadline)){
                        return hostPluginResourceError<Unit>("plugin.pure_loan_cancelled","pure loan was revoked, cancelled or expired")}
                    match(localCurrent()){case Result.Err(error)=>return Result<Unit>.Err(error);case Result.Ok(_)=>()}
                    configuration.validateTransferWitness()}
                let loan=HostPluginPureDataLoan({encoded,remaining=>
                    // Zero services and no observer: native packets can never
                    // callback into Host/Runtime/SQL while the proof owns TX.
                    entry.host.invoke(configuration.provider,encoded,identity:identity,
                        context:Some(JavaScriptHostInvocationContext(cwd:"",hasUI:false)),
                        cancellation:processCancellation.token,timeoutMillis:remaining,serviceRequestLimit:0,observer:Option<JavaScriptHostObserver>.None)
                },{bytes=>reserveNativeDocumentPayload(bytes)},current,deadline,if(sequence || contextSequence){Int64.Max}else{4096},callerUnbounded:callerUnbounded)
                try{
                    let outcome=action(loan)
                    // The actual SQL action must return only after full EOF,
                    // private fence and cursor/file ACK. Registry checks are
                    // now outside that closed transaction again.
                    match(fullCurrent()){case Result.Err(error)=>return Result<Unit>.Err(error);case Result.Ok(_)=>()}
                    match(configuration.validateCurrent()){case Result.Err(error)=>return Result<Unit>.Err(error);case Result.Ok(_)=>()}
                    match(current()){case Result.Err(error)=>return Result<Unit>.Err(error);case Result.Ok(_)=>()}
                    // No value, reply or private loan capability is returned.
                    // A final context value is read by the existing paid
                    // output owner only after this SQL/worker scope closes.
                    outcome
                }finally{loan.close();registration.dispose();revocation.dispose()}
            }finally{entry.invokeLock.unlock()}
            }finally{processCancellation.close()}
            }
            let outcome=execute()
            // The original session retains failed cleanup debt. A worker's
            // cache release is never substituted for physical collection.
            selected.actual.close()
            if(!selected.actual.cleanupComplete){
                return hostPluginResourceError<Unit>("plugin.pure_loan_cleanup","actual captured worker has not acknowledged physical collection")}
            debt.acknowledgeIfCollected(selected.actual.cleanupComplete)
            outcome
        }finally{
            // Cache ACK is insufficient: collect the same physical worker.
            // Its original connection counter is never reset while alive.
            selected.actual.close()
            if(selected.actual.cleanupComplete){debt.acknowledgeIfCollected(selected.actual.cleanupComplete)}
            selected.finishTransfer()
        }
    }

    // Opt-in live family transport. The actual operator mapping freezes both
    // this typed policy provider and the original read grant. No provider name,
    // Source, SQL, path or grant may be selected by the Native action. Every
    // data source still requires its own full paid Store proof in action.
    public func withPureLivePolicyDataLoan(configuration:HostPluginLivePolicyConfiguration,
        expectedGeneration:UInt64,context:ToolInvocationContext,requestId:String,deadline:MonoTime,
        owner:HostDocumentDataSession,localCurrent:()->Result<Unit>,fullCurrent:()->Result<Unit>,
        action:(HostPluginPureDataLoan)->Result<Unit>,callerUnbounded!:Bool=false):Result<Unit>{
        if(expectedGeneration==0u64 || requestId=="" || context.cancellation.isCancelled() ||
            (!callerUnbounded && MonoTime.now()>=deadline) || (callerUnbounded && (
            context.cancellation.deadlineMillis!=0 || ledgerDeadlineMillis(context.budget)!=0)) || !hostJavascriptPluginLimitsFitHost(context.budget.budget().processLimits) ||
            !context.capabilities.allows(CapabilityKind.ExtensionInvoke,resource:configuration.namespace)){
            return hostPluginResourceError<Unit>("plugin.pure_loan_scope","pure data loan lost its actual caller or process ceiling")}
        match(fullCurrent()){case Result.Err(error)=>return Result.Err(error);case Result.Ok(_)=>()}
        match(configuration.validateCurrent()){case Result.Err(error)=>return Result.Err(error);case Result.Ok(_)=>()}
        if(false){
            let binding=match(contentProviderBinding(configuration.namespace,configuration.policyProvider,false)){
                case Result.Err(error)=>return Result.Err(error);case Result.Ok(value)=>value}
            if(binding.generation!=expectedGeneration || binding.digest!=configuration.packageDigest){
                return hostPluginResourceError<Unit>("plugin.pure_loan_owner","actual typed context provider changed")}
        }else{
            let binding=match(policyProviderBinding(configuration.namespace,configuration.policyProvider)){
                case Result.Err(error)=>return Result.Err(error);case Result.Ok(value)=>value}
            if(binding.generation!=expectedGeneration || binding.digest!=configuration.packageDigest){
                return hostPluginResourceError<Unit>("plugin.pure_loan_owner","actual typed policy provider changed")}
        }
        let generation=match(find(configuration.namespace)){case Some(value)=>value
            case None=>return hostPluginResourceError<Unit>("plugin.pure_loan_owner","actual package generation is no longer active")}
        if(generation.instanceGeneration!=expectedGeneration || generation.descriptor.contentDigest!=configuration.packageDigest ||
            !generation.descriptor.requestedCapabilities.contains("document.store") || generation.isClosing()){
            return hostPluginResourceError<Unit>("plugin.pure_loan_owner","actual package generation or document capability changed")}
        let authority=if(false){"pure-context-journal-data:"+configuration.digest+":"+configuration.policyProvider}
            else{"pure-live-policy-data:"+configuration.digest}
        let selected=match(if(false){contextJournalDataWorker(configuration.namespace,expectedGeneration,context.sessionId.value,authority)}
            else{documentDataWorker(configuration.namespace,expectedGeneration,context.sessionId.value,authority)}){
            case Result.Err(error)=>return Result.Err(error);case Result.Ok(value)=>value}
        let debt=HostPluginPureWorkerDebt(owner)
        try{
            let execute:()->Result<Unit>={=>
            // Existing session owns process cleanup before begin can retain
            // any cache. Failed physical collection remains with that owner.
            match(debt.adopt({=>selected.abortAndCollect()})){
                case Result.Err(error)=>return Result<Unit>.Err(error);case Result.Ok(_)=>()}
            let sequence=!false
            let contextSequence=false
            let scopeKey=stringifyUnifiedJson(objectValue([ValueField("thread",textValue(context.sessionId.value)),
                ValueField("authority",textValue(authority))]))
            let actualScope=if(sequence){
                let scope=parseUnifiedJson(scopeKey,maxBytes:16384);scope.put("provider_sequence",textValue("provider-invoke-i63-v1"));stringifyUnifiedJson(scope)
            }else{
                let scope=parseUnifiedJson(scopeKey,maxBytes:16384);scope.put("context_sequence",textValue("context-invoke-i63-v1"));stringifyUnifiedJson(scope)
            }
            let entry=match(generation.threadHost(actualScope,launcher,providerSequence:sequence,contextSequence:contextSequence)){
                case JavaScriptHostResult.Err(error)=>return Result<Unit>.Err(hostJavascriptPluginAgentError(error));case JavaScriptHostResult.Ok(value)=>value}
            if(!refEq(entry.host,selected.actual)){
                return hostPluginResourceError<Unit>("plugin.pure_loan_worker","actual selected worker is not this frozen generation connection")}
            let processCancellation=match(generation.invocationCancellation(context.cancellation.deadlineMillis)){
                case Some(value)=>value;case None=>return hostPluginResourceError<Unit>("plugin.pure_loan_owner","actual generation was revoked")}
            try{
            entry.invokeLock.lock()
            try{
                // All registry/generation lookups end before the action may
                // take artifact/SQL locks. No replacement worker is adopted.
                let again=match(generation.threadHost(actualScope,launcher,providerSequence:sequence,contextSequence:contextSequence)){
                    case JavaScriptHostResult.Err(error)=>return Result<Unit>.Err(hostJavascriptPluginAgentError(error));case JavaScriptHostResult.Ok(value)=>value}
                if(!refEq(again.host,entry.host) || !refEq(entry.host,selected.actual)){
                    return hostPluginResourceError<Unit>("plugin.pure_loan_worker","actual worker changed before materialization")}
                match(fullCurrent()){case Result.Err(error)=>return Result<Unit>.Err(error);case Result.Ok(_)=>()}
                match(configuration.validateCurrent()){case Result.Err(error)=>return Result<Unit>.Err(error);case Result.Ok(_)=>()}
                let revoked=AtomicBool(false)
                let revocation=match(observeServiceRevocation(configuration.namespace,expectedGeneration,{=>revoked.store(true)})){
                    case Result.Err(error)=>return Result<Unit>.Err(error);case Result.Ok(value)=>value}
                let registration=context.cancellation.onCancel({_=>let _=processCancellation.cancel();entry.host.close()})
                let identity=JavaScriptHostInvocationIdentity(threadId:context.sessionId.value,runId:"",epoch:0,
                    operationId:"",callId:requestId,kind:if(false){"context_provider"}else{"provider"})
                let current={=>
                    if(revoked.load() || context.cancellation.isCancelled() || (!callerUnbounded && MonoTime.now()>=deadline)){
                        return hostPluginResourceError<Unit>("plugin.pure_loan_cancelled","pure loan was revoked, cancelled or expired")}
                    match(localCurrent()){case Result.Err(error)=>return Result<Unit>.Err(error);case Result.Ok(_)=>()}
                    configuration.validateTransferWitness()}
                let loan=HostPluginPureDataLoan({encoded,remaining=>
                    // Zero services and no observer: native packets can never
                    // callback into Host/Runtime/SQL while the proof owns TX.
                    entry.host.invoke(configuration.policyProvider,encoded,identity:identity,
                        context:Some(JavaScriptHostInvocationContext(cwd:"",hasUI:false)),
                        cancellation:processCancellation.token,timeoutMillis:remaining,serviceRequestLimit:0,observer:Option<JavaScriptHostObserver>.None)
                },{bytes=>reserveNativeDocumentPayload(bytes)},current,deadline,if(sequence || contextSequence){Int64.Max}else{4096},callerUnbounded:callerUnbounded)
                try{
                    let outcome=action(loan)
                    // The actual SQL action must return only after full EOF,
                    // private fence and cursor/file ACK. Registry checks are
                    // now outside that closed transaction again.
                    match(fullCurrent()){case Result.Err(error)=>return Result<Unit>.Err(error);case Result.Ok(_)=>()}
                    match(configuration.validateCurrent()){case Result.Err(error)=>return Result<Unit>.Err(error);case Result.Ok(_)=>()}
                    match(current()){case Result.Err(error)=>return Result<Unit>.Err(error);case Result.Ok(_)=>()}
                    // No value, reply or private loan capability is returned.
                    // A final context value is read by the existing paid
                    // output owner only after this SQL/worker scope closes.
                    outcome
                }finally{loan.close();registration.dispose();revocation.dispose()}
            }finally{entry.invokeLock.unlock()}
            }finally{processCancellation.close()}
            }
            let outcome=execute()
            // The original session retains failed cleanup debt. A worker's
            // cache release is never substituted for physical collection.
            selected.actual.close()
            if(!selected.actual.cleanupComplete){
                return hostPluginResourceError<Unit>("plugin.pure_loan_cleanup","actual captured worker has not acknowledged physical collection")}
            debt.acknowledgeIfCollected(selected.actual.cleanupComplete)
            outcome
        }finally{
            // Cache ACK is insufficient: collect the same physical worker.
            // Its original connection counter is never reset while alive.
            selected.actual.close()
            if(selected.actual.cleanupComplete){debt.acknowledgeIfCollected(selected.actual.cleanupComplete)}
            selected.finishTransfer()
        }
    }

    public func invoke(
        extensionId: String,
        tool: String,
        argumentsJson: String,
        identity!: JavaScriptHostInvocationIdentity,
        cancellation!: CancellationToken,
        cwd!: String = "",
        hasUI!: Bool = false,
        processLimits!: ExecutionResourceLimits = ExecutionResourceLimits(),
        timeoutMillis!: Int64 = 0,
        expectedInstanceGeneration!: UInt64 = 0u64,
        authorityScope!: String = "",
        observer!: ?JavaScriptHostObserver = None,
        toolPayloadLimits!: ?OrdinaryToolPayloadLimits = None,
        documentToolPayload!: Bool = false, providerSequence!: Bool = false, expectedDataWorker!: ?JavaScriptExtensionHost = None, expectedContextDataWorker!: ?JavaScriptExtensionHost = None
    ): Result<HostJavaScriptPluginInvocationResult> {
        invokeObserved(extensionId, tool, argumentsJson, identity: identity, cancellation: cancellation,
            cwd: cwd, hasUI: hasUI, processLimits: processLimits, timeoutMillis: timeoutMillis,
            expectedInstanceGeneration: expectedInstanceGeneration, authorityScope: authorityScope,
            observer: observer, toolPayloadLimits: toolPayloadLimits, documentToolPayload: documentToolPayload,
            providerSequence: providerSequence, expectedDataWorker: expectedDataWorker, expectedContextDataWorker: expectedContextDataWorker)
    }

    func invokeObserved(
        extensionId: String,
        tool: String,
        argumentsJson: String,
        identity!: JavaScriptHostInvocationIdentity,
        cancellation!: CancellationToken,
        cwd!: String = "",
        hasUI!: Bool = false,
        processLimits!: ExecutionResourceLimits = ExecutionResourceLimits(),
        timeoutMillis!: Int64 = 0,
        expectedInstanceGeneration!: UInt64 = 0u64,
        authorityScope!: String = "",
        observer!: ?JavaScriptHostObserver = None,
        toolPayloadLimits!: ?OrdinaryToolPayloadLimits = None,
        documentToolPayload!: Bool = false, providerSequence!: Bool = false, expectedDataWorker!: ?JavaScriptExtensionHost = None, expectedContextDataWorker!: ?JavaScriptExtensionHost = None,
        executionObservation!: ?HostToolExecutionCancellationObservation = None,
        inputAttachment!: ?AgentValue = None, inputAttachmentCurrent!: ?() -> Result<Unit> = None,
        finiteReadViewWindow!: ?HostReadViewCallWindow = None,
        observationBinding!: ?AgentValue = None, processWorker!: Bool = false
    ): Result<HostJavaScriptPluginInvocationResult> {
        if (expectedDataWorker.isSome() && !providerSequence) { return hostPluginResourceError("plugin.document_query_scope", "fixed data worker requires the pure Provider sequence connection") }
        if(expectedContextDataWorker.isSome() && (providerSequence || identity.kind!="context_provider" ||
            expectedDataWorker.isSome() || observer.isSome() || toolPayloadLimits.isSome() || documentToolPayload ||
            !authorityScope.startsWith("pure-context-data:"))){
            return hostPluginResourceError("context.document_worker_scope","fixed context worker requires its typed capability-free ContextProvider scope")}

        if (providerSequence && (identity.kind != "provider" || observer.isSome() || toolPayloadLimits.isSome() || documentToolPayload)) {
            return hostPluginResourceError("plugin.provider_sequence_scope", "explicit sequence workers are reserved for pure Provider data")
        }
        if (identity.kind == "service" || identity.kind == "service_prepare") {
            return hostPluginResourceError("plugin.service_endpoint_required", "native Service requires a sealed fixed endpoint")
        }
        if (cancellation.isCancelled()) {
            return hostJavascriptPluginError<HostJavaScriptPluginInvocationResult>(
                "extension.cancelled", "JavaScript plugin invocation was cancelled"
            )
        }
        if (!hostJavascriptPluginLimitsFitHost(processLimits)) {
            return Result.Err(AgentError(
                AgentErrorKind.Configuration,
                "plugin.resource_limit_unavailable",
                "persistent JavaScript plugin host cannot enforce stricter per-invocation process limits"
            ))
        }
        let generation = match (find(extensionId.trimAscii())) {
            case Some(value) => value
            case None => return hostJavascriptPluginError<HostJavaScriptPluginInvocationResult>(
                "plugin.not_active", "JavaScript plugin has no active generation"
            )
        }
        if (expectedInstanceGeneration != 0u64 &&
            generation.instanceGeneration != expectedInstanceGeneration) {
            return hostJavascriptPluginError<HostJavaScriptPluginInvocationResult>(
                "plugin.instance_stale",
                "the frozen plugin executor is no longer active; a newer instance cannot execute its calls"
            )
        }
        // Only a validated primitive parent can supply this binding. Its
        // configuration digest already freezes the operator's exact profile.
        let observation = match (observationBinding) {
            case None => None<HostPrimitiveConfiguration111>
            case Some(binding) =>
                let config = match (primitiveConfiguration111(extensionId, tool, generation.instanceGeneration)) {
                    case Result.Err(error) => return Result.Err(error)
                    case Result.Ok(value) => value
                }
                if (identity.kind != "tool" || observer.isNone() || documentToolPayload || toolPayloadLimits.isSome() ||
                    config.isNone() || config.getOrThrow().digest != httpIntentText(binding, "configuration_digest") ||
                    config.getOrThrow().packageDigest != generation.descriptor.contentDigest ||
                    !permitsObservationPayload197(config.getOrThrow(), tool)) {
                    return hostPluginResourceError("plugin.tool_payload_selection_invalid", "process observation binding changed")
                }
                config
        }
        let limits = match (observation) {
            case Some(config) => config.observationPayload(tool)
            case None => toolPayloadLimits
        }
        let selectPayload = { =>
            match (observation) {
                case Some(config) => processObservationPayloadSelection(config, generation.descriptor, generation.toolNames(), tool, limits)
                case None => hostOrdinaryToolPayloadSelection(settingsRoot, generation.descriptor,
                    generation.toolNames(), identity.kind, tool, limits, document: documentToolPayload)
            }
        }
        let payloadSelection = match (selectPayload()) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        let finiteCallMillis: Int64 = match (finiteReadViewWindow) { case None => 30000
            case Some(window) => match (window.validate(this, identity, expectedInstanceGeneration)) {
                case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value } }
        let scope = objectValue([
            ValueField("thread", textValue(identity.threadId)),
            ValueField("authority", textValue(authorityScope))
        ])
        let cli = synchronized(lock) {
            match (cliWorkers.get(identity.threadId)) {
                case Some(owner) => if (owner.matches(identity, extensionId, generation.instanceGeneration, tool, authorityScope)) {
                    Some(owner)
                } else { None<CliProcessWorkers180> }
                case None => None<CliProcessWorkers180>
            }
        }
        let native = generation.descriptor.entryKind == PluginEntryKind.NativeExecutable
        let single = native && processWorker && extensionId == "axyndra:workflow"
        // Stateless calls can retire after the final reply, never while a nested
        // service request is pending. Only Workflow uses resident transport accounting.
        let oneShot = single || (native && !providerSequence && expectedDataWorker.isNone() &&
            expectedContextDataWorker.isNone() && statelessNativeInvocation(extensionId, tool, identity.kind))
        if (oneShot) {
            let serial = synchronized(lock) { nextProcessWorker180 += 1u64; nextProcessWorker180 }
            scope.put("process_worker", textValue(serial.toString()))
        } else if (cli.isSome()) { scope.put("cli_process_call", textValue(identity.callId)) }
        if (payloadSelection != "") { scope.put("ordinary_tool_payload", textValue(payloadSelection)) }
        if (providerSequence) { scope.put("provider_sequence", textValue("provider-invoke-i63-v1")) }
        match (finiteReadViewWindow) { case Some(window) => scope.put("finite_read_view", textValue(window.scope())); case None => () }
        let scopeKey = stringifyUnifiedJson(scope)
        var activeEntry = match (acquireThreadHostReclaimingIdle159(generation, scopeKey, launcher, ordinaryToolPayload: payloadSelection != "", providerSequence: providerSequence, callTimeoutMillis: finiteCallMillis, singleProcessWorker: single)) {
            case JavaScriptHostResult.Ok(value) => value
            case JavaScriptHostResult.Err(error) =>
                retainCleanupError(error)
                return Result.Err(hostJavascriptPluginAgentError(error))
        }
        var activeLaunched = activeEntry.host
        let initialEntry = activeEntry
        let initialLaunched = activeLaunched
        match (cli) {
            case Some(owner) => if (!oneShot) { synchronized(lock) { owner.workers.add((generation, initialEntry, initialLaunched)) } }
            case None => ()
        }
        try {
        let processCancellation = match (generation.invocationCancellation(cancellation.deadlineMillis)) {
            case Some(value) => value
            case None => return hostJavascriptPluginError<HostJavaScriptPluginInvocationResult>(
                "plugin.not_active", "JavaScript plugin generation was revoked"
            )
        }
        while (true) {
            activeEntry.invokeLock.lock()
            if (cancellation.isCancelled()) {
                activeEntry.invokeLock.unlock()
                processCancellation.close()
                return hostJavascriptPluginError<HostJavaScriptPluginInvocationResult>(
                    "extension.cancelled", "JavaScript plugin invocation was cancelled"
                )
            }
            let refreshed = match (acquireThreadHostReclaimingIdle159(generation, scopeKey, launcher, ordinaryToolPayload: payloadSelection != "", providerSequence: providerSequence, callTimeoutMillis: finiteCallMillis, singleProcessWorker: single)) {
                case JavaScriptHostResult.Ok(value) => value
                case JavaScriptHostResult.Err(error) =>
                    activeEntry.invokeLock.unlock()
                    processCancellation.close()
                    retainCleanupError(error)
                    return Result.Err(hostJavascriptPluginAgentError(error))
            }
            if (refEq(refreshed, activeEntry)) { break }
            activeEntry.invokeLock.unlock()
            activeEntry = refreshed
            activeLaunched = activeEntry.host
        }
        let entry = activeEntry
        match(expectedDataWorker){case Some(actual)=>if(!refEq(actual,entry.host)){
            entry.invokeLock.unlock();processCancellation.close()
            return hostPluginResourceError("plugin.document_query_worker_changed","fixed data query cannot use a replacement process")}
            case None=>()}
        match(expectedContextDataWorker){case Some(actual)=>if(!refEq(actual,entry.host)){
            entry.invokeLock.unlock();processCancellation.close()
            return hostPluginResourceError("context.document_worker_changed","context query cannot borrow a replacement worker")}
            case None=>()}
        if (payloadSelection != "") {
            // Starting or waiting for the selected worker may outlive an
            // operator edit. Recheck before any invocation payload is sent.
            let current = selectPayload()
            match (current) {
                case Result.Err(error) =>
                    entry.invokeLock.unlock(); processCancellation.close(); return Result.Err(error)
                case Result.Ok(value) => if (value != payloadSelection) {
                    entry.invokeLock.unlock(); processCancellation.close()
                    return hostPluginResourceError("plugin.tool_payload_selection_invalid", "ordinary Tool payload selection changed during worker startup") }
            }
        }
        match (finiteReadViewWindow) { case Some(window) => match (window.validate(this, identity, expectedInstanceGeneration)) {
            case Result.Err(error) => entry.invokeLock.unlock(); processCancellation.close(); return Result.Err(error); case Result.Ok(_) => () }; case None => () }
        match (inputAttachmentCurrent) { case Some(current) => match (current()) {
            case Result.Err(error) => entry.invokeLock.unlock(); processCancellation.close(); return Result.Err(error); case Result.Ok(_) => () }; case None => () }
        // Bind cancellation to this invocation's physical worker. A late
        // callback must never close a replacement stored in the same entry.
        let actualHost = entry.host
        let registration = cancellation.onCancel({ reason =>
            let _ = processCancellation.cancel(cause: Some(process.CancellationCause(
                match (reason.kind) {
                    case CancellationReasonKind.User => process.CancellationKind.Explicit
                    case CancellationReasonKind.Deadline => process.CancellationKind.Deadline
                    case CancellationReasonKind.Budget => process.CancellationKind.Budget
                    case CancellationReasonKind.Parent => process.CancellationKind.Parent
                    case CancellationReasonKind.Shutdown => process.CancellationKind.Shutdown
                    case CancellationReasonKind.Failure => process.CancellationKind.Failure
                }, reason.code, reason.message, occurredAtMillis: reason.cancelledAtMillis)))
            actualHost.requestAbort()
        })
        try {
            let response = actualHost.invoke(
                tool,
                argumentsJson,
                identity: identity,
                context: Some(JavaScriptHostInvocationContext(cwd: cwd, hasUI: hasUI)),
                cancellation: processCancellation.token,
                timeoutMillis: if (finiteReadViewWindow.isSome()) { finiteCallMillis } else { timeoutMillis },
                toolPayloadLimits: limits, inputAttachment: inputAttachment,
                serviceRequestLimit: if (identity.kind == "prepare" || identity.kind == "context_provider" || identity.kind == "resource_provider" || identity.kind == "provider" || identity.kind == "view") { 0 } else { JAVASCRIPT_HOST_MAX_SERVICE_CALLS },
                observer: observer
            )
            finishInvocationResponse(response, generation, processCancellation, identity,
                cancellation, limits, executionObservation)
        } finally {
            try { finishInvocationWorker(registration, processCancellation, actualHost) }
            finally { entry.invokeLock.unlock() }
        }
        } finally {
            let finalEntry = activeEntry
            let finalLaunched = activeLaunched
            if (oneShot && !finishProcessWorker180(generation, finalEntry, finalLaunched)) {
                retainCleanupOwner(finalLaunched)
                match (cli) {
                    case Some(owner) => synchronized(lock) { owner.workers.add((generation, finalEntry, finalLaunched)) }
                    case None => ()
                }
            }
        }
    }

    // Result decoding and error projection run only after the physical
    // invocation frame returns. Their stack locals need not stay reserved
    // through nested Native calls; payload ownership is unchanged.
    private func finishInvocationResponse(
        response: JavaScriptHostResult<JavaScriptHostInvocationResult>,
        generation: HostJavaScriptPluginGeneration, processCancellation: process.CancellationSource,
        identity: JavaScriptHostInvocationIdentity, cancellation: CancellationToken,
        toolPayloadLimits: ?OrdinaryToolPayloadLimits,
        executionObservation: ?HostToolExecutionCancellationObservation
    ): Result<HostJavaScriptPluginInvocationResult> {
        match (response) {
            case JavaScriptHostResult.Err(error) =>
                match (generation.invocationRevocationCause(processCancellation.token)) {
                    case Some(cause) => if (error.code == "process.parent_cancelled" && error.message == cause.message) {
                        let actualError = AgentError(AgentErrorKind.Cancelled, cause.code, cause.message)
                        match (executionObservation) {
                            case Some(observation) => observation.record(identity, generation, processCancellation.token, actualError)
                            case None => ()
                        }
                        return Result.Err(actualError)
                    }
                    case None => ()
                }
                Result.Err(hostJavascriptPluginAgentError(error))
            case JavaScriptHostResult.Ok(value) =>
                var retained = false
                try {
                    if (generation.isClosing() || cancellation.isCancelled()) {
                        return hostJavascriptPluginError<HostJavaScriptPluginInvocationResult>(
                            "extension.cancelled", "plugin query was cancelled or its generation was revoked")
                    }
                    let maximum = if (toolPayloadLimits.isSome()) { toolPayloadLimits.getOrThrow().maxResultBytes }
                    else if (identity.kind == "view") { PLUGIN_VIEW_MAX_BYTES }
                    else if (identity.kind == "context_provider" || identity.kind == "resource_provider" || identity.kind == "provider") {
                        CONTENT_PAYLOAD_RESULT_BYTES
                    } else { JAVASCRIPT_EXTENSION_MAX_FRAME_BYTES }
                    match (hostJavascriptPluginDecodeValue(value.resultJson, maxBytes: maximum)) {
                        case Result.Ok(result) =>
                            let output = HostJavaScriptPluginInvocationResult(result, value.isError,
                                releasePayload: { => value.releasePayload() })
                            retained = true
                            Result.Ok(output)
                        case Result.Err(error) => hostJavascriptPluginError<HostJavaScriptPluginInvocationResult>(
                            "extension.result_invalid", error.message)
                    }
                } finally { if (!retained) { value.releasePayload() } }
        }
    }

    // This cleanup runs after the nested invocation returns. Keeping its
    // exception/cleanup frame separate avoids reserving that stack space
    // throughout every deeply nested Native service call.
    private func finishInvocationWorker(registration: CancellationRegistration,
        processCancellation: process.CancellationSource, actualHost: JavaScriptExtensionHost): Unit {
        registration.dispose()
        if (actualHost.isClosed) {
            // A closed flag precedes actual cleanup return. Keep the serial
            // slot for the existing bounded wait; incomplete cleanup retains
            // the same owner and still blocks replacement.
            let _ = actualHost.awaitCleanup()
            retainCleanupOwner(actualHost)
        }
        processCancellation.close()
    }

    private func find(extensionId: String): ?HostJavaScriptPluginGeneration {
        lock.lock()
        try { findLocked(extensionId) } finally { lock.unlock() }
    }

    private func retainCleanupError(error: JavaScriptHostError): Unit {
        match (error.cleanupHost) { case Some(value) => retainCleanupOwner(value); case None => () }
    }

    private func retainCleanupOwner(host: JavaScriptExtensionHost): Unit {
        if (host.cleanupComplete && host.collectCompletedDispatchData159()) { return }
        host.requestAbort()
        lock.lock()
        try {
            for (current in retainedCleanup where refEq(current, host)) { return }
            retainedCleanup.add(host)
        } finally { lock.unlock() }
    }

    private func pendingCleanupCount(): Int64 {
        lock.lock()
        try {
            var index: Int64 = 0
            while (index < retainedCleanup.size) {
                if (retainedCleanup[index].cleanupComplete && retainedCleanup[index].collectCompletedDispatchData159()) { retainedCleanup.remove(at: index) }
                else {
                    // Also retries a cleanup Future construction failure. A
                    // running native cleanup task is never duplicated.
                    retainedCleanup[index].requestAbort()
                    index += 1
                }
            }
            retainedCleanup.size
        } finally { lock.unlock() }
    }

    private func cleanupCapacityAvailable(): Bool { pendingCleanupCount() < 64 }

    // Reclaim idle unpinned native worker processes only after their real OS
    // cleanup and dispatch DATA retirement complete. Active/pinned workers and
    // stateful JS workers are never touched; runtimeCopyBudget159 stays fixed.
    private func reclaimIdleNativeWorkers159(maxReclaim!: Int64 = 0, preferNotThread!: String = ""): Int64 {
        let _ = pendingCleanupCount()
        let mounted = ArrayList<HostJavaScriptPluginGeneration>()
        lock.lock()
        try {
            for (generation in generations) {
                if (generation.descriptor.entryKind == PluginEntryKind.NativeExecutable) {
                    mounted.add(generation)
                }
            }
        } finally { lock.unlock() }
        var reclaimed: Int64 = 0
        // Pass 1: prefer reclaiming idle workers belonging to other threads so
        // the current thread's active workers are not needlessly thrashed.
        if (preferNotThread != "") {
            for (generation in mounted) {
                let candidates = generation.idleUnpinnedWorkerCandidates159()
                for ((entry, worker) in candidates) {
                    if (entry.threadId == preferNotThread) { continue }
                    if (tryReclaimIdleNativeWorker159(generation, entry, worker)) {
                        reclaimed += 1
                        if (maxReclaim > 0 && reclaimed >= maxReclaim) { return reclaimed }
                    }
                }
            }
        }
        // Pass 2: reclaim remaining idle workers if more headroom is needed.
        for (generation in mounted) {
            let candidates = generation.idleUnpinnedWorkerCandidates159()
            for ((entry, worker) in candidates) {
                if (tryReclaimIdleNativeWorker159(generation, entry, worker)) {
                    reclaimed += 1
                    if (maxReclaim > 0 && reclaimed >= maxReclaim) { return reclaimed }
                }
            }
        }
        reclaimed
    }

    private func acquireThreadHostReclaimingIdle159(
        mounted: HostJavaScriptPluginGeneration,
        threadId: String,
        launcher: JavaScriptHostProcessLauncher,
        ordinaryToolPayload!: Bool = false,
        providerSequence!: Bool = false,
        contextSequence!: Bool = false,
        callTimeoutMillis!: Int64 = 30000,
        singleProcessWorker!: Bool = false
    ): JavaScriptHostResult<HostJavaScriptPluginThreadHost> {
        var attempt = mounted.threadHost(threadId, launcher, ordinaryToolPayload: ordinaryToolPayload,
            providerSequence: providerSequence, contextSequence: contextSequence,
            callTimeoutMillis: callTimeoutMillis, singleProcessWorker: singleProcessWorker)
        while (true) {
            match (attempt) {
                case JavaScriptHostResult.Err(error) =>
                    if (error.code == "plugin.runtime_copy_capacity" && error.cleanupHost.isNone() &&
                        reclaimIdleNativeWorkers159(maxReclaim: 1, preferNotThread: threadId) > 0) {
                        attempt = mounted.threadHost(threadId, launcher, ordinaryToolPayload: ordinaryToolPayload,
                            providerSequence: providerSequence, contextSequence: contextSequence,
                            callTimeoutMillis: callTimeoutMillis, singleProcessWorker: singleProcessWorker)
                        continue
                    }
                    return attempt
                case JavaScriptHostResult.Ok(_) => return attempt
            }
        }
        attempt
    }

    private func findLocked(extensionId: String): ?HostJavaScriptPluginGeneration {
        for (generation in generations) {
            if (generation.extensionId == extensionId) { return Some(generation) }
        }
        None
    }
}

public class HostSandboxedJavaScriptHostLauncher <: JavaScriptHostProcessLauncher {
    public init() {}
    public func launch(
        command: process.ProcessCommand
    ): JavaScriptHostResult<process.ManagedProcess> {
        launchVerified(command, [])
    }

    func launchVerified(command: process.ProcessCommand,
        files: Array<PluginPackageLaunchFile>): JavaScriptHostResult<process.ManagedProcess> {
        let sandbox = try {
            WorkspaceSandbox(WorkspaceSandboxPolicy(
                command.workingDirectory,
                filesystem: FilesystemIsolationMode.WorkspaceReadOnly,
                process: ProcessIsolationMode.Isolated,
                network: NetworkIsolationMode.Denied,
                environment: EnvironmentFilter(),
                resources: hostJavaScriptHostResourceLimits(command.maxOutputBytes)
            ))
        } catch (error: Exception) {
            return JavaScriptHostResult.Err(JavaScriptHostError(
                "extension.sandbox_configuration", error.message
            ))
        }
        match (sandbox.availability()) {
            case SandboxResult.Ok(_) => ()
            case SandboxResult.Err(error) => return JavaScriptHostResult.Err(JavaScriptHostError(
                error.code, error.message
            ))
        }
        let plan = match (sandbox.plan(WorkspaceSandboxCommand(
            command.executable,
            arguments: command.arguments,
            workingDirectory: command.workingDirectory,
            timeoutMillis: 600000
        ))) {
            case SandboxResult.Ok(value) => value
            case SandboxResult.Err(error) => return JavaScriptHostResult.Err(JavaScriptHostError(
                error.code, error.message
            ))
        }
        try {
            JavaScriptHostResult.Ok(process.startProcess(process.ProcessCommand(
                plan.sandboxExecutable,
                arguments: hostVerifiedRuntimeMounts(plan, files),
                workingDirectory: plan.workingDirectory,
                environment: HashMap<String, String>(),
                maxOutputBytes: command.maxOutputBytes,
                terminateProcessTree: true,
                passedFileDescriptors: files.map { file => file.descriptor }
            )))
        } catch (error: Exception) {
            JavaScriptHostResult.Err(JavaScriptHostError(
                "extension.sandbox_process_spawn_failed", error.message
            ))
        }
    }
}

// This plan is exclusively the package-root, read-only sandbox above. Hide
// the original lib directory: replacing a name or adding a library after
// verification must not change what the dynamic loader can find there.
private func hostVerifiedRuntimeMounts(plan: SandboxLaunchPlan,
    files: Array<PluginPackageLaunchFile>): Array<String> {
    if (files.isEmpty()) { return plan.sandboxArguments }
    let root = plan.workingDirectory
    let arguments = ArrayList<String>()
    var index: Int64 = 0
    // The sandbox builder emits only fixed switches and absolute mount paths
    // before --chdir. Insert after its workspace mount, never in payload argv.
    while (index < plan.sandboxArguments.size && plan.sandboxArguments[index] != "--chdir") {
        arguments.add(plan.sandboxArguments[index]); index++
    }
    if (index + 1 >= plan.sandboxArguments.size || plan.sandboxArguments[index + 1] != root) {
        throw IllegalStateException("package sandbox has no matching working directory")
    }
    let lib = root + "/lib"
    arguments.add("--tmpfs"); arguments.add(lib)
    var executableBound = false
    for (file in files) {
        let destination = root + "/" + file.relativePath
        if (!file.relativePath.startsWith("lib/")) {
            if (destination != plan.resolvedExecutable || !file.executable || executableBound) {
                throw IllegalArgumentException("verified file is not the selected plugin executable")
            }
            executableBound = true
        }
        if (file.copied) {
            arguments.add("--perms"); arguments.add(if (file.executable) { "0555" } else { "0444" })
            arguments.add("--ro-bind-data")
        } else {
            arguments.add("--ro-bind-fd")
        }
        arguments.add(file.descriptor.toString()); arguments.add(destination)
    }
    if (!executableBound) { throw IllegalArgumentException("runtime layer did not bind the selected executable") }
    arguments.add("--remount-ro"); arguments.add(lib)
    arguments.add(all: plan.sandboxArguments[index..])
    arguments.toArray()
}

public func hostJavaScriptHostResourceLimits(maxOutputBytes: Int64): SandboxResourceLimits {
    SandboxResourceLimits(
        maxOutputBytes: maxOutputBytes,
        addressSpaceBytes: 4294967296,
        fileSizeBytes: 67108864,
        openFiles: 256,
        processes: 128,
        cpuSeconds: 3600
    )
}

public func hostJavascriptPluginLimitsFitHost(requested: ExecutionResourceLimits): Bool {
    let host = hostJavaScriptHostResourceLimits(
        JAVASCRIPT_EXTENSION_MAX_FRAME_BYTES * 4
    )
    hostJavascriptPluginLimitFitsHost(requested.maxOutputBytes, host.maxOutputBytes) &&
    hostJavascriptPluginLimitFitsHost(requested.addressSpaceBytes, host.addressSpaceBytes) &&
    hostJavascriptPluginLimitFitsHost(requested.fileSizeBytes, host.fileSizeBytes) &&
    hostJavascriptPluginLimitFitsHost(requested.openFiles, host.openFiles) &&
    hostJavascriptPluginLimitFitsHost(requested.processes, host.processes) &&
    hostJavascriptPluginLimitFitsHost(requested.cpuSeconds, host.cpuSeconds)
}

public func hostJavascriptPluginLimitFitsHost(requested: Int64, host: Int64): Bool {
    requested == 0 || requested >= host
}

public class HostJavaScriptPluginThreadHost {
    let threadId: String
    var host: JavaScriptExtensionHost
    let invokeLock = Mutex()
    let dataTransferLock = Mutex()
    let pinned: Bool

    init(threadId: String, host: JavaScriptExtensionHost, pinned!: Bool = false) {
        this.threadId = threadId
        this.host = host
        this.pinned = pinned
    }
}

// A query holds this connection's data-transfer mutex across begin/chunks/
// compute/download/release. The ordinary per-RPC invocation mutex is separate.
public class HostDocumentDataWorker {
    private let entry:HostJavaScriptPluginThreadHost
    public let actual:JavaScriptExtensionHost
    private var finished=false
    init(entry:HostJavaScriptPluginThreadHost,actual:JavaScriptExtensionHost){this.entry=entry;this.actual=actual}
    public func abortAndCollect():Bool{actual.requestAbort();actual.cleanupComplete}
    public func finishTransfer():Unit{if(!finished){finished=true;entry.dataTransferLock.unlock()}}
}

public class HostJavaScriptPluginGeneration {
    let extensionId: String
    public let instanceIdentity: String
    public let instanceGeneration: UInt64
    let descriptor: PluginPackageDescriptor
    let tools: Array<JavaScriptToolDescriptor>
    let commands: Array<JavaScriptCommandDescriptor>
    let views: Array<JavaScriptViewDescriptor>
    let hooks: Array<JavaScriptHookDescriptor>
    let services: Array<PluginServiceDescriptor>
    let modelProviders: Array<PluginModelProviderDescriptor>
    let contextProviders: Array<PluginContentProviderDescriptor>
    let resourceProviders: Array<PluginContentProviderDescriptor>
    let policyProviders: Array<PluginContentProviderDescriptor>
    private let hostLock = Mutex()
    private let threadHosts = ArrayList<HostJavaScriptPluginThreadHost>()
    private var nextGeneration: UInt64
    private var closing = false
    private let revocation = process.CancellationSource()
    private let registryPin: PluginRegistryExecutionPin
    private let metadataRegistry81: PluginRegistry
    private let mountDescriptorOwner159: ?HostRegistryMountDescriptor159

    init(
        descriptor: PluginPackageDescriptor,
        registryPin: PluginRegistryExecutionPin,
        metadataRegistry81: PluginRegistry,
        tools: Array<JavaScriptToolDescriptor>,
        commands: Array<JavaScriptCommandDescriptor>,
        views: Array<JavaScriptViewDescriptor>,
        hooks: Array<JavaScriptHookDescriptor>,
        nextGeneration: UInt64,
        instanceGeneration: UInt64,
        instanceIdentity: String,
        services!: Array<PluginServiceDescriptor> = [],
        modelProviders!: Array<PluginModelProviderDescriptor> = [],
        contextProviders!: Array<PluginContentProviderDescriptor> = [],
        resourceProviders!: Array<PluginContentProviderDescriptor> = [],
        policyProviders!: Array<PluginContentProviderDescriptor> = [],
        mountDescriptorOwner159!: ?HostRegistryMountDescriptor159 = None
    ) {
        this.extensionId = descriptor.namespace
        this.registryPin = registryPin
        this.metadataRegistry81 = metadataRegistry81
        this.mountDescriptorOwner159 = mountDescriptorOwner159
        this.descriptor = descriptor
        this.tools = tools
        this.commands = commands
        this.views = views
        this.hooks = hooks
        this.services = services.clone()
        this.modelProviders = modelProviders.clone()
        this.contextProviders = contextProviders.clone()
        this.resourceProviders = resourceProviders.clone()
        this.policyProviders = policyProviders.clone()
        this.nextGeneration = nextGeneration
        this.instanceGeneration = instanceGeneration
        this.instanceIdentity = instanceIdentity
    }

    func toolNames(): Array<String> {
        let names = ArrayList<String>()
        for (tool in tools) { names.add(tool.name) }
        names.toArray()
    }

    func matchesDeclarations(host: JavaScriptExtensionHost): Bool {
        let actualTools = host.tools
        let actualCommands = host.commands
        let actualViews = host.views
        let actualHooks = host.hooks
        let actualServices = host.services
        let actualProviders = host.modelProviders
        if (!samePluginContentProviders(contextProviders, host.contextProviders) ||
            !samePluginContentProviders(resourceProviders, host.resourceProviders) ||
            !samePluginContentProviders(policyProviders, host.policyProviders)) { return false }
        if (actualTools.size != tools.size || actualCommands.size != commands.size ||
            actualViews.size != views.size ||
            actualHooks.size != hooks.size || actualServices.size != services.size || actualProviders.size != modelProviders.size) { return false }
        for (index in 0..tools.size) {
            if (actualTools[index].name != tools[index].name ||
                actualTools[index].description != tools[index].description ||
                actualTools[index].inputSchemaJson != tools[index].inputSchemaJson ||
                actualTools[index].executionProfile != tools[index].executionProfile ||
                actualTools[index].inputAttachmentField != tools[index].inputAttachmentField ||
                actualTools[index].inputAttachmentMaxBytes != tools[index].inputAttachmentMaxBytes) { return false }
        }
        for (index in 0..commands.size) {
            if (actualCommands[index].name != commands[index].name ||
                actualCommands[index].description != commands[index].description) { return false }
        }
        for (index in 0..views.size) {
            if (actualViews[index].name != views[index].name ||
                actualViews[index].description != views[index].description) { return false }
        }
        for (index in 0..services.size) {
            if (actualServices[index].name != services[index].name ||
                actualServices[index].description != services[index].description ||
                actualServices[index].supportsPreparationReference != services[index].supportsPreparationReference) { return false }
        }
        for (index in 0..modelProviders.size) {
            if (actualProviders[index].name != modelProviders[index].name ||
                actualProviders[index].description != modelProviders[index].description ||
                actualProviders[index].protocol != modelProviders[index].protocol) { return false }
        }
        for (index in 0..hooks.size) {
            if (actualHooks[index].reference != hooks[index].reference) { return false }
        }
        true
    }

    func threadHost(
        threadId: String,
        launcher: JavaScriptHostProcessLauncher,
        ordinaryToolPayload!: Bool = false, providerSequence!: Bool = false, contextSequence!: Bool = false, callTimeoutMillis!: Int64 = 30000,
        singleProcessWorker!: Bool = false
    ): JavaScriptHostResult<HostJavaScriptPluginThreadHost> {
        hostLock.lock()
        try {
            if (closing) {
                return JavaScriptHostResult.Err(JavaScriptHostError(
                    "plugin.not_active", "JavaScript plugin is no longer active"
                ))
            }
            if (threadId.trimAscii() == "") {
                return JavaScriptHostResult.Err(JavaScriptHostError(
                    "extension.invocation_identity_invalid", "JavaScript plugin invocation requires a thread identity"
                ))
            }
            var selected: ?HostJavaScriptPluginThreadHost = None
            for (entry in threadHosts where entry.threadId == threadId) {
                selected = Some(entry)
                break
            }
            let entry = match (selected) {
                case Some(value) => value
                case None =>
                    if (threadHosts.size >= 64) {
                        return JavaScriptHostResult.Err(JavaScriptHostError(
                            "extension.pi_thread_limit", "Pi extension reached the 64-thread state limit"
                        ))
                    }
                    let started = startThreadHost(launcher, timeoutMillis: callTimeoutMillis, handshakeTimeoutMillis: if (callTimeoutMillis == 30000) { 0 } else { 5000 }, ordinaryToolPayload: ordinaryToolPayload, providerSequence: providerSequence, contextSequence: contextSequence, singleProcessWorker: singleProcessWorker)
                    match (started) {
                        case JavaScriptHostResult.Err(error) => return JavaScriptHostResult.Err(error)
                        case JavaScriptHostResult.Ok(value) =>
                            let added = HostJavaScriptPluginThreadHost(threadId, value)
                            threadHosts.add(added)
                            return JavaScriptHostResult.Ok(added)
                    }
            }
            if (entry.pinned) {
                return JavaScriptHostResult.Err(JavaScriptHostError("plugin.service_endpoint_required", "pinned worker requires its host selector"))
            }
            if (!entry.host.isClosed) { return JavaScriptHostResult.Ok(entry) }
            if (!entry.host.cleanupComplete) {
                entry.host.requestAbort()
                return JavaScriptHostResult.Err(JavaScriptHostError("plugin.worker_cleanup_pending",
                    "old worker cleanup must complete before replacement", cleanupHost: Some(entry.host)))
            }
            match (startThreadHost(launcher, timeoutMillis: callTimeoutMillis, handshakeTimeoutMillis: if (callTimeoutMillis == 30000) { 0 } else { 5000 }, ordinaryToolPayload: ordinaryToolPayload, providerSequence: providerSequence, contextSequence: contextSequence, singleProcessWorker: singleProcessWorker)) {
                case JavaScriptHostResult.Err(error) => JavaScriptHostResult.Err(error)
                case JavaScriptHostResult.Ok(value) =>
                    entry.host = value
                    JavaScriptHostResult.Ok(entry)
            }
        } finally {
            hostLock.unlock()
        }
    }

    private func startThreadHost(
        launcher: JavaScriptHostProcessLauncher,
        timeoutMillis!: Int64 = 30000,
        cancellation!: ?process.CancellationToken = None,
        handshakeTimeoutMillis!: Int64 = 0, serviceLimits!: ?ServiceProtocolLimits = None, payloadLimits!: ?ServicePayloadLimits = None,
        ordinaryToolPayload!: Bool = false, providerSequence!: Bool = false, contextSequence!: Bool = false,
        singleProcessWorker!: Bool = false
    ): JavaScriptHostResult<JavaScriptExtensionHost> {
        match (cancellation) {
            case Some(token) => if (token.isCancelled()) {
                return JavaScriptHostResult.Err(JavaScriptHostError("extension.cancelled", "endpoint validation was cancelled before inspection"))
            }
            case None => ()
        }
        if (descriptor.contentDigest.trimAscii() != "") {
            let packageMatches = match (registryPackageMatches81(descriptor.root, namespace: Some(descriptor.namespace),
                version: Some(descriptor.version), digest: Some(descriptor.contentDigest))) {
                case Result.Err(_) => return JavaScriptHostResult.Err(JavaScriptHostError(
                    "plugin.snapshot_stale", "Pi package no longer matches its mounted snapshot"))
                case Result.Ok(value) => value }
            if (!packageMatches) {
                return JavaScriptHostResult.Err(JavaScriptHostError(
                    "plugin.snapshot_stale", "Pi package no longer matches its mounted snapshot")) }
        }
        // This token is scoped to launch/ready only. It cannot become the
        // persistent worker's invocation ceiling or outlive the handshake.
        let handshake: ?process.CancellationSource = if (handshakeTimeoutMillis > 0) {
            Some(process.CancellationSource(parent: cancellation,
                deadlineMillis: agentUtcMillis() + handshakeTimeoutMillis))
        } else { None }
        // Native intent references name the immutable mounted generation.
        // Physical workers are isolated by their actual channels/host identity;
        // the Pi connection counter must not replace a Native binding token.
        let wireGeneration = if (descriptor.entryKind == PluginEntryKind.NativeExecutable) {
            instanceGeneration
        } else { nextGeneration }
        let result = try {
            hostStartRegistryJavaScriptHost159(descriptor, wireGeneration, launcher, registryPin,
                singleProcessWorker: singleProcessWorker,
                timeoutMillis: timeoutMillis, serviceLimits: serviceLimits, payloadLimits: payloadLimits, ordinaryToolPayload: ordinaryToolPayload, providerSequence: providerSequence, contextSequence: contextSequence, cancellation: match (handshake) {
                    case Some(source) => Some(source.token)
                    case None => cancellation
                })
        } finally { match (handshake) { case Some(source) => source.close(); case None => () } }
        let started = match (result) {
            case JavaScriptHostResult.Err(error) => return JavaScriptHostResult.Err(error)
            case JavaScriptHostResult.Ok(value) => value
        }
        if (!matchesDeclarations(started)) {
            started.close()
            return JavaScriptHostResult.Err(JavaScriptHostError(
                "plugin.registration_changed", "Pi package registrations changed after activation",
                cleanupHost: if (started.cleanupComplete && started.collectCompletedDispatchData159()) { Option<JavaScriptExtensionHost>.None } else { Some(started) }
            ))
        }
        if (descriptor.entryKind != PluginEntryKind.NativeExecutable) { nextGeneration += 1u64 }
        JavaScriptHostResult.Ok(started)
    }
    func ownedDescriptor81(): Result<OwnedPluginPackageDescriptor> {
        match (registryPin.capturedRecord()) {
            case PluginRegistryResult.Err(error) => hostRegistryOwnedError81(error)
            case PluginRegistryResult.Ok(record) => Result.Ok(record.descriptor)
        }
    }
    func registryPackageMatches81(root: String, namespace!: ?String = None, version!: ?String = None,
        digest!: ?String = None, entrypoint!: ?String = None): Result<Bool> {
        hostRegistryPackageMatches81(metadataRegistry81, root, namespace: namespace, version: version,
            digest: digest, entrypoint: entrypoint)
    }
    func isClosing(): Bool {
        let unavailable = synchronized(hostLock) { closing }
        if (unavailable) { return true }
        match (registryPin.current()) { case PluginImportResult.Err(_) => true; case PluginImportResult.Ok(_) => false }
    }
    // Passive monitoring cannot infer revocation while an actual Registry
    // writer owns the read fence. Effect admission still uses current()/enter()
    // and fails closed on that same busy result.
    func revokedForMonitoring(): Bool {
        if (synchronized(hostLock) { closing }) { return true }
        match (registryPin.current()) {
            case PluginImportResult.Ok(_) => false
            case PluginImportResult.Err(error) => error.code != "plugin.registry_busy"
        }
    }
    // Distinguishes a genuine revocation from a resource refusal that happens
    // to make the pin unenterable. `isClosing()` collapses both into `true`,
    // which downstream maps to "revoked" and hides the real cause.
    func closingCause(): ?String {
        let unavailable = synchronized(hostLock) { closing }
        if (unavailable) { return Some("plugin.instance_closed") }
        match (registryPin.current()) {
            case PluginImportResult.Ok(_) => None
            case PluginImportResult.Err(error) => Some(error.code)
        }
    }
    func enterRegistryEffect(): Result<PluginRegistryExecutionFence> {
        if (synchronized(hostLock) { closing }) { return hostPluginResourceError("plugin.instance_stale", "plugin instance is closing") }
        match (registryPin.enter()) {
            case PluginImportResult.Err(error) => hostRegistryFenceError90(descriptor, error)
            case PluginImportResult.Ok(value) => Result.Ok(value)
        }
    }

    func pinServiceHost(key: String, launcher: JavaScriptHostProcessLauncher,
        cancellation: process.CancellationToken, limits: ServiceProtocolLimits, payloadLimits: ?ServicePayloadLimits): JavaScriptHostResult<HostJavaScriptPluginThreadHost> {
        hostLock.lock()
        try {
            if (closing) { return JavaScriptHostResult.Err(JavaScriptHostError("plugin.not_active", "plugin instance was revoked")) }
            if (threadHosts.size >= 64) {
                return JavaScriptHostResult.Err(JavaScriptHostError("extension.pi_thread_limit", "plugin reached its 64-worker limit"))
            }
            // No lookup/replacement: each explicit pin gets a fresh worker.
            // Explicit operator profiles can retain a finite long call window.
            // Startup, actual call, canonical root and lease deadlines still clamp it.
            match (startThreadHost(launcher, timeoutMillis: max(120000, limits.callTimeoutMillis), cancellation: Some(cancellation),
                handshakeTimeoutMillis: 5000, serviceLimits: if (limits.isExplicit) { Some(limits) } else { Option<ServiceProtocolLimits>.None }, payloadLimits: payloadLimits)) {
                case JavaScriptHostResult.Err(error) => JavaScriptHostResult.Err(error)
                case JavaScriptHostResult.Ok(host) =>
                    let entry = HostJavaScriptPluginThreadHost(key, host, pinned: true)
                    threadHosts.add(entry)
                    JavaScriptHostResult.Ok(entry)
            }
        } finally { hostLock.unlock() }
    }

    func idleUnpinnedWorkerCandidates159(): Array<(HostJavaScriptPluginThreadHost, JavaScriptExtensionHost)> {
        hostLock.lock()
        try {
            if (closing || descriptor.entryKind != PluginEntryKind.NativeExecutable) { return [] }
            let items = ArrayList<(HostJavaScriptPluginThreadHost, JavaScriptExtensionHost)>()
            for (entry in threadHosts where !entry.pinned) {
                items.add((entry, entry.host))
            }
            items.toArray()
        } finally { hostLock.unlock() }
    }

    func removeReturnedCliWorker180(entry: HostJavaScriptPluginThreadHost, worker: JavaScriptExtensionHost): Unit {
        synchronized(hostLock) {
            if (!entry.pinned && refEq(entry.host, worker) && worker.cleanupComplete) {
                for (index in 0..threadHosts.size where refEq(threadHosts[index], entry)) {
                    threadHosts.remove(at: index)
                    break
                }
            }
        }
    }

    func releasePinnedHost(entry: HostJavaScriptPluginThreadHost): Unit {
        hostLock.lock()
        try {
            if (!entry.pinned || !entry.host.cleanupComplete) { return }
            for (index in 0..threadHosts.size where refEq(threadHosts[index], entry)) {
                threadHosts.remove(at: index)
                break
            }
        } finally { hostLock.unlock() }
    }

    // Launch has already consumed a worker reservation. Retain its failed
    // cleanup in the same owner collection even if disable won the race.
    func retainFailedPinnedHost(key: String, worker: JavaScriptExtensionHost): HostJavaScriptPluginThreadHost {
        let entry = HostJavaScriptPluginThreadHost(key, worker, pinned: true)
        hostLock.lock()
        try { threadHosts.add(entry) } finally { hostLock.unlock() }
        entry
    }

    func invocationCancellation(deadlineMillis: Int64): ?process.CancellationSource {
        hostLock.lock()
        try {
            if (closing) { return None }
            Some(revocation.child(deadlineMillis: deadlineMillis))
        } finally {
            hostLock.unlock()
        }
    }

    // process4cj deliberately changes a child cause to Parent. Recognize only
    // the captured invocation child of this actual closing generation, with
    // the exact original owner message and timestamp retained by that bridge.
    func invocationRevocationCause(child: process.CancellationToken): ?process.CancellationCause {
        if (!isClosing()) { return None }
        let original = match (revocation.token.cause()) {
            case Some(value) => value
            case None => return None
        }
        let propagated = match (child.cause()) {
            case Some(value) => value
            case None => return None
        }
        match (original.kind) {
            case process.CancellationKind.Explicit => ()
            case _ => return None
        }
        match (propagated.kind) {
            case process.CancellationKind.Parent => ()
            case _ => return None
        }
        if (original.code != "extension.cancelled" || propagated.code != "process.parent_cancelled" ||
            propagated.message != original.message || propagated.occurredAtMillis != original.occurredAtMillis) {
            return None
        }
        Some(original)
    }

    // Capture only the same original generation/child bridge used to classify
    // this actual process response. This is execution evidence, not authority.
    func executionCancellationEvidence(context: ToolInvocationContext, prepared: PreparedToolInvocation,
        child: process.CancellationToken, error: AgentError): ?ToolExecutionCancellationEvidence {
        let cause = match (invocationRevocationCause(child)) { case Some(value) => value; case None => return None }
        if (error.kind != AgentErrorKind.Cancelled || error.code != cause.code || error.message != cause.message) { return None }
        observeToolExecutionCancellation(context, prepared, error, borrowProcessCancellationToken(revocation.token))
    }

    func observeRevocation(callback: () -> Unit): Result<process.CancellationRegistration> {
        hostLock.lock()
        let unavailable = try { closing } finally { hostLock.unlock() }
        if (unavailable) {
            return hostPluginResourceError("plugin.not_active", "plugin generation was revoked")
        }
        // Registration runs an already-cancelled callback immediately, closing
        // the race between the state check above and generation disposal.
        Result.Ok(revocation.token.onCancel({ _ => callback() }))
    }

    func observeRevocationReturning180(callback:()->Unit):Result<process.CancellationRegistration>{
        hostLock.lock();let unavailable=try{closing}finally{hostLock.unlock()}
        if(unavailable){return hostPluginResourceError("plugin.not_active","plugin generation was revoked")}
        Result.Ok(revocation.token.onCancelReturning159({_=>callback()}))
    }

    func beginClose(): Unit {
        hostLock.lock(); try { closing = true } finally { hostLock.unlock() }
    }

    func closeHosts(): Array<JavaScriptExtensionHost> {
        hostLock.lock()
        let activeHosts = try {
            closing = true
            threadHosts.toArray()
        } finally {
            hostLock.unlock()
        }
        // This source belongs to the actual closing plugin generation.
        let _ = revocation.cancel(cause: Some(process.CancellationCause(
            process.CancellationKind.Explicit, "extension.cancelled",
            "plugin generation was revoked", occurredAtMillis: agentUtcMillis()
        )))
        for (entry in activeHosts) {
            if (entry.pinned) { entry.host.requestAbort() }
            else { entry.host.close() }
        }
        revocation.close()
        registryPin.close()
        match (mountDescriptorOwner159) { case Some(owner) => owner.returnedMountFrame159(); case None => () }
        activeHosts.map { entry => entry.host }
    }
}

// One stack-local observation per executor invocation; no native/Run owner.
class HostToolExecutionCancellationObservation {
    private let context: ToolInvocationContext
    private let prepared: PreparedToolInvocation
    private var evidence: ?ToolExecutionCancellationEvidence = None
    init(context: ToolInvocationContext, prepared: PreparedToolInvocation) {
        this.context = context; this.prepared = prepared
    }
    func record(identity: JavaScriptHostInvocationIdentity, generation: HostJavaScriptPluginGeneration,
        child: process.CancellationToken, error: AgentError): Unit {
        let sameCall = prepared.textEquals(PreparedMetadataText.CallId, identity.callId)
        if (identity.threadId != context.sessionId.value || identity.runId != context.runId.value ||
            identity.epoch != context.epoch || identity.operationId != prepared.operationId.value || !sameCall) { return }
        evidence = generation.executionCancellationEvidence(context, prepared, child, error)
    }
    func outcome(result: Result<ToolResult>): ToolExecutionOutcome {
        ToolExecutionOutcome(result, cancellationEvidence: evidence)
    }
}

public class HostJavaScriptPluginToolExecutor <: ToolExecutor & OwnedToolExecutor & OwnedPersistedToolResultObserver & ToolApprovalPlanValidator {
    public func validateFrozenApprovalPlan(_: ToolInvocationContext, _: ToolCall, plan: NormalizedOperationPlan): Result<Unit> {
        host.validateFrozenReadViewPlan(plan, extensionId, toolName, instanceGeneration)
    }
    private let host: HostJavaScriptPluginHost
    private let extensionId: String
    private let toolName: String
    private let instanceGeneration: UInt64
    private let serviceRuntime: ?HostJavaScriptPluginServiceRuntime
    // Factory-selected DATA protocol only; all original profile/Source and
    // permission checks remain mandatory in the actual invocation below.
    private let closedPlainDataOnly204: Bool

    public init(
        host: HostJavaScriptPluginHost,
        extensionId: String,
        toolName: String
    ) {
        this.host = host
        this.extensionId = extensionId.trimAscii()
        this.toolName = toolName.trimAscii()
        this.instanceGeneration = host.instanceGeneration(this.extensionId)
        this.serviceRuntime = None
        this.closedPlainDataOnly204 = false
    }

    public init(
        host: HostJavaScriptPluginHost,
        extensionId: String,
        toolName: String,
        serviceRuntime!: ?HostJavaScriptPluginServiceRuntime,
        expectedInstanceGeneration!: UInt64 = 0u64,
        closedPlainDataOnly204!: Bool = false
    ) {
        this.host = host
        this.extensionId = extensionId.trimAscii()
        this.toolName = toolName.trimAscii()
        this.instanceGeneration = if (expectedInstanceGeneration == 0u64) {
            host.instanceGeneration(this.extensionId)
        } else { expectedInstanceGeneration }
        this.serviceRuntime = serviceRuntime
        this.closedPlainDataOnly204 = closedPlainDataOnly204
    }

    public func acquireHandoffLease(context: ToolInvocationContext, prepared: PreparedToolInvocation): Result<ToolExecutionHandoffLease> {
        match (context.cancellation.check()) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
        if (pluginPrimitivePlanService111(prepared.operationPlan) != "") {
            let binding = match (prepared.operationPlan.canonicalArguments.field("host_plan")) {
                case Some(hostPlan) => hostPlan.field("binding")
                case None => prepared.operationPlan.canonicalArguments.field("binding")
            }
            let expectedDigest = match (binding) {
                case Some(value) => httpIntentText(value, "configuration_digest")
                case None => ""
            }
            if (expectedDigest != "") {
                match (host.validateMountedPrimitiveDigest191(extensionId, toolName, instanceGeneration, expectedDigest)) {
                    case Result.Err(error) => return Result.Err(error)
                    case Result.Ok(_) => ()
                }
            }
        }
        match (host.enterRegistryEffect(extensionId, instanceGeneration)) {
            case Result.Err(error) => Result.Err(error)
            case Result.Ok(value) => Result<ToolExecutionHandoffLease>.Ok(HostRegistryToolHandoffLease(value))
        }
    }

    public func execute(
        context: ToolInvocationContext,
        prepared: PreparedToolInvocation
    ): Result<ToolResult> {
        executeActual(context, prepared)
    }

    // The mounted Catalog retains this exact executor object. Pipeline
    // independently owns original Source/admission and terminal SQL proof;
    // no Native completion, descriptor or output lease supplies authority.
    // This executor has no persisted-result observer side effect. The real
    // canonical consumer owns held; this explicit NOP retains no item/alias.
    // Old ordinary afterPersisted and owned factory selections stay exact.
    public func afterOwnedResultPersisted(context:ToolInvocationContext,
        held:OwnedCanonicalThreadItemAliasCustody):Result<Unit>{
        let _=context;let _=held;Result<Unit>.Ok(())
    }

    // Ordinary canonical results only. The separate owned Memory observer
    // keeps its original contract; this callback never borrows owned payloads.
    public func afterResultPersisted(context:ToolInvocationContext,result:ToolResult):Result<Unit> {
        host.primitiveParentResultPersisted111(context,result)
    }

    public func executeOwned(context:ToolInvocationContext,parent:PreparedToolInvocation,
        control:OwnedToolExecutionControl):Result<OwnedToolExecutionProgress>{
        if(serviceRuntime.isNone() || instanceGeneration==0u64){
            return hostPluginResourceError("plugin.live_executor_unbound","actual mounted document broker and generation are required")}
        hostExecutePluginLivePolicyParent(host,extensionId,toolName,instanceGeneration,context,parent,control)
    }
    // Unused migration forwarders. Actual canonical carrier/oracles must
    // authorize switching the old owned methods to these explicit entries.
    // Unused creator only. Registering this distinct typed executor still
    // requires the original descriptor/Source/Host registry path; no current
    // factory is switched and the old methods below remain byte exact.
    func preparedLiveMemoryExecutor332():Result<ToolExecutor>{
        if(serviceRuntime.isNone() || instanceGeneration==0u64){
            return hostPluginResourceError("plugin.live_executor_unbound","actual mounted broker and generation are required")}
        Result<ToolExecutor>.Ok(HostLivePreparedPhaseExecutor332(this,host,extensionId,toolName,instanceGeneration))
    }
    public func executeOwnedLiveMemory312(context:ToolInvocationContext,parent:PreparedToolInvocation,
        control:OwnedToolExecutionControl):Result<OwnedToolExecutionProgress>{
        if(serviceRuntime.isNone() || instanceGeneration==0u64){
            return hostPluginResourceError("plugin.live_executor_unbound","actual mounted broker and generation are required")}
        hostExecutePluginLivePolicyParent312(host,extensionId,toolName,instanceGeneration,context,parent,control)
    }
    public func resumeOwnedLiveMemory312(context:ToolInvocationContext,pending:OwnedToolExecutionContinuation,
        decision:ApprovalDecision,control:OwnedToolExecutionControl):Result<OwnedToolExecutionProgress>{
        if(serviceRuntime.isNone() || instanceGeneration==0u64){
            return hostPluginResourceError("plugin.live_executor_unbound","actual mounted broker and generation are required")}
        hostResumePluginLivePolicyParent312(host,extensionId,toolName,instanceGeneration,context,pending,decision,control)
    }

    public func rejectOwned(context:ToolInvocationContext,parent:PreparedToolInvocation,
        decision:ApprovalDecision,control:OwnedToolExecutionControl):Result<OwnedToolExecutionProgress>{
        if(serviceRuntime.isNone() || instanceGeneration==0u64){
            return hostPluginResourceError("plugin.live_executor_unbound","actual mounted document broker and generation are required")}
        hostRejectPluginLivePolicyParent(host,extensionId,toolName,instanceGeneration,context,parent,decision,control)
    }
    public func resumeOwned(context:ToolInvocationContext,pending:OwnedToolExecutionContinuation,
        decision:ApprovalDecision,control:OwnedToolExecutionControl):Result<OwnedToolExecutionProgress>{
        // This initial entry successor creates no pending mutation custody.
        // A subsequent child driver must recover its actual private retained
        // object through pending.withClaimedCustody, never reconstruct it
        // from history or execute the original Parent again.
        let _=context;let _=pending;let _=decision;let _=control
        hostPluginResourceError("plugin.live_parent_driver_unavailable","this executor has no retained child-driver owner for the claimed continuation")
    }

    public func executeObserved(context: ToolInvocationContext, prepared: PreparedToolInvocation): ToolExecutionOutcome {
        let observation = HostToolExecutionCancellationObservation(context, prepared)
        let result = executeActual(context, prepared, executionObservation: Some(observation))
        observation.outcome(result)
    }

    private func executeActual(
        context: ToolInvocationContext,
        prepared: PreparedToolInvocation,
        executionObservation!: ?HostToolExecutionCancellationObservation = None
    ): Result<ToolResult> {
        if (closedPlainDataOnly204) { return executePlainDataOnly204(context, prepared, executionObservation) }
        if (hostWorkflowTaskDataSelected204(host, extensionId, toolName, instanceGeneration)) {
            return prepared.withOperationPlan204({ plan =>
                executeTaskActualFrame204(context, prepared, executionObservation, plan) })
        }
        executeLegacyActualFrame204(context, prepared, executionObservation: executionObservation)
    }
    private func executePlainDataOnly204(context: ToolInvocationContext, prepared: PreparedToolInvocation,
        observation: ?HostToolExecutionCancellationObservation): Result<ToolResult> {
        // Retain an actual independent metadata consumer for the observer and
        // Native/timer helper. A typed Err alone never acknowledges this loan.
        let metadata = prepared.retainMetadataConsumer204()
        let frame = HostPlainDataOnlyFrame204()
        let result = prepared.withOperationPlan204({ plan =>
            executePlainDataOnlyInputFrame204(context, prepared, observation, plan, frame) })
        if (!frame.nativeAttempted || (frame.nativeReturned && frame.nativeSucceeded && frame.observerReturned && frame.awaitReturned)) {
            let input = frame.detachReturnedInput204()
            match (input) { case Some(value) => value.closeUnpublished151(); case None => () }
            match (metadata) { case Some(value) => value.returnConsumerFrame204(); case None => () }
        }
        result
    }
    private func executePlainDataOnlyInputFrame204(context: ToolInvocationContext, prepared: PreparedToolInvocation,
        observation: ?HostToolExecutionCancellationObservation, plan: NormalizedOperationPlan,
        frame: HostPlainDataOnlyFrame204): Result<ToolResult> {
        if (isPluginLivePolicyParentPlan(plan)) {
            return hostPluginResourceError("plugin.live_owned_entry_required", "live Parent requires the actual typed owned Pipeline entry") }
        if (instanceGeneration == 0u64) { return Result.Err(AgentError(AgentErrorKind.RecoveryRequired,
            "plugin.instance_unbound", "plugin executor was not bound to an active instance")) }
        if (context.cancellation.isCancelled()) { return Result.Err(AgentError(AgentErrorKind.Cancelled,
            "extension.cancelled", "JavaScript plugin invocation was cancelled")) }
        if (context.epoch < 1) { return Result.Err(AgentError(AgentErrorKind.Protocol,
            "extension.invocation_identity_invalid", "JavaScript plugin invocation requires the active run epoch")) }
        match (host.ordinaryPlainDataOnlyFrame204(context, plan, prepared, extensionId, toolName, instanceGeneration)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
        match (host.plainDataOnlyReadViewFrame204(plan, extensionId, toolName, instanceGeneration)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
        // The validated plain input has no host_plan/context fact. Therefore
        // the original input-attachment predicate is exactly false here.
        let input = match (hostCopyPlainDataOnlyInput204(host, extensionId, instanceGeneration, prepared, plan.canonicalArguments)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        frame.input = Some(input)
        let result = [None<Result<ToolResult>>]
        input.payment.withValue151({ arguments => result[0] = Some(executePlainDataOnlyNativeFrame204(
            context, prepared, observation, plan, arguments, input.identity, frame)) })
        result[0].getOrThrow()
    }
    private func executePlainDataOnlyNativeFrame204(context: ToolInvocationContext, prepared: PreparedToolInvocation,
        observation: ?HostToolExecutionCancellationObservation, plan: NormalizedOperationPlan,
        arguments: AgentValue, copiedIdentity: String, frame: HostPlainDataOnlyFrame204): Result<ToolResult> {
        let observer = HostJavaScriptPluginInvocationObserver(context, prepared, None<HostJavaScriptPluginServiceBroker>)
        let identity = JavaScriptHostInvocationIdentity(threadId: context.sessionId.value, runId: context.runId.value,
            epoch: context.epoch, operationId: prepared.operationId.value, callId: copiedIdentity)
        let result = executePlainDataOnlyObservedFrame204(context, prepared, observation, plan,
            arguments, identity, observer, frame)
        frame.observerReturned = observer.returnOwnedInvocationFrame159().isOk()
        result
    }
    private func executePlainDataOnlyObservedFrame204(context: ToolInvocationContext, prepared: PreparedToolInvocation,
        observation: ?HostToolExecutionCancellationObservation, plan: NormalizedOperationPlan,
        arguments: AgentValue, identity: JavaScriptHostInvocationIdentity,
        observer: HostJavaScriptPluginInvocationObserver, frame: HostPlainDataOnlyFrame204): Result<ToolResult> {
        match (observer.prepareOwnedAwait166()) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
        try {
            let workingDirectory = if (context.cwd.trimAscii() == "") { context.workspaceRoot } else { context.cwd }
            frame.nativeAttempted = true
            let outcome = host.invokeObserved(extensionId, toolName, stringifyUnifiedJson(arguments), identity: identity,
                cancellation: context.cancellation, cwd: workingDirectory, hasUI: false,
                processLimits: context.budget.budget().processLimits, observer: Some(observer), expectedInstanceGeneration: instanceGeneration,
                authorityScope: "data-only:" + extensionId + ":" + plan.implementation.toolVersion + ":" +
                    plan.implementation.implementationFingerprint, executionObservation: observation)
            // invoke's real synchronous read/timer/Future helper has returned.
            // Ordinary errors remain conservatively paid; no status grants ACK.
            frame.nativeReturned = true
            frame.nativeSucceeded = outcome.isOk()
            try {
                match (observer.finishReadonly()) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
                match (observer.finishChild111()) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
                match (observer.finishDocument()) {
                    case Result.Err(error) =>
                        match (outcome) { case Result.Err(original) => if (original.kind == AgentErrorKind.Cancelled && context.cancellation.isCancelled()) { return Result.Err(original) }
                            case Result.Ok(_) => () }
                        return Result.Err(error)
                    case Result.Ok(_) => () }
                let value = match (outcome) { case Result.Err(error) => return Result.Err(error); case Result.Ok(actual) => actual }
                match (host.ordinaryPlainDataOnlyFrame204(context, plan, prepared, extensionId, toolName, instanceGeneration)) {
                    case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
                let copied = match (hostCopyPlainDataOnlyResult204(host, extensionId, instanceGeneration,
                    identity.callId, value.value, value.isError)) { case Result.Err(error) => return Result.Err(error); case Result.Ok(actual) => actual }
                var transferred = false
                try {
                    match (context.outputSink.emit(ToolOutputChunk(copied.callId,
                        if (copied.isError) { ToolOutputChannel.Stderr } else { ToolOutputChannel.Stdout }, stringifyUnifiedJson(copied.output)))) {
                        case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
                    transferred = true
                    Result.Ok(copied)
                } finally { if (!transferred) { copied.releasePayload() } }
            } finally { match (outcome) { case Result.Ok(value) => value.releasePayload(); case Result.Err(_) => () } }
        } finally { frame.awaitReturned = observer.retireOwnedAwait166().isOk() }
    }

    private func executeTaskActualFrame204(context: ToolInvocationContext, prepared: PreparedToolInvocation,
        executionObservation: ?HostToolExecutionCancellationObservation, plan: NormalizedOperationPlan): Result<ToolResult> {
        if(isPluginLivePolicyParentPlan(plan)){
            return hostPluginResourceError("plugin.live_owned_entry_required","live Parent requires the actual typed owned Pipeline entry")}
        if (instanceGeneration == 0u64) {
            return Result.Err(AgentError(
                AgentErrorKind.RecoveryRequired,
                "plugin.instance_unbound",
                "plugin executor was not bound to an active instance"
            ))
        }
        if (context.cancellation.isCancelled()) {
            return Result.Err(AgentError(
                AgentErrorKind.Cancelled,
                "extension.cancelled",
                "JavaScript plugin invocation was cancelled"
            ))
        }
        if (context.epoch < 1) {
            return Result.Err(AgentError(
                AgentErrorKind.Protocol,
                "extension.invocation_identity_invalid",
                "JavaScript plugin invocation requires the active run epoch"
            ))
        }

        match (hostChildInvocationPlanFrame204(host, context, prepared, extensionId, toolName, instanceGeneration, plan)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
        let configuration = match (host.primitiveConfiguration111(extensionId, toolName, instanceGeneration)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(Some(value)) => value
            case Result.Ok(None) => return hostPluginResourceError("child.profile_missing", "operator primitive selection is absent") }
        let input = try { copyHostTaskInvocationInput204(configuration, plan) }
            catch (_: LogicalJsonPayloadError) { return Result.Err(AgentError(AgentErrorKind.BudgetExceeded,
                "extension.payload_capacity", "Task invocation input cannot fit the original shared payload capacity")) }
        let call = try { prepared.withCallInput({ view => configuration.copyTaskCallIdentity(view) }) }
            catch (_: LogicalJsonPayloadError) {
                let _ = input.retireAfterCompleteTaskFrame()
                return Result.Err(AgentError(AgentErrorKind.BudgetExceeded, "extension.payload_capacity",
                    "Task call identity cannot fit the original shared payload capacity"))
            } catch (error: Exception) { let _ = input.retireAfterCompleteTaskFrame(); throw error }
        let returned = [false]
        try { input.withData({ arguments => executeTaskInputFrame204(context, prepared, executionObservation, plan, call, arguments, returned) }) }
        finally { if (returned[0]) { let _ = input.retireAfterCompleteTaskFrame() } }
    }
    private func wirePayloadLimits(shape: FrozenToolPayloadShape): Result<?OrdinaryToolPayloadLimits> {
        match (shape) {
            case FrozenToolPayloadShape.Unselected => Result.Ok(None<OrdinaryToolPayloadLimits>)
            case FrozenToolPayloadShape.Rejected => hostPluginResourceError("plugin.tool_payload_selection_invalid",
                "ordinary payload selection requires the exact available native Tool")
            case FrozenToolPayloadShape.Limits(input, result, response, message) =>
                Result.Ok(Some(OrdinaryToolPayloadLimits(toolName, maxInputBytes: input, maxResultBytes: result,
                    maxServiceResponseBytes: response, maxMessageBytes: message)))
        }
    }
    private func executeTaskInputFrame204(context: ToolInvocationContext, prepared: PreparedToolInvocation,
        executionObservation: ?HostToolExecutionCancellationObservation, plan: NormalizedOperationPlan, call: HostTaskCallIdentity,
        invocationArguments: AgentValue, returned: Array<Bool>): Result<ToolResult> {
        let toolPayload = match (wirePayloadLimits(FrozenToolPayloadShape.inspect(plan, toolName))) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value
        }
        let identity = JavaScriptHostInvocationIdentity(
            threadId: context.sessionId.value,
            runId: context.runId.value,
            epoch: context.epoch,
            operationId: prepared.operationId.value,
            callId: call.callId
        )
        let profile = match (host.toolExecutionProfile(extensionId, toolName, instanceGeneration)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        let dataOnly = profile == PluginToolExecutionProfile.DataOnly
        let preparedCompletion152 = isFrozenPluginPreparedCompletion152(plan)
        let observer: HostJavaScriptPluginInvocationObserver = if (dataOnly || preparedCompletion152) {
            // Denies every service request. No raw or ordinary broker fallback.
            HostJavaScriptPluginInvocationObserver(context, prepared, Option<HostJavaScriptPluginServiceBroker>.None)
        } else { match (serviceRuntime) {
            case Some(runtime) => runtime.observerTaskFrame204(context, prepared,
                HostPluginServiceIdentity(host, extensionId, instanceGeneration), plan, call)
            case None => HostJavaScriptPluginInvocationObserver(context, prepared, Option<HostJavaScriptPluginServiceBroker>.None)
        } }
        let result = executeObservedTaskInvocationFrame204(context, prepared, executionObservation, plan, call,
            invocationArguments, toolPayload, identity, dataOnly, preparedCompletion152, observer)
        // The entire actual Native/service callback/timer/output/Future helper
        // has returned. Failed Future retirement keeps the broker paid.
        returned[0] = observer.returnOwnedInvocationFrame159().isOk()
        result
    }
    private func executeLegacyActualFrame204(
        context: ToolInvocationContext,
        prepared: PreparedToolInvocation,
        executionObservation!: ?HostToolExecutionCancellationObservation = None
    ): Result<ToolResult> {
        if(prepared.matchesFrozenPlan(FrozenPluginPlanRule.LivePolicyParent)){
            return hostPluginResourceError("plugin.live_owned_entry_required","live Parent requires the actual typed owned Pipeline entry")}
        if (instanceGeneration == 0u64) {
            return Result.Err(AgentError(
                AgentErrorKind.RecoveryRequired,
                "plugin.instance_unbound",
                "plugin executor was not bound to an active instance"
            ))
        }
        if (context.cancellation.isCancelled()) {
            return Result.Err(AgentError(
                AgentErrorKind.Cancelled,
                "extension.cancelled",
                "JavaScript plugin invocation was cancelled"
            ))
        }
        if (context.epoch < 1) {
            return Result.Err(AgentError(
                AgentErrorKind.Protocol,
                "extension.invocation_identity_invalid",
                "JavaScript plugin invocation requires the active run epoch"
            ))
        }
        let invocationArguments = match (host.ordinaryToolInput(context, prepared, extensionId, toolName, instanceGeneration)) {
            case Result.Ok(value) => value; case Result.Err(error) => return Result.Err(error)
        }
        let toolPayload = match (wirePayloadLimits(prepared.ordinaryPayloadShape(toolName))) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value
        }
        let identity = JavaScriptHostInvocationIdentity(
            threadId: context.sessionId.value,
            runId: context.runId.value,
            epoch: context.epoch,
            operationId: prepared.operationId.value,
            callId: prepared.call.callId
        )
        let profile = match (host.toolExecutionProfile(extensionId, toolName, instanceGeneration)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        let dataOnly = profile == PluginToolExecutionProfile.DataOnly
        let preparedCompletion152 = prepared.matchesFrozenPlan(FrozenPluginPlanRule.PreparedCompletion)
        let observer: HostJavaScriptPluginInvocationObserver = if (dataOnly || preparedCompletion152) {
            // Denies every service request. No raw or ordinary broker fallback.
            HostJavaScriptPluginInvocationObserver(context, prepared, Option<HostJavaScriptPluginServiceBroker>.None)
        } else { match (serviceRuntime) {
            case Some(runtime) => runtime.observer(context, prepared,
                identity: Some(HostPluginServiceIdentity(host, extensionId, instanceGeneration)))
            case None => HostJavaScriptPluginInvocationObserver(context, prepared, Option<HostJavaScriptPluginServiceBroker>.None)
        } }
        let result = executeObservedInvocationFrame159(context, prepared, executionObservation,
            invocationArguments, toolPayload, identity, dataOnly, preparedCompletion152, observer)
        // The entire actual Native/service callback/timer/output/Future helper
        // has returned. Failed Future retirement keeps the broker paid.
        let _ = observer.returnOwnedInvocationFrame159()
        result
    }
    private func executeObservedTaskInvocationFrame204(context: ToolInvocationContext,
        prepared: PreparedToolInvocation, executionObservation: ?HostToolExecutionCancellationObservation,
        plan: NormalizedOperationPlan, call: HostTaskCallIdentity, invocationArguments: AgentValue, toolPayload: ?OrdinaryToolPayloadLimits,
        identity: JavaScriptHostInvocationIdentity, dataOnly: Bool, preparedCompletion152: Bool,
        observer: HostJavaScriptPluginInvocationObserver): Result<ToolResult> {
        if (FrozenPluginPlanRule.DocumentPayloadProtocol.matches(plan)) {
            return hostExecuteFrozenDocument(host,extensionId,toolName,instanceGeneration,context,prepared,observer)
        }
        try {
            match(observer.prepareOwnedAwait166()){case Result.Err(error)=>return Result.Err(error);case Result.Ok(_)=>()}
        let hasUI = if (dataOnly || preparedCompletion152) { false } else { match (serviceRuntime) {
            case Some(runtime) => runtime.hasUI(context.sessionId)
            case None => false
        } }
        let workingDirectory = if (context.cwd.trimAscii() == "") {
            context.workspaceRoot
        } else {
            context.cwd
        }
        let readViewWindow = match (host.readViewInvocationWindow(context, prepared, extensionId, toolName, instanceGeneration)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        let attachment: ?HostToolInputAttachmentSession = if (!isFrozenReadonlyDelegationParentPlan(plan)) {
            None<HostToolInputAttachmentSession>
        } else { match (host.prepareToolInputAttachment(context, prepared, extensionId, toolName, instanceGeneration)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value } }
        let outcome = try { host.invokeObserved(
            extensionId,
            toolName,
            stringifyUnifiedJson(invocationArguments),
            identity: identity,
            cancellation: context.cancellation,
            cwd: workingDirectory,
            hasUI: hasUI,
            processLimits: context.budget.budget().processLimits,
            finiteReadViewWindow: readViewWindow,
            observer: Some(observer),
            expectedInstanceGeneration: instanceGeneration,
            authorityScope: if (dataOnly) { "data-only:" + extensionId + ":" +
                plan.implementation.toolVersion + ":" +
                plan.implementation.implementationFingerprint } else {
                hostPluginInvocationAuthorityScope(context) },
            toolPayloadLimits: toolPayload,
            documentToolPayload: toolPayload.isSome() && isFrozenPluginDocumentParentPlan(plan),
            processWorker: workflowProcessPlan180(extensionId, toolName, plan),
            observationBinding: processObservationBinding(plan),
            executionObservation: executionObservation,
            inputAttachment: match (attachment) { case Some(value) => value.descriptor(); case None => Option<AgentValue>.None },
            inputAttachmentCurrent: match (attachment) { case Some(value) => Some({ => value.validate() }); case None => Option<() -> Result<Unit>>.None }
        ) } catch (error: Exception) {
            match (attachment) { case Some(owner) => owner.abort(); case None => () }; throw error
        }
        var transferred = false
        try {
            match (observer.finishReadonly()) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
            match (observer.finishChild111()) { case Result.Err(error) =>
                return Result.Err(error); case Result.Ok(_) => () }
        match (observer.finishDocument()) { case Result.Err(error) =>
            match (outcome) {
                case Result.Ok(_) => ()
                case Result.Err(original) => if (original.kind == AgentErrorKind.Cancelled && context.cancellation.isCancelled()) {
                    return Result.Err(original) }
            }
            return Result.Err(error)
            case Result.Ok(_) => () }
            match (outcome) {
                case Result.Err(error) => Result.Err(error)
                case Result.Ok(value) =>
                    match (hostChildInvocationPlanFrame204(host, context, prepared, extensionId, toolName, instanceGeneration, plan)) {
                        case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => ()
                    }
                    match (attachment) { case Some(owner) => match (owner.validate()) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }; case None => () }
                    if (preparedCompletion152) {
                        match (hostVerifyTaskPreparedCompletionFrame204(host, extensionId, toolName, instanceGeneration,
                            context, prepared, plan, value.value, value.isError)) {
                            case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
                    }
                    match (observer.finishSchedulerBudget()) {
                        case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
                    let owned=match(observer.retainOwnedAwaitResult166(call.callId,value.value,value.isError)){
                        case Result.Err(error)=>return Result.Err(error);case Result.Ok(item)=>item}
                    match(owned){case Some(copy)=>
                        var copyReturned=false
                        try{
                            // The independent copy and this encoded output
                            // helper are prepaid before real emission. No raw
                            // ordinary Native result is relabeled as a lease.
                            match(context.outputSink.emit(ToolOutputChunk(call.callId,
                                if(copy.isError){ToolOutputChannel.Stderr}else{ToolOutputChannel.Stdout},stringifyUnifiedJson(copy.output)))){
                                case Result.Err(error)=>return Result.Err(error);case Result.Ok(_)=>()}
                            let result=if(toolPayload.isSome() || attachment.isSome()){
                                ToolResult(call.callId,copy.output,isError:copy.isError,payloadLease:Some(ToolResultPayloadLease({=>
                                    copy.releasePayload();value.releasePayload()
                                    match(attachment){case Some(owner)=>owner.acknowledge();case None=>()}})))}else{copy}
                            match(attachment){case Some(owner)=>owner.returned();case None=>()}
                            transferred=toolPayload.isSome() || attachment.isSome();copyReturned=true
                            return Result.Ok(result)
                        }finally{if(!copyReturned){copy.releasePayload()}}
                        case None=>()}
                    match (context.outputSink.emit(ToolOutputChunk(call.callId,
                        if (value.isError) { ToolOutputChannel.Stderr } else { ToolOutputChannel.Stdout }, stringifyUnifiedJson(value.value)))) {
                        case Result.Err(error) => Result.Err(error)
                        case Result.Ok(_) =>
                            let result = ToolResult(call.callId, value.value, isError: value.isError,
                                payloadLease: if (toolPayload.isSome() || attachment.isSome() || preparedCompletion152) { Some(ToolResultPayloadLease({ =>
                                    value.releasePayload(); match (attachment) { case Some(owner) => owner.acknowledge(); case None => () } })) } else { Option<ToolResultPayloadLease>.None })
                            match (attachment) { case Some(owner) => owner.returned(); case None => () }
                            transferred = toolPayload.isSome() || attachment.isSome() || preparedCompletion152
                            Result.Ok(result)
                    }
            }
        } finally {
            if (!transferred) { match (outcome) { case Result.Ok(value) => value.releasePayload(); case _ => () }
                match (attachment) { case Some(owner) => owner.abort(); case None => () } }
        }
        } finally {
            // After complete Native worker/transport/output/copy frames. A
            // failed retirement retains the actual paid controller debt.
            let _ = observer.retireOwnedAwait166()
        }
    }
    private func executeObservedInvocationFrame159(context: ToolInvocationContext,
        prepared: PreparedToolInvocation, executionObservation: ?HostToolExecutionCancellationObservation,
        invocationArguments: AgentValue, toolPayload: ?OrdinaryToolPayloadLimits,
        identity: JavaScriptHostInvocationIdentity, dataOnly: Bool, preparedCompletion152: Bool,
        observer: HostJavaScriptPluginInvocationObserver): Result<ToolResult> {
        if (prepared.matchesFrozenPlan(FrozenPluginPlanRule.DocumentPayloadProtocol)) {
            return hostExecuteFrozenDocument(host,extensionId,toolName,instanceGeneration,context,prepared,observer)
        }
        try {
            match(observer.prepareOwnedAwait166()){case Result.Err(error)=>return Result.Err(error);case Result.Ok(_)=>()}
        let hasUI = if (dataOnly || preparedCompletion152) { false } else { match (serviceRuntime) {
            case Some(runtime) => runtime.hasUI(context.sessionId)
            case None => false
        } }
        let workingDirectory = if (context.cwd.trimAscii() == "") {
            context.workspaceRoot
        } else {
            context.cwd
        }
        let readViewWindow = match (host.readViewInvocationWindow(context, prepared, extensionId, toolName, instanceGeneration)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        let attachment: ?HostToolInputAttachmentSession = match (host.prepareToolInputAttachment(context, prepared, extensionId, toolName, instanceGeneration)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        let outcome = try { host.invokeObserved(
            extensionId,
            toolName,
            stringifyUnifiedJson(invocationArguments),
            identity: identity,
            cancellation: context.cancellation,
            cwd: workingDirectory,
            hasUI: hasUI,
            processLimits: context.budget.budget().processLimits,
            finiteReadViewWindow: readViewWindow,
            observer: Some(observer),
            expectedInstanceGeneration: instanceGeneration,
            authorityScope: if (dataOnly) { "data-only:" + extensionId + ":" +
                prepared.operationPlan.implementation.toolVersion + ":" +
                prepared.operationPlan.implementation.implementationFingerprint } else {
                hostPluginInvocationAuthorityScope(context) },
            toolPayloadLimits: toolPayload,
            documentToolPayload: toolPayload.isSome() && prepared.matchesFrozenPlan(FrozenPluginPlanRule.DocumentParent),
            processWorker: isWorkflowProcessTool180(extensionId, toolName) &&
                prepared.matchesFrozenPlan(FrozenPluginPlanRule.PrimitiveChildParent) &&
                workflowProcessPlan180(extensionId, toolName, prepared.operationPlan),
            observationBinding: if (prepared.matchesFrozenPlan(FrozenPluginPlanRule.PrimitiveChildParent)) {
                processObservationBinding(prepared.operationPlan)
            } else { None<AgentValue> },
            executionObservation: executionObservation,
            inputAttachment: match (attachment) { case Some(value) => value.descriptor(); case None => Option<AgentValue>.None },
            inputAttachmentCurrent: match (attachment) { case Some(value) => Some({ => value.validate() }); case None => Option<() -> Result<Unit>>.None }
        ) } catch (error: Exception) {
            match (attachment) { case Some(owner) => owner.abort(); case None => () }; throw error
        }
        var transferred = false
        try {
            match (observer.finishReadonly()) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
            match (observer.finishChild111()) { case Result.Err(error) =>
                return Result.Err(error); case Result.Ok(_) => () }
        match (observer.finishDocument()) { case Result.Err(error) =>
            match (outcome) {
                case Result.Ok(_) => ()
                case Result.Err(original) => if (original.kind == AgentErrorKind.Cancelled && context.cancellation.isCancelled()) {
                    return Result.Err(original) }
            }
            return Result.Err(error)
            case Result.Ok(_) => () }
            match (outcome) {
                case Result.Err(error) => Result.Err(error)
                case Result.Ok(value) =>
                    match (host.checkOrdinaryToolInput(context, prepared, extensionId, toolName, instanceGeneration)) {
                        case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => ()
                    }
                    match (attachment) { case Some(owner) => match (owner.validate()) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }; case None => () }
                    if (preparedCompletion152) {
                        match (hostVerifyPreparedCompletion152(host, extensionId, toolName, instanceGeneration,
                            context, prepared, value.value, value.isError)) {
                            case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
                    }
                    match (observer.finishSchedulerBudget()) {
                        case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
                    let owned=match(observer.retainOwnedAwaitResult166(prepared.call.callId,value.value,value.isError)){
                        case Result.Err(error)=>return Result.Err(error);case Result.Ok(item)=>item}
                    match(owned){case Some(copy)=>
                        var copyReturned=false
                        try{
                            // The independent copy and this encoded output
                            // helper are prepaid before real emission. No raw
                            // ordinary Native result is relabeled as a lease.
                            match(context.outputSink.emit(ToolOutputChunk(prepared.call.callId,
                                if(copy.isError){ToolOutputChannel.Stderr}else{ToolOutputChannel.Stdout},stringifyUnifiedJson(copy.output)))){
                                case Result.Err(error)=>return Result.Err(error);case Result.Ok(_)=>()}
                            let result=if(toolPayload.isSome() || attachment.isSome()){
                                ToolResult(prepared.call.callId,copy.output,isError:copy.isError,payloadLease:Some(ToolResultPayloadLease({=>
                                    copy.releasePayload();value.releasePayload()
                                    match(attachment){case Some(owner)=>owner.acknowledge();case None=>()}})))}else{copy}
                            match(attachment){case Some(owner)=>owner.returned();case None=>()}
                            transferred=toolPayload.isSome() || attachment.isSome();copyReturned=true
                            return Result.Ok(result)
                        }finally{if(!copyReturned){copy.releasePayload()}}
                        case None=>()}
                    match (context.outputSink.emit(ToolOutputChunk(prepared.call.callId,
                        if (value.isError) { ToolOutputChannel.Stderr } else { ToolOutputChannel.Stdout }, stringifyUnifiedJson(value.value)))) {
                        case Result.Err(error) => Result.Err(error)
                        case Result.Ok(_) =>
                            let result = ToolResult(prepared.call.callId, value.value, isError: value.isError,
                                payloadLease: if (toolPayload.isSome() || attachment.isSome() || preparedCompletion152) { Some(ToolResultPayloadLease({ =>
                                    value.releasePayload(); match (attachment) { case Some(owner) => owner.acknowledge(); case None => () } })) } else { Option<ToolResultPayloadLease>.None })
                            match (attachment) { case Some(owner) => owner.returned(); case None => () }
                            transferred = toolPayload.isSome() || attachment.isSome() || preparedCompletion152
                            Result.Ok(result)
                    }
            }
        } finally {
            if (!transferred) { match (outcome) { case Result.Ok(value) => value.releasePayload(); case _ => () }
                match (attachment) { case Some(owner) => owner.abort(); case None => () } }
        }
        } finally {
            // After complete Native worker/transport/output/copy frames. A
            // failed retirement retains the actual paid controller debt.
            let _ = observer.retireOwnedAwait166()
        }
    }
    public func cancel(runId: RunId): Result<Unit> {
        let _ = runId
        Result.Ok(())
    }
}
func isWorkflowProcessTool180(namespace: String, tool: String): Bool {
    namespace == "axyndra:workflow" && (tool == "hub_process" || tool == "hub_process_read")
}

private func statelessNativeInvocation(namespace: String, tool: String, kind: String): Bool {
    match (namespace) {
        case "axyndra:ast" => kind == "tool" && tool == "ast_grep"
        case "axyndra:memory" =>
            ((kind == "prepare" || kind == "tool") && (tool == "retain" || tool == "recall" || tool == "reflect" ||
                tool == "memory_edit" || tool == "learn" || tool == "manage_skill" || tool == "memory_context")) ||
            (kind == "provider" && (tool == "prepare_document" || tool == "prepare_window_document")) ||
            (kind == "context_provider" && (tool == "memory_context" || tool == "prepare_window_context"))
        case "axyndra:program" => kind == "tool" && tool == "run"
        case "axyndra:shell-readonly" => (kind == "prepare" || kind == "tool") && tool == "exec"
        case "axyndra:workflow" =>
            (kind == "provider" && (tool == "propose" || tool == "prepare_child" || tool == "prepare_document")) ||
            ((kind == "prepare" || kind == "tool") && (tool == "hub" || tool == "goal" || tool == "todo")) ||
            (kind == "command" && (tool == "goal" || tool == "todo")) ||
            (kind == "context_provider" && tool == "goal_context")
        case "axyndra:workspace" =>
            (kind == "prepare" || kind == "tool") && (tool == "read" || tool == "grep" || tool == "glob")
        case _ => false
    }
}

private func workflowProcessPlan180(namespace: String, tool: String, plan: NormalizedOperationPlan): Bool {
    if (!isWorkflowProcessTool180(namespace, tool) || !isFrozenPluginChildParent111(plan)) { return false }
    let service = pluginPrimitivePlanService111(plan)
    service == "process.service" || service == "process.observe"
}

private func permitsObservationPayload197(config: HostPrimitiveConfiguration111, tool: String): Bool {
    config.permitsService(tool, "process.observe") || config.permitsService(tool, "peer.send")
}

private func processObservationBinding(plan: NormalizedOperationPlan): ?AgentValue {
    let service = pluginPrimitivePlanService111(plan)
    if (!isFrozenPluginChildParent111(plan) || (service != "process.observe" && service != "peer.send")) {
        return None
    }
    plan.canonicalArguments.field("host_plan").getOrThrow().field("binding")
}

private func processObservationPayloadSelection(config: HostPrimitiveConfiguration111,
    descriptor: PluginPackageDescriptor, tools: Array<String>, tool: String, limits: ?OrdinaryToolPayloadLimits): Result<String> {
    match (config.validateCurrent()) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
    let selected = match (limits) { case None => return Result.Ok(""); case Some(value) => value }
    if (descriptor.entryKind == PluginEntryKind.NativeExecutable && tools.contains(tool) && selected.contribution == tool) {
        for (entry in descriptor.contributions where entry.kind == PluginContributionKind.Tool && entry.name == tool) {
            return Result.Ok("process.observe:" + config.digest + ":" + modelPolicySha256Text(canonicalAgentValue(selected.value())))
        }
    }
    hostPluginResourceError("plugin.tool_payload_selection_invalid", "process observation requires its exact available native Tool")
}

public func hostPluginInvocationAuthorityScope(context: ToolInvocationContext): String {
    managedInvocationAuthorityScope(context)
}
// An allocation choice, not invocation authority. Only the actual ordinary
// Tool path can select it, after matching the current operator configuration
// to the frozen invocation profile and the inspected/ready contribution.
public func hostOrdinaryToolPayloadSelection(settingsRoot: String, descriptor: PluginPackageDescriptor,
    availableTools: Array<String>, kind: String, tool: String, limits: ?OrdinaryToolPayloadLimits, document!: Bool = false): Result<String> {
    let requested = match (limits) { case None => return Result.Ok(""); case Some(value) => value }
    var declared = false
    for (entry in descriptor.contributions where entry.kind == PluginContributionKind.Tool && entry.name == tool) { declared = true }
    if (descriptor.entryKind != PluginEntryKind.NativeExecutable ||
        (kind != "tool" && !(kind == "prepare" && descriptor.requestedCapabilities.contains("process.readview") && !document)) ||
        !declared || !availableTools.contains(tool) || requested.contribution != tool) {
        return hostPluginResourceError("plugin.tool_payload_selection_invalid", "ordinary payload selection requires the exact available native Tool") }
    // The caller selects this source from the actual frozen parent plan;
    // a package capability never redirects an unrelated ordinary contribution.
    if (document) {
        if (!descriptor.requestedCapabilities.contains("document.store")) {
            return hostPluginResourceError("plugin.tool_payload_selection_invalid", "document allocation requires the actual document Tool path") }
        let config = match (loadHostPluginDocumentConfiguration(settingsRoot, descriptor.namespace, descriptor.contentDigest)) {
            case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
        let selected = match (config.toolPayloadLimits(tool)) { case Some(value) => value
            case None => return hostPluginResourceError("plugin.tool_payload_selection_invalid", "operator has not selected this exact document Tool profile") }
        if (canonicalAgentValue(selected.value()) != canonicalAgentValue(requested.value())) {
            return hostPluginResourceError("plugin.tool_payload_selection_invalid", "document Tool profile changed after preparation") }
        match (config.validateCurrent()) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
        return Result.Ok("document:" + config.digest + ":" + modelPolicySha256Text(canonicalAgentValue(selected.value())))
    }
    let config = match (loadHostPluginHttpConfiguration(settingsRoot, descriptor.namespace, descriptor.contentDigest)) {
        case Result.Err(error) => return Result.Err(error); case Result.Ok(value) => value }
    let selected = match (config.toolPayloadLimits(tool)) { case Some(value) => value
        case None => return hostPluginResourceError("plugin.tool_payload_selection_invalid", "operator has not selected this ordinary Tool payload profile") }
    if (canonicalAgentValue(selected.value()) != canonicalAgentValue(requested.value())) {
        return hostPluginResourceError("plugin.tool_payload_selection_invalid", "ordinary Tool payload profile changed after preparation") }
    match (config.stillCurrent()) { case Result.Err(error) => return Result.Err(error); case Result.Ok(_) => () }
    // A previous unprofiled worker, or another contribution/configuration, must
    // not be reused for a newly negotiated transfer. Existing owners retain
    // their normal bounded cleanup and generation cancellation responsibilities.
    Result.Ok(config.digest + ":" + modelPolicySha256Text(canonicalAgentValue(selected.value())))
}
public func hostStartJavaScriptHost(
    descriptor: PluginPackageDescriptor,
    generation: UInt64,
    launcher: JavaScriptHostProcessLauncher,
    timeoutMillis!: Int64 = 30000,
    cancellation!: ?process.CancellationToken = None, serviceLimits!: ?ServiceProtocolLimits = None, payloadLimits!: ?ServicePayloadLimits = None,
    ordinaryToolPayload!: Bool = false, providerSequence!: Bool = false, contextSequence!: Bool = false,
    dispatchFence!: ?JavaScriptHostDispatchFence = None
): JavaScriptHostResult<JavaScriptExtensionHost> {
    var contentPayload = false
    if (descriptor.entryKind == PluginEntryKind.NativeExecutable) {
        for (item in descriptor.contributions where item.kind == PluginContributionKind.ContextProvider ||
            item.kind == PluginContributionKind.ResourceProvider || item.kind == PluginContributionKind.Provider ||
            item.kind == PluginContributionKind.View) { contentPayload = true }
    }
    startJavaScriptExtensionHostWithLauncher(JavaScriptHostLaunchRequest(
        descriptor.root,
        descriptor.entrypoint,
        runtime: "node",
        profile: if (descriptor.entryKind == PluginEntryKind.NativeExecutable) {
            JavaScriptHostLaunchProfile.NativeExecutable
        } else {
            JavaScriptHostLaunchProfile.PiV0871
        },
        extensionId: descriptor.id,
        extensionVersion: descriptor.version,
        generation: generation,
        defaultTimeoutMillis: timeoutMillis,
        maxFrameBytes: match (serviceLimits) { case Some(value) => value.maxFrameBytes; case None => JAVASCRIPT_EXTENSION_MAX_FRAME_BYTES },
        serviceLimits: serviceLimits, payloadLimits: payloadLimits,
        contentPayload: contentPayload,
        ordinaryToolPayload: ordinaryToolPayload, providerSequence: providerSequence, contextSequence: contextSequence,
        grantedCapabilities: [],
        enforceNodePermissions: true,
        contributions: descriptor.contributions
    ), launcher, cancellation: cancellation, dispatchFence: dispatchFence)
}
public func hostJavascriptPluginAgentError(error: JavaScriptHostError): AgentError {
    let kind = if (error.code == "extension.cancelled") {
        AgentErrorKind.Cancelled
    } else if (error.code == "extension.invocation_timeout" ||
        error.code == "extension.handshake_timeout") {
        AgentErrorKind.Timeout
    } else if (error.code == "extension.permission_denied") {
        AgentErrorKind.PermissionDenied
    } else if (error.code.startsWith("sandbox.") ||
        error.code.startsWith("extension.sandbox_")) {
        AgentErrorKind.Configuration
    } else {
        AgentErrorKind.Protocol
    }
    AgentError(kind, error.code, error.message)
}
public func hostJavascriptPluginDecodeValue(
    source: String,
    maxBytes!: Int64 = 1048576, decodedData180!: ?LogicalJsonOwnerReservation = None<LogicalJsonOwnerReservation>
): Result<AgentValue> {
    try {
        match (decodedData180) {
            case Some(paid) =>
                if (source.size <= maxBytes) {
                    if (source.size > (Int64.Max - 1114112) / 12) { throw LogicalJsonPayloadError("decoded ingress invoice overflow") }
                    paid.ensureRetainedPeak(1114112 + source.size * 12)
                    let nodes = logicalJsonNodeCount(source)
                    if (nodes > (Int64.Max - 1114112 - source.size * 12) / 512) { throw LogicalJsonPayloadError("decoded ingress DOM invoice overflow") }
                    paid.ensureRetainedPeak(1114112 + source.size * 12 + nodes * 512)
                }
            case None => ()
        }

        Result.Ok(parseUnifiedJson(source, maxBytes: maxBytes))
    } catch (error: JsonException) {
        Result.Err(AgentError(
            AgentErrorKind.Protocol,
            "value.invalid_json",
            error.message
        ))
    }
}

public func hostJavascriptPluginError<T>(code: String, message: String): Result<T> {
    Result.Err(hostJavascriptPluginAgentError(JavaScriptHostError(code, message)))
}

// This identifier is part of the immutable executor binding, not a capability
// or a ModelLane registration ID. If its live instance is gone, a later mount
// must not impersonate it; historical pending calls remain unavailable.
public func hostNewPluginInstanceIdentity(): Result<String> {
    let bytes = Array<Byte>(32, repeat: 0)
    try { process.fillSecureRandom(bytes) }
    catch (_: Exception) {
        return hostPluginResourceError("plugin.instance_entropy_unavailable", "cannot create a plugin instance identity")
    }
    let digits = "0123456789abcdef".toArray()
    let encoded = ArrayList<Byte>()
    for (byte in bytes) {
        let value = UInt8(byte)
        encoded.add(digits[Int64((value >> 4) & 0x0f)])
        encoded.add(digits[Int64(value & 0x0f)])
    }
    Result.Ok(String.fromUtf8(encoded.toArray()))
}
