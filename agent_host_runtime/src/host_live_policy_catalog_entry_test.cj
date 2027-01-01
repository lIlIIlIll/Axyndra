package agent_host_runtime

import agent_domain.*
import tool_runtime.*
import oros.json.*
import json_support.*
import std.unittest.*
import std.unittest.testmacro.*

@Test
class HostLivePolicyCatalogEntryTests {
    @TestCase
    func actualMountedExecutorKeepsItsOwnedObjectIdentity(){
        let host=HostJavaScriptPluginHost({path=>HostLocalReadTargetInspector(path)})
        try{
            let actual=HostJavaScriptPluginToolExecutor(host,"axyndra:memory","recall")
            let entry=ToolCatalogRegistration(ToolDescriptor(ModelToolDefinition("plugin.axyndra:memory.recall",
                "actual mounted executor",objectValue([])),Capability(CapabilityKind.ExtensionInvoke,resource:"axyndra:memory")),actual)
            let owned=entry.executor as OwnedToolExecutor
            @Expect(owned.isSome(),true)
            let objectIdentity=owned.getOrThrow() as Object
            @Expect(objectIdentity.isSome(),true)
            @Expect(refEq(actual,objectIdentity.getOrThrow()),true)
            let catalog=ToolCatalog()
            @Expect(catalog.registerBatch([entry]).isOk(),true)
            @Expect(catalog.publishedDescriptor("plugin.axyndra:memory.recall").isSome(),true)
        }finally{let _=host.close()}
    }
    @TestCase
    func actualResolverKeepsLiveParentMutationAndOldReadonlySeparate(){
        let host=HostJavaScriptPluginHost({path=>HostLocalReadTargetInspector(path)})
        try{
            let actual=HostJavaScriptPluginToolExecutor(host,"axyndra:memory","recall")
            let catalog=ToolCatalog()
            let selected=ToolDescriptor(ModelToolDefinition("plugin.axyndra:memory.recall","live",objectValue([])),
                Capability(CapabilityKind.ExtensionInvoke,resource:"axyndra:memory"),sideEffecting:true,
                neverReplay:true,sideEffectResolver:Some({call=>true}))
            let old=ToolDescriptor(ModelToolDefinition("plugin.old.recall","old",objectValue([])),
                Capability(CapabilityKind.ExtensionInvoke,resource:"old"),sideEffecting:true,
                sideEffectResolver:Some({call=>false}))
            @Expect(catalog.registerBatch([ToolCatalogRegistration(selected,actual),ToolCatalogRegistration(old,actual)]).isOk(),true)
            @Expect(catalog.isReadOnly(ToolCall("live-call","plugin.axyndra:memory.recall",objectValue([]))),false)
            @Expect(catalog.isReadOnly(ToolCall("old-call","plugin.old.recall",objectValue([]))),true)
        }finally{let _=host.close()}
    }
    @TestCase
    func initialRejectedParentUsesOriginalBlankReasonError(){
        let call=ToolCall("original-parent","plugin.axyndra:memory.retain",objectValue([]))
        let error=hostLivePolicyParentUserRejection(call,ApprovalDecision.RejectWithReason(" "))
        @Expect(error.kind,AgentErrorKind.PermissionDenied)
        @Expect(error.code,"tool.approval_rejected")
        @Expect(error.message,"user rejected the pending tool operation")
        @Expect(error.fields.size,1)
        @Expect(error.fields[0].value,call.name)
    }
    @TestCase
    func initialRejectedParentPreservesOriginalCompleteReasonAndOutput(){
        let call=ToolCall("original-parent","plugin.axyndra:memory.retain",objectValue([]))
        let error=hostLivePolicyParentUserRejection(call,ApprovalDecision.RejectWithReason("保留原说明 "))
        @Expect(error.message,"user rejected the pending tool operation: 保留原说明 ")
        @Expect(error.fields.size,2)
        @Expect(error.fields[1].value,"保留原说明 ")
        let result=recoverableToolResult(call.callId,error,receiptId:"actual-parent-operation")
        @Expect(result.callId,call.callId)
        @Expect(result.receiptId,"actual-parent-operation")
        @Expect(result.isError,true)
        @Expect(result.output.field("error").getOrThrow().text,error.code)
    }
    @TestCase
    func readViewOutputStaysPaidUntilResultRelease(): Unit {
        let budget = LogicalJsonOwnerBudget(maximumCharged: 16777216)
        let work = budget.acquire(1)
        let exports = work.deriveRetainedLease()
        let result = try {
            withToolResolverInput(ToolCall("read", "read", objectValue([])), { source =>
                let fields = HostReadViewWorkerFields(source, work, exports)
                let before = work.retainedCustodyUsage113()[0]
                let output = fields.reserveOutput(131072)
                @Expect(work.retainedCustodyUsage113()[0] - before, 131072 * 8 + 1024)
                var denied = false
                try { fields.reserveOutput(2097152).close() } catch (_: LogicalJsonPayloadError) { denied = true }
                @Expect(denied)
                ToolResult("read", objectValue([]), payloadLease: Some(ToolResultPayloadLease({ => output.close() })))
            })
        } finally { exports.close(); work.close() }
        @Expect(budget.usage()[1], 16777216)
        result.releasePayload()
        @Expect(budget.usage()[1], 0)
    }

    @TestCase
    func copiedReadViewFieldsSumEqualValuesAndRejectRevokedSource(): Unit {
        let budget = LogicalJsonOwnerBudget(maximumCharged: 33554432)
        let root = budget.acquire(1); let local = root.deriveRetainedLease(); let exports = root.deriveRetainedLease()
        try {
            let call = ToolCall("same-id", "same-id", objectValue([]))
            let (fields, first, second) = withToolResolverInput(call, { source =>
                let worker = HostReadViewWorkerFields(source, local, exports)
                let before = root.retainedCustodyUsage113()[0]
                let a = worker.text(ToolResolverText.CallId); let b = worker.text(ToolResolverText.Name)
                @Expect(root.retainedCustodyUsage113()[0] - before, 2 * (1024 + 8 * a.size))
                let pressure = root.deriveRetainedLease()
                try {
                    let state = root.retainedCustodyUsage113()
                    pressure.ensureRetainedPeak(budget.capacity() - budget.usage()[1] + state[1] - state[0])
                    @Expect(budget.usage()[1], budget.capacity())
                    var denied = false
                    try { let _ = worker.text(ToolResolverText.CallId, external: true) }
                    catch (_: HostReadViewMetadataCapacity) { denied = true }
                    @Expect(denied); @Expect(!worker.published)
                } finally { pressure.close() }
                @Expect(worker.text(ToolResolverText.Name), "same-id")
                (worker, a, b)
            })
            @Expect(first, "same-id"); @Expect(second, "same-id"); @Expect(!fields.published)
            var stale = false
            try { let _ = fields.text(ToolResolverText.CallId) } catch (_: IllegalStateException) { stale = true }
            @Expect(stale)
        } finally { exports.close(); local.close(); root.close() }
        @Expect(budget.usage()[1], 0)
    }
}
