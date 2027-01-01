package agent_product

import agent_plugin_registry

import agent_domain.*
import agent_extension_runtime.*
import agent_store.*
import persistence_runtime.SqliteRunRepository
import tool_runtime.*
import std.collection.*
import std.convert.*
import std.env.*
import std.fs.*
import std.time.*
import std.unittest.*
import std.unittest.testmacro.*
import oros.json.*
import json_support.*

// Compose the original real package/Product fixture. No Prepared, Root,
// ModelDecision, installed worker, channel, permission or Receipt is forged.
// The independent owned wire peer leaves all original fixture bytes intact.
let OWNED_DAP_PRIMARY_ENV = "AXYNDRA_OWNED_DAP_PRIMARY_ADAPTER"
let OWNED_DAP_SECONDARY_ENV = "AXYNDRA_OWNED_DAP_SECONDARY_ADAPTER"

class OwnedDapProductFixture {
    let actual:DapProductFixture
    init(approval!:ApprovalMode=ApprovalMode.Yolo,multiple!:Bool=false,payload!:Bool=false,mode!:String="normal",selectedMaximum!:Int64=0){
        let opened=DapProductFixture(approval:approval,payload:payload)
        try{
            let peer=Path(getVariable("AXYNDRA_DAP_TEST_SERVER").getOrThrow()).parent.join("dap_owned_peer.py").toString()
            File.writeTo(opened.files.external+"/dap-peer.py",File.readFrom(peer))
            let configuration=parseUnifiedJson(String.fromUtf8(File.readFrom(opened.files.settings+"/plugins/lifecycle.json")),maxBytes:131072)
            let plugin=configuration.field("plugins").getOrThrow().items[0]
            let service=plugin.field("services").getOrThrow().items[0]
            service.put("arguments",listValue([textValue("-u"),textValue(opened.files.external+"/dap-peer.py"),textValue(opened.transcript),textValue("primary"),textValue(mode)]))
            // `environment` binds a process variable to the NAME of a host
            // variable whose value is resolved at launch, not to a literal
            // (see plugin_process_environment_test). Declaring the literal
            // here made every owned DAP case fail inside bindService with an
            // empty-message lookup error, reported only as
            // plugin.lifecycle_configuration_invalid.
            setVariable(OWNED_DAP_PRIMARY_ENV, "primary")
            service.put("environment",objectValue([ValueField("DAP_SELECTED_ADAPTER",textValue(OWNED_DAP_PRIMARY_ENV))]))
            let business=objectValue([ValueField("transport",textValue("managed_channel_owned")),
                ValueField("adapter",textValue("fixture")),ValueField("launch",objectValue([])),ValueField("attach",objectValue([]))])
            if(multiple){
                let secondary=parseUnifiedJson(stringifyUnifiedJson(service))
                secondary.put("id",textValue("secondary"))
                secondary.put("arguments",listValue([textValue("-u"),textValue(opened.files.external+"/dap-peer.py"),textValue(opened.transcript),textValue("secondary"),textValue(mode)]))
                setVariable(OWNED_DAP_SECONDARY_ENV, "secondary")
                secondary.put("environment",objectValue([ValueField("DAP_SELECTED_ADAPTER",textValue(OWNED_DAP_SECONDARY_ENV))]))
                if(selectedMaximum>0){secondary.put("max_instances",integerValue(selectedMaximum))}
                plugin.put("services",listValue([service,secondary]))
                business.put("managed_process_services",listValue([textValue("stdio"),textValue("secondary")]))
                business.put("adapters",objectValue([
                    ValueField("primary",objectValue([ValueField("service_id",textValue("stdio")),
                        ValueField("fileTypes",listValue([textValue(".txt")])),ValueField("launchDefaults",objectValue([])),ValueField("attachDefaults",objectValue([]))])),
                    ValueField("secondary",objectValue([ValueField("service_id",textValue("secondary")),
                        ValueField("fileTypes",listValue([textValue(".py")])),ValueField("launchDefaults",objectValue([])),ValueField("attachDefaults",objectValue([]))]))]))
            }
            plugin.put("configuration",business);opened.files.write(configuration)
            actual=opened
        }catch(error:Exception){opened.close();throw error}
    }
    func name():String{actual.name("debug")}
    func startSucceeded(thread: String): Bool {
        let result = managedCompleted(actual.start(thread))
        try { !result.isError } finally { result.releasePayload() }
    }
    func input(action:String,fields!:Array<ValueField>=[]):AgentValue{
        let values=ArrayList<ValueField>([ValueField("action",textValue(action))]);values.add(all:fields);objectValue(values.toArray())
    }
    func call(thread:String,id:String,input:AgentValue):ToolResult{managedCompleted(actual.call(thread,id,"debug",input,maxCalls:32))}
    func launch(thread:String,id:String,adapter!:String=""):ToolResult{
        let fields=ArrayList<ValueField>([ValueField("program",textValue(actual.files.workspace+"/main.py")),ValueField("timeout",integerValue(5))])
        if(adapter!=""){fields.add(ValueField("adapter",textValue(adapter)))}
        call(thread,id,input("launch",fields:fields.toArray()))
    }
    func receipts(tool:String,outcome!:String="completed"):Int64{
        let rows=actual.database.query("SELECT COUNT(*) FROM operation_receipts r JOIN operation_effect_records e ON e.operation_id=r.operation_id WHERE e.tool_id=? AND r.outcome=?",
            [SqlParameter.Text(tool),SqlParameter.Text(outcome)])
        Int64.parse(rows[0].required(0))
    }
    func childPlans(id:String):Array<AgentValue>{
        let result=ArrayList<AgentValue>()
        for(row in actual.database.query("SELECT normalized_plan FROM operation_effect_records WHERE tool_id IN ('host.process.channel.owned.write','host.process.channel.owned.spawn','host.process.channel.owned.close')")){
            let plan=decodeStoredValue(row.required(0));let arguments=plan.field("arguments").getOrThrow()
            if(lifecycleText(arguments,"request_key").startsWith("managed-channel:"+id+":")){result.add(plan)}}
        result.toArray()
    }
    func canonical(thread:String,id:String,error:Bool):AgentValue{
        for(item in SqliteThreadCommitSink(actual.database).loadThread(ThreadId(thread)).items){
            match(item.content){case ThreadItemContent.ToolResult(call,_,_,output,isError)=>
                if(call.value==id){if(isError!=error){throw IllegalStateException("owned DAP canonical error changed")};return output}
                case _=>()}}
        throw IllegalStateException("owned DAP canonical output missing")
    }
    func visible(thread:String):Bool{
        for(definition in actual.product.tools(threadId:Some(ThreadId(thread))) where definition.name==name()){return true};false
    }
    func parsedPeerResponse(command:String):AgentValue{
        var result:?AgentValue=None<AgentValue>
        let deadline=MonoTime.now()+Duration.second*5
        while(result.isNone() && MonoTime.now()<deadline){
            for(item in actual.observed() where lifecycleText(item,"type")=="fixture_response"){
                let response=item.field("response").getOrThrow()
                if(lifecycleText(response,"command")==command){
                    if(result.isSome()){throw IllegalStateException("unique whole adapter response required")};result=Some(response)}}
            if(result.isNone()){sleep(Duration.millisecond*5)}}
        result.getOrThrow()
    }
    func released():Bool{
        for(status in actual.product.pluginServiceStatuses() where !status.field("cleanup_acknowledged").getOrThrow().asBool()){return false};true
    }
    func stop(thread:String):Unit{
        lifecycleTestRequire(actual.product.stopPluginService(SessionId(thread),productRegistryCopyText83(actual.record.descriptor.copyText(PluginDescriptorText.Namespace)),"stdio"))
        let deadline=MonoTime.now()+Duration.second*10
        while(!released() && MonoTime.now()<deadline){sleep(Duration.millisecond*10)}
        if(!released()){throw IllegalStateException("actual owned service physical cleanup ACK missing")}
        @Expect(!visible(thread))
    }
    func close():Unit{actual.close()}
    func approvedCommand(plan:AgentValue):String{
        let operation=plan.field("arguments").getOrThrow().field("operation").getOrThrow()
        if(lifecycleText(operation,"kind")!="write"){return lifecycleText(operation,"kind")}
        let encoded=lifecycleText(operation,"bytes_hex")
        for(command in ["initialize","launch","configurationDone","stackTrace"]){
            if(encoded.contains(serviceObservationHex(("\"command\":\""+command+"\"").toArray()))){return command}}
        throw IllegalStateException("an actual approved launch phase was not identified")
    }
}

@Test
class PluginDapOwnedHostedTests {
    private func pendingAdapter(f: OwnedDapProductFixture, thread: String): (ApplicationSession, OperationId) {
        @Expect(f.startSucceeded(thread))
        let session = f.actual.product.applicationSession(sessionId: Some(SessionId(thread)))
        session.setThinking(ThinkingLevel.Off)
        f.actual.product.fixtureProbe.getOrThrow().enqueueToolCallReply("nested-review", f.name(),
            f.input("launch", fields: [ValueField("program", textValue(f.actual.files.workspace + "/main.py")),
                ValueField("timeout", integerValue(5))]))
        lifecycleTestRequire(session.submit("Review the adapter without launching it."))
        let parent = session.approval().getOrThrow().operationId
        lifecycleTestRequire(session.decide(parent.value, ApprovalDecision.Approve))
        @Expect(session.approval().getOrThrow().toolName, HOST_MANAGED_CHANNEL_SPAWN_TOOL)
        (session, parent)
    }

    @TestCase
    func lostAdapterResponseCannotReplayAnApprovedWrite(): Unit {
        let f = OwnedDapProductFixture(approval: ApprovalMode.AlwaysAsk, mode: "lost_initialize_response")
        let thread = "dap-child-no-replay"
        try {
            let (session, parent) = pendingAdapter(f, thread)
            let spawnReview = session.approval().getOrThrow()
            lifecycleTestRequire(session.decide(spawnReview.operationId.value, ApprovalDecision.Approve))
            let write = session.approval().getOrThrow()
            @Expect(write.toolName, HOST_MANAGED_CHANNEL_WRITE_TOOL)
            let result = session.decide(write.operationId.value, ApprovalDecision.Approve)
            @Expect(result.isError())
            @Expect(result.error().getOrThrow().kind, AgentErrorKind.RecoveryRequired)
            f.actual.awaitCommand("initialize", 1)
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL), 1)
            @Expect(f.receipts(f.name()), 0)
            let run = f.actual.database.query("SELECT run_id FROM operations WHERE id=?",
                [SqlParameter.Text(parent.value)])[0].required(0)
            let before = ownedDapEpochLedger(f.actual.database, run)
            @Expect(session.decide(write.operationId.value, ApprovalDecision.Approve).isError())
            @Expect(session.decide(parent.value, ApprovalDecision.Approve).isError())
            @Expect(ownedDapEpochLedger(f.actual.database, run), before)
            @Expect(f.actual.commandCount("initialize"), 1)
            @Expect(f.actual.commandCount("launch"), 0)
            @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM audit_events WHERE kind='managed_channel_actual_terminal_v1'"), 0)
        } finally { f.close() }
    }

    @TestCase
    func revokedNestedAdapterCannotSpawnOnLateApproval(): Unit {
        let f = OwnedDapProductFixture(approval: ApprovalMode.AlwaysAsk)
        let thread = "dap-child-revoked"
        try {
            let (session, _) = pendingAdapter(f, thread)
            let child = session.approval().getOrThrow()
            f.stop(thread)
            @Expect(session.decide(child.operationId.value, ApprovalDecision.Approve).isError())
            @Expect(f.actual.observed().size, 0)
            @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM audit_events WHERE kind='operation_execution_handoff' " +
                "AND operation_id IN (SELECT operation_id FROM derived_operation_admissions)"), 0)
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_SPAWN_TOOL), 0)
        } finally { f.close() }
    }

    @TestCase
    func productRestartCannotRecreateAWaitingAdapterFromItsSavedDecision(): Unit {
        let f = OwnedDapProductFixture(approval: ApprovalMode.AlwaysAsk)
        let thread = "dap-child-reopen"
        try {
            let (session, _) = pendingAdapter(f, thread)
            let child = session.approval().getOrThrow()
            let row = f.actual.database.query("SELECT run_id FROM operations WHERE id=?",
                [SqlParameter.Text(child.operationId.value)])[0]
            let run = row.required(0)
            let before = ownedDapEpochLedger(f.actual.database, run)
            lifecycleTestRequire(f.actual.product.close())
            let files = f.actual.files
            let reopened = lifecycleTestRequire(openProduct(config: ProductConfig(workspaceRoot: files.workspace,
                settingsRoot: files.settings, stateRoot: files.root + "/state", fixture: true,
                approvalMode: ApprovalMode.AlwaysAsk, asyncEnabled: false)))
            try {
                let restored = reopened.applicationSession(sessionId: Some(SessionId(thread)))
                let result = restored.decide(child.operationId.value, ApprovalDecision.Approve)
                @Expect(result.isError())
                @Expect(result.error().getOrThrow().kind, AgentErrorKind.RecoveryRequired)
                @Expect(f.actual.observed().size, 0)
                @Expect(f.receipts(HOST_MANAGED_CHANNEL_SPAWN_TOOL), 0)
                @Expect(ownedDapEpochLedger(f.actual.database, run), before)
                @Expect(f.actual.database.query("SELECT 1 FROM approval_decisions WHERE operation_id=?",
                    [SqlParameter.Text(child.operationId.value)]).size, 0)
            } finally { lifecycleTestRequire(reopened.close()) }
        } finally { f.close() }
    }

    @TestCase
    func reopenedChildReviewRetainsParentUntilExactRejection(): Unit {
        let f = OwnedDapProductFixture(approval: ApprovalMode.AlwaysAsk)
        let thread = "dap-nested-rejection"
        try {
            let (session, parent) = pendingAdapter(f, thread)
            let child = session.approval().getOrThrow()
            let db = SqliteDatabase(f.actual.files.root + "/state/state.db")
            let run = try {
                let row = db.query("SELECT run_id FROM operations WHERE id=? AND state='waiting_approval'",
                    [SqlParameter.Text(child.operationId.value)])[0]
                let id = RunId(row.required(0))
                let reopened = lifecycleTestRequire(SqliteRunRepository(db).continuation(id))
                @Expect(reopened.approvalCheckpoint().getOrThrow().operationId.value, child.operationId.value)
                @Expect(reopened.approvalCheckpoint().getOrThrow().request.argumentHash, child.argumentHash)
                let durable = db.transaction { tx => loadRunContinuation(tx, id) }.getOrThrow()
                let fgCp = durable.approvalCheckpoint().getOrThrow()
                @Expect(fgCp.operationId.value, child.operationId.value)
                @Expect(fgCp.approvalId.value, "approval-" + child.operationId.value)
                let debt = durable.workDebt
                @Expect(debt.unsettledOperations.size, 1)
                @Expect(debt.unsettledOperations[0].value, parent.value)
                @Expect(debt.pendingApprovals.size, 1)
                @Expect(debt.pendingApprovals[0].value, "approval-" + parent.value)
                id
            } finally { db.close() }
            @Expect(session.decide(parent.value, ApprovalDecision.Approve).isError())
            @Expect(session.approval().getOrThrow().operationId.value, child.operationId.value)
            lifecycleTestRequire(session.decide(child.operationId.value, ApprovalDecision.Reject))
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_SPAWN_TOOL, outcome: "rejected"), 1)
            @Expect(f.actual.database.query("SELECT 1 FROM run_continuation_facts p " +
                "JOIN run_continuation_facts c ON c.run_id=p.run_id AND c.revision=p.revision+1 " +
                "JOIN run_continuation_facts r ON r.run_id=p.run_id AND r.revision=c.revision+1 " +
                "WHERE p.run_id=? AND p.digest=r.digest AND c.digest!=p.digest AND p.payload=r.payload",
                [SqlParameter.Text(run.value)]).size, 1)
            @Expect(session.decide(child.operationId.value, ApprovalDecision.Approve).isError())
            @Expect(f.actual.observed().size, 0)
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_SPAWN_TOOL), 0)
            f.stop(thread)
        } finally { f.close() }
    }

    @TestCase
    func installedOwnedPathExecutesAllTwentyEightActionsAndExactCurrentFrames():Unit{
        let f=OwnedDapProductFixture(multiple:true);let thread="dap-owned-28"
        try{
            @Expect(f.startSucceeded(thread));@Expect(f.actual.commandCount("initialize"),0)
            let launched=f.launch(thread,"owned-launch")
            @Expect(!launched.isError);@Expect(lifecycleText(launched.output,"action"),"launch")
            @Expect(lifecycleText(launched.output.field("snapshot").getOrThrow(),"adapter"),"secondary")
            var actualSelection:Int64=0
            for(item in f.actual.observed() where lifecycleText(item,"command")=="adapter-start"){
                @Expect(lifecycleText(item,"adapter_label"),"secondary")
                @Expect(lifecycleText(item,"environment"),"secondary");actualSelection+=1}
            @Expect(actualSelection,1)
            @Expect(f.actual.commandCount("initialize"),1);@Expect(f.actual.commandCount("launch"),1)
            @Expect(f.actual.commandCount("configurationDone"),1);@Expect(f.actual.commandCount("stackTrace"),1)
            var previousFrame=Int64.parse(launched.output.field("snapshot").getOrThrow().field("frameId").getOrThrow().asNumberText())
            let source=f.actual.files.workspace+"/main.py"
            let actions=[("set_breakpoint","setBreakpoints"),("remove_breakpoint","setBreakpoints"),
                ("set_instruction_breakpoint","setInstructionBreakpoints"),("remove_instruction_breakpoint","setInstructionBreakpoints"),
                ("data_breakpoint_info","dataBreakpointInfo"),("set_data_breakpoint","setDataBreakpoints"),("remove_data_breakpoint","setDataBreakpoints"),
                ("continue","continue"),("step_over","next"),("step_in","stepIn"),("step_out","stepOut"),("pause","pause"),
                ("evaluate","evaluate"),("stack_trace","stackTrace"),("threads","threads"),("scopes","scopes"),("variables","variables"),
                ("disassemble","disassemble"),("read_memory","readMemory"),("write_memory","writeMemory"),("modules","modules"),
                ("loaded_sources","loadedSources"),("custom_request","fixture/observedStop"),("output",""),("sessions","")]
            var count:Int64=1
            for((action,command) in actions){
                let before=if(command==""){0}else{f.actual.commandCount(command)}
                let input=parseUnifiedJson("{\"file\":\"\",\"line\":2,\"instruction_reference\":\"0x40\",\"name\":\"value\",\"data_id\":\"actual-data-id\",\"expression\":\"完整求值\\u0000雪🙂\",\"variable_ref\":3,\"instruction_count\":1,\"memory_reference\":\"0x40\",\"count\":1,\"data\":\"eA==\",\"command\":\"fixture/observedStop\",\"arguments\":{\"output\":\"完整输出 雪🙂\"},\"timeout\":5}")
                input.put("file",textValue(source));input.put("action",textValue(action))
                let id="owned-"+action;let result=f.call(thread,id,input)
                @Expect(!result.isError);@Expect(lifecycleText(result.output,"action"),action)
                @Expect(result.output.field("success").getOrThrow().asBool(),true)
                @Expect(canonicalAgentValue(f.canonical(thread,id,false)),canonicalAgentValue(result.output))
                if(command!=""){@Expect(f.actual.commandCount(command),before+1)}
                if(action=="evaluate"){@Expect(lifecycleText(result.output.field("response").getOrThrow(),"result"),"完整求值\u{0}雪🙂")}
                if(action=="output"){@Expect(lifecycleText(result.output,"content").contains("完整输出 雪🙂"))}
                if(["continue","step_over","step_in","step_out","pause"].contains(action)){
                    @Expect(lifecycleText(result.output.field("snapshot").getOrThrow(),"status"),"stopped")
                    let currentFrame=Int64.parse(result.output.field("snapshot").getOrThrow().field("frameId").getOrThrow().asNumberText())
                    @Expect(currentFrame>previousFrame);previousFrame=currentFrame
                    @Expect(f.childPlans(id).size,2)}
                count+=1
            }
            @Expect(!f.call(thread,"owned-terminate",f.input("terminate")).isError);count+=1
            let attached=f.call(thread,"owned-attach",f.input("attach",fields:[ValueField("pid",integerValue(0)),ValueField("adapter",textValue("primary")),ValueField("timeout",integerValue(5))]))
            @Expect(!attached.isError);@Expect(lifecycleText(attached.output.field("snapshot").getOrThrow(),"adapter"),"primary");count+=1
            @Expect(f.actual.commandCount("attach"),1);@Expect(f.actual.commandCount("initialize"),2)
            @Expect(f.actual.commandCount("configurationDone"),2)
            @Expect(count,28)
            @Expect(!f.call(thread,"owned-final-terminate",f.input("terminate")).isError)
            @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM operation_receipts WHERE outcome='unknown'"),0)
            @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM operations WHERE state IN ('prepared','executing','waiting_approval')"),0)
            @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM model_decisions"),0)
            @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM operation_effect_records e JOIN derived_operation_admissions a ON a.operation_id=e.operation_id WHERE e.tool_id IN ('host.process.channel.owned.write','host.process.channel.owned.spawn','host.process.channel.owned.close') AND (a.depth<>1 OR a.root_operation_id<>a.parent_operation_id)"),0)
            // Every exact approved write is compared with the real adapter's
            // observed physical wire bytes, not just command names.
            let frames=String.fromUtf8(File.readFrom(f.actual.transcript+".frames")).split("\n")
            let expectedCounts = HashMap<String, Int64>()
            var matched:Int64=0
            for(row in f.actual.database.query("SELECT normalized_plan FROM operation_effect_records WHERE tool_id='host.process.channel.owned.write'")){
                let operation=decodeStoredValue(row.required(0)).field("arguments").getOrThrow().field("operation").getOrThrow()
                let bytes=lifecycleText(operation,"bytes_hex")
                expectedCounts[bytes] = (expectedCounts.get(bytes) ?? 0) + 1
                matched+=1}
            for((bytes, expected) in expectedCounts){
                var seen:Int64=0
                for(frame in frames where frame==bytes){seen+=1}
                @Expect(seen,expected)}
            @Expect(matched,f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL));f.stop(thread)
        }finally{f.close()}
    }

    @TestCase
    func actualParentRejectionAndEachFrozenChildApprovalCannotBorrowOtherWrites():Unit{
        let f=OwnedDapProductFixture(approval:ApprovalMode.AlwaysAsk);let thread="dap-owned-approval"
        try{
            @Expect(f.startSucceeded(thread))
            let session=f.actual.product.applicationSession(sessionId:Some(SessionId(thread)))
            session.setThinking(ThinkingLevel.Off)
            let input=f.input("launch",fields:[ValueField("program",textValue(f.actual.files.workspace+"/main.py")),ValueField("timeout",integerValue(5))])
            f.actual.product.fixtureProbe.getOrThrow().enqueueToolCallReply("deny-parent",f.name(),input)
            lifecycleTestRequire(session.submit("Review the exact owned debugger launch."))
            let parent=session.approval().getOrThrow()
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_SPAWN_TOOL),0);@Expect(f.actual.observed().size,0)
            lifecycleTestRequire(session.decide(parent.operationId.value,ApprovalDecision.Reject))
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_SPAWN_TOOL),0);@Expect(f.actual.observed().size,0)
            f.actual.product.fixtureProbe.getOrThrow().enqueueToolCallReply("approve-parent-deny-child",f.name(),input)
            lifecycleTestRequire(session.submit("Review the parent, then its separately proposed adapter spawn."))
            lifecycleTestRequire(session.decide(session.approval().getOrThrow().operationId.value,ApprovalDecision.Approve))
            let child=session.approval().getOrThrow()
            let frozen=f.actual.database.query("SELECT normalized_plan FROM operations WHERE id=?",[SqlParameter.Text(child.operationId.value)])[0].required(0)
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_SPAWN_TOOL),0);@Expect(f.actual.observed().size,0)
            lifecycleTestRequire(session.decide(child.operationId.value,ApprovalDecision.Reject))
            @Expect(f.actual.database.query("SELECT normalized_plan FROM operations WHERE id=?",[SqlParameter.Text(child.operationId.value)])[0].required(0),frozen)
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_SPAWN_TOOL),0);@Expect(f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL),0)
            f.stop(thread)
        }finally{f.close()}
    }

    private func runPhaseApprovalTargets(targets: Array<String>): Unit {
        // Five rejection branches and one complete approval branch enter the
        // installed Product, real committed Root, Store and physical adapter.
        // Reading a saved plan here only observes the exact requested effect.
        for(target in targets){
            let f=OwnedDapProductFixture(approval:ApprovalMode.AlwaysAsk)
            let thread="dap-owned-phase-approval-"+target
            try{
                @Expect(f.startSucceeded(thread))
                let session=f.actual.product.applicationSession(sessionId:Some(SessionId(thread)))
                session.setThinking(ThinkingLevel.Off)
                f.actual.product.fixtureProbe.getOrThrow().enqueueToolCallReply("exact-phase",f.name(),
                    f.input("launch",fields:[ValueField("program",textValue(f.actual.files.workspace+"/main.py")),ValueField("timeout",integerValue(5))]))
                lifecycleTestRequire(session.submit("Review every actual adapter phase separately."))
                lifecycleTestRequire(session.decide(session.approval().getOrThrow().operationId.value,ApprovalDecision.Approve))
                let seen=ArrayList<String>();var rejected=false
                while(session.approval().isSome() && !rejected){
                    let approval=session.approval().getOrThrow()
                    let rows=f.actual.database.query("SELECT normalized_plan FROM operations WHERE id=?",[SqlParameter.Text(approval.operationId.value)])
                    @Expect(rows.size,1);let frozen=rows[0].required(0)
                    let command=f.approvedCommand(decodeStoredValue(frozen))
                    if(command!="spawn"){@Expect(f.actual.commandCount(command),0)}
                    else{@Expect(f.actual.commandCount("adapter-start"),0)}
                    seen.add(command);if(seen.size>5){throw IllegalStateException("launch proposed an unexpected extra effect")}
                    if(command==target){
                        lifecycleTestRequire(session.decide(approval.operationId.value,ApprovalDecision.Reject));rejected=true
                        @Expect(f.actual.database.query("SELECT normalized_plan FROM operations WHERE id=?",[SqlParameter.Text(approval.operationId.value)])[0].required(0),frozen)
                        if(command!="spawn"){@Expect(f.actual.commandCount(command),0)}
                        else{@Expect(f.actual.commandCount("adapter-start"),0)}
                    }else{lifecycleTestRequire(session.decide(approval.operationId.value,ApprovalDecision.Approve))}
                }
                @Expect(rejected,target!="approve-all")
                let expected=["spawn","initialize","launch","configurationDone","stackTrace"]
                for(index in 0..seen.size){@Expect(seen[index],expected[index])}
                if(target=="approve-all"){
                    @Expect(seen.size,5);@Expect(f.receipts(HOST_MANAGED_CHANNEL_SPAWN_TOOL),1)
                    @Expect(f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL),4)
                    @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM operation_receipts WHERE outcome='unknown'"),0)
                }
                @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM operation_effect_records e JOIN derived_operation_admissions a ON a.operation_id=e.operation_id WHERE e.tool_id IN ('host.process.channel.owned.spawn','host.process.channel.owned.write') AND (a.depth<>1 OR a.root_operation_id<>a.parent_operation_id)"),0)
                @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM operations WHERE state IN ('prepared','executing','waiting_approval')"),0)
                f.stop(thread)
            }finally{f.close()}
        }
    }

    @TestCase
    func initializeLaunchConfigurationAndRefreshEachWaitForTheirOwnFrozenApproval():Unit{
        runPhaseApprovalTargets(["spawn","initialize","launch"])
    }

    @TestCase
    func initializeLaunchConfigurationAndRefreshEachWaitForTheirOwnFrozenApprovalPart2():Unit{
        runPhaseApprovalTargets(["configurationDone","stackTrace","approve-all"])
    }

    @TestCase
    func completeAdapterFailureIsKnownAndKeepsParsedResponseDistinctFromWriteAck():Unit{
        let f=OwnedDapProductFixture();let thread="dap-owned-error"
        try{
            @Expect(f.startSucceeded(thread));@Expect(!f.launch(thread,"launch-error").isError)
            let before=f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL)
            let failed=f.call(thread,"actual-error",f.input("custom_request",fields:[ValueField("command",textValue("fixture/error")),ValueField("arguments",objectValue([]))]))
            @Expect(failed.isError);@Expect(failed.output.field("success").getOrThrow().asBool(),false)
            @Expect(lifecycleText(failed.output,"content"),"known adapter failure 雪🙂")
            @Expect(canonicalAgentValue(f.canonical(thread,"actual-error",true)),canonicalAgentValue(failed.output))
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL),before+1)
            @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM operation_receipts WHERE outcome='unknown'"),0)
            let rows=f.actual.database.query("SELECT r.detail FROM operation_receipts r JOIN operation_effect_records e ON e.operation_id=r.operation_id WHERE e.tool_id=? AND e.normalized_plan LIKE ?",
                [SqlParameter.Text(f.name()),SqlParameter.Text("%fixture/error%")])
            @Expect(rows.size,1)
            // Parent canonical output is complete. The independently sealed
            // terminal evidence also contains the whole parsed envelope;
            // the write child's receipt contains only its physical write ACK.
            let detailValue = decodeStoredValue(rows[0].required(0))
            @Expect(lifecycleText(detailValue.field("output") ?? detailValue,"content"),"known adapter failure 雪🙂")
            let response=f.parsedPeerResponse("fixture/error")
            @Expect(response.field("success").getOrThrow().asBool(),false)
            @Expect(lifecycleText(response.field("body").getOrThrow(),"original"),"完整错误\u{0}雪🙂")
            let encoded=encodeStoredValue(response);var matched:Int64=0
            for(row in f.actual.database.query("SELECT payload FROM audit_events WHERE kind='managed_channel_actual_terminal_v1'")){
                let witness=decodeStoredValue(row.required(0))
                if(lifecycleText(witness,"root_call_id")=="actual-error"){
                    @Expect(lifecycleText(witness,"terminal_kind"),"protocol")
                    let record=witness.field("protocol_record").getOrThrow()
                    let identity=record.field("response_identity").getOrThrow()
                    @Expect(Int64.parse(identity.field("bytes").getOrThrow().asNumberText()),encoded.size)
                    @Expect(lifecycleText(identity,"sha256"),modelPolicySha256Text(encoded))
                    let child=f.actual.database.query("SELECT detail FROM operation_receipts WHERE operation_id=?",[SqlParameter.Text(lifecycleText(record,"operation_id"))])
                    @Expect(child.size,1)
                    let childDetail=decodeStoredValue(child[0].required(0))
                    let ack=childDetail.field("output") ?? childDetail
                    @Expect(lifecycleText(ack,"schema"),"axyndra.managed-channel-write-result/v1")
                    @Expect(ack.field("response").isNone());matched+=1}}
            @Expect(matched,1)
            @Expect(!f.call(thread,"error-remains-usable",f.input("threads")).isError)
            @Expect(!f.call(thread,"error-close",f.input("terminate")).isError);f.stop(thread)
        }finally{f.close()}
    }

    @TestCase
    func otherActualThreadCannotUseTheInstalledAdapterOrMintItsNextEffect():Unit{
        let f=OwnedDapProductFixture();let original="dap-owned-thread-original"
        try{
            @Expect(f.startSucceeded(original));@Expect(!f.launch(original,"original-launch").isError)
            let spawns=f.receipts(HOST_MANAGED_CHANNEL_SPAWN_TOOL)
            let writes=f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL)
            @Expect(!f.visible("dap-owned-other-thread"))
            @Expect(managedRejected(f.actual.call("dap-owned-other-thread","foreign-read","debug",f.input("threads"),maxCalls:32)))
            @Expect(managedRejected(f.actual.call("dap-owned-other-thread","foreign-spawn","debug",f.input("launch",
                fields:[ValueField("program",textValue(f.actual.files.workspace+"/main.py")),ValueField("timeout",integerValue(5))]),maxCalls:32)))
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_SPAWN_TOOL),spawns)
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL),writes)
            @Expect(f.actual.commandCount("threads"),0);@Expect(f.actual.commandCount("adapter-start"),1)
            @Expect(!f.call(original,"same-thread-remains-current",f.input("threads")).isError)
            @Expect(f.actual.commandCount("threads"),1);f.stop(original)
        }finally{f.close()}
    }

    @TestCase
    func lateResponseAfterWrittenCancellationCannotCommitKnownOrReviveOldEndpoint():Unit{
        let f=OwnedDapProductFixture();let thread="dap-owned-late"
        try{
            @Expect(f.startSucceeded(thread));@Expect(!f.launch(thread,"launch-late").isError)
            let before=f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL)
            let session=f.actual.product.applicationSession(sessionId:Some(SessionId(thread)))
            f.actual.product.fixtureProbe.getOrThrow().enqueueToolCallReply("late-response",f.name(),
                f.input("custom_request",fields:[ValueField("command",textValue("fixture/late")),ValueField("arguments",objectValue([])),ValueField("timeout",integerValue(10))]))
            let running=spawn{session.submit("Wait for the real adapter response.")}
            try{
                f.actual.awaitCommand("fixture/late",1)
                let deadline=MonoTime.now()+Duration.second*5
                while(f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL)<before+1 && MonoTime.now()<deadline){sleep(Duration.millisecond*5)}
                @Expect(f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL),before+1)
                lifecycleTestRequire(session.cancel());let _=running.get()
                File.writeTo(f.actual.files.workspace+"/release-late-response","release".toArray())
                // service.revoke() terminates the adapter on cancel, so a late response cannot be emitted or committed.
                @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM operation_receipts WHERE outcome='unknown'"),1)
                @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM runs WHERE thread_id='dap-owned-late' AND state='cancelled'"),1)
                @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM operations WHERE state IN ('prepared','executing','waiting_approval')"),0)
                @Expect(managedRejected(f.actual.call(thread,"never-replay","debug",f.input("threads"),maxCalls:32)))
                @Expect(f.actual.commandCount("threads"),0);f.stop(thread)
            }finally{let _=session.cancel();let _=running.get()}
        }finally{f.close()}
    }

    private func reviewedAction(f: OwnedDapProductFixture, session: ApplicationSession, id: String,
        input: AgentValue, effects: Array<String>): Result<ApplicationResponse> {
        let tool = f.name()
        f.actual.product.fixtureProbe.getOrThrow().enqueueToolCallReply(id, tool, input)
        lifecycleTestRequire(session.submit("Review the installed debugger action " + id))
        let parent = session.approval().getOrThrow()
        @Assert(parent.toolName, tool)
        @Assert(parent.callId, id)
        let reviewed = HashSet<String>()
        reviewed.add(parent.operationId.value)
        var result = session.decide(parent.operationId.value, ApprovalDecision.Approve)
        for (expected in effects) {
            lifecycleTestRequire(result)
            let child = session.approval().getOrThrow()
            @Assert(child.toolName, expected)
            @Assert(reviewed.add(child.operationId.value))
            result = session.decide(child.operationId.value, ApprovalDecision.Approve)
        }
        result
    }

    private func reviewedLaunch(f: OwnedDapProductFixture, thread: String, id: String, adapter!: String = ""): ApplicationSession {
        let session = f.actual.product.applicationSession(sessionId: Some(SessionId(thread)))
        session.setThinking(ThinkingLevel.Off)
        let input = f.input("launch", fields: [ValueField("program", textValue(f.actual.files.workspace + "/main.py")),
            ValueField("timeout", integerValue(5))])
        if (adapter != "") { input.put("adapter", textValue(adapter)) }
        let write = HOST_MANAGED_CHANNEL_WRITE_TOOL
        let launched = lifecycleTestRequire(reviewedAction(f, session, id, input,
            [HOST_MANAGED_CHANNEL_SPAWN_TOOL, write, write, write, write]))
        @Expect(launched.snapshot.getOrThrow().status == RunState.Completed)
        let _ = f.canonical(thread, id, false)
        session
    }

    @TestCase
    func reverseSpawnUsesSameActualNamespaceAndBothIndependentKnownChildOperations():Unit{
        let f=OwnedDapProductFixture(approval: ApprovalMode.AlwaysAsk);let thread="dap-owned-reverse"
        try{
            @Expect(f.startSucceeded(thread))
            let session = reviewedLaunch(f, thread, "launch-reverse")
            let spawns=f.receipts(HOST_MANAGED_CHANNEL_SPAWN_TOOL);let writes=f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL)
            let input = f.input("custom_request", fields: [ValueField("command", textValue("fixture/runInTerminal")),
                ValueField("arguments", objectValue([]))])
            let result = lifecycleTestRequire(reviewedAction(f, session, "reverse", input,
                [HOST_MANAGED_CHANNEL_WRITE_TOOL, HOST_MANAGED_CHANNEL_SPAWN_TOOL, HOST_MANAGED_CHANNEL_WRITE_TOOL]))
            @Expect(result.snapshot.getOrThrow().status == RunState.Completed)
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_SPAWN_TOOL),spawns+1)
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL),writes+2)
            let response=f.canonical(thread,"reverse",false).field("response").getOrThrow()
            @Expect(Int64.parse(response.field("confirmedProcessId").getOrThrow().asNumberText())>2)
            @Expect(lifecycleText(response,"command").endsWith("/sleep"));@Expect(lifecycleText(response,"argument"),"30")
            let plans=f.childPlans("reverse");@Expect(plans.size,3)
            var auxiliary:Int64=0;var replies:Int64=0
            for(plan in plans){let operation=plan.field("arguments").getOrThrow().field("operation").getOrThrow()
                match (lifecycleText(operation, "kind")) {
                    case "spawn" =>
                        @Expect(lifecycleText(operation, "role"), "auxiliary")
                        @Expect(operation.field("configured_process").isNone())
                        auxiliary += 1
                    case "write" =>
                        if (lifecycleText(operation, "id").startsWith("dap-reverse-")) { replies += 1 }
                    case _ => throw IllegalStateException("unexpected reverse-request effect")
                }
            }
            @Expect(auxiliary,1);@Expect(replies,1)
            let terminated = lifecycleTestRequire(reviewedAction(f, session, "reverse-terminate", f.input("terminate"),
                [HOST_MANAGED_CHANNEL_WRITE_TOOL, HOST_MANAGED_CHANNEL_CLOSE_TOOL]))
            @Expect(terminated.snapshot.getOrThrow().status == RunState.Completed)
            let _ = f.canonical(thread, "reverse-terminate", false)
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_CLOSE_TOOL),1);f.stop(thread)
        }finally{f.close()}
    }

    @TestCase
    func selectedOperatorsSmallerQuotaRejectsAuxiliaryWithoutBorrowingBaseQuota():Unit{
        let f=OwnedDapProductFixture(approval:ApprovalMode.AlwaysAsk,multiple:true,selectedMaximum:1);let thread="dap-owned-selected-quota"
        try{
            @Expect(f.startSucceeded(thread))
            let session = reviewedLaunch(f, thread, "selected-quota-launch")
            @Expect(f.actual.commandCount("adapter-start"),1)
            let spawns=f.receipts(HOST_MANAGED_CHANNEL_SPAWN_TOOL)
            let input = f.input("custom_request", fields: [ValueField("command", textValue("fixture/runInTerminal")),
                ValueField("arguments", objectValue([]))])
            let rejected = reviewedAction(f, session, "selected-quota-reverse", input,
                [HOST_MANAGED_CHANNEL_WRITE_TOOL, HOST_MANAGED_CHANNEL_SPAWN_TOOL])
            @Assert(rejected.isError())
            @Expect(rejected.error().getOrThrow().kind, AgentErrorKind.RecoveryRequired)
            f.actual.awaitCommand("fixture/runInTerminal", 1)
            let rows = f.actual.database.query("SELECT p.run_id,p.id,c.id,r.detail FROM derived_operation_admissions a " +
                "JOIN operations p ON p.id=a.parent_operation_id JOIN operations c ON c.id=a.operation_id " +
                "JOIN operation_receipts r ON r.operation_id=c.id JOIN operation_receipts pr ON pr.operation_id=p.id " +
                "JOIN operation_effect_records e ON e.operation_id=c.id WHERE p.state='recovery_required' " +
                "AND pr.outcome='unknown' AND c.state='failed' AND r.outcome='failed' AND e.tool_id=?",
                [SqlParameter.Text(HOST_MANAGED_CHANNEL_SPAWN_TOOL)])
            @Assert(rows.size, 1)
            let failure = decodeStoredValue(rows[0].required(3))
            @Expect(lifecycleText(failure, "code"), "plugin.lifecycle_capacity")
            @Expect(!failure.field("started").getOrThrow().asBool())
            let before = ownedDapEpochLedger(f.actual.database, rows[0].required(0))
            for (index in [1, 2]) {
                @Expect(session.decide(rows[0].required(index), ApprovalDecision.Approve).isError())
            }
            @Expect(ownedDapEpochLedger(f.actual.database, rows[0].required(0)), before)
            @Expect(f.actual.commandCount("fixture/runInTerminal"), 1)
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_SPAWN_TOOL),spawns)
            @Expect(f.actual.commandCount("runInTerminal"),0)
            @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM operation_receipts WHERE outcome='unknown'"),1)
            @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM operations WHERE state IN ('prepared','executing','waiting_approval')"),0)
            f.stop(thread)
        }finally{f.close()}
    }

    @TestCase
    func explicitAdapterChoiceChangedConfigurationAndDisableCannotRetargetOldResource():Unit{
        for(mode in ["configuration","disable"]){
            let f=OwnedDapProductFixture(approval: ApprovalMode.AlwaysAsk, multiple:true);let thread="dap-owned-revoke-"+mode
            try{
                @Expect(f.startSucceeded(thread))
                let _ = reviewedLaunch(f, thread, "explicit-primary", adapter: "primary")
                let launched = f.canonical(thread, "explicit-primary", false)
                @Expect(lifecycleText(launched.field("snapshot").getOrThrow(),"adapter"),"primary")
                let plans=f.childPlans("explicit-primary");var selected:Int64=0
                for(plan in plans){let operation=plan.field("arguments").getOrThrow().field("operation").getOrThrow()
                    if(lifecycleText(operation,"kind")=="spawn"){@Expect(lifecycleText(operation,"configured_process"),"stdio");selected+=1}}
                @Expect(selected,1)
                var actualSelection:Int64=0
                for(item in f.actual.observed() where lifecycleText(item,"command")=="adapter-start"){
                    @Expect(lifecycleText(item,"adapter_label"),"primary")
                    @Expect(lifecycleText(item,"environment"),"primary");actualSelection+=1}
                @Expect(actualSelection,1)
                let before=f.actual.commandCount("adapter-start")
                if(mode=="configuration"){
                    let path=f.actual.files.settings+"/plugins/lifecycle.json"
                    File.writeTo(path,(String.fromUtf8(File.readFrom(path))+"\n").toArray())
                }else{
                    match(f.actual.product.setPluginEnabled(productRegistryCopyText83(f.actual.record.descriptor.copyText(PluginDescriptorText.Namespace)),false)){
                        case PluginRegistryResult.Ok(_)=>();case PluginRegistryResult.Err(error)=>throw IllegalStateException(error.code)}}
                @Expect(managedRejected(f.actual.call(thread,"stale-never-retarget","debug",f.input("threads"),maxCalls:32)))
                @Expect(f.actual.commandCount("threads"),0);@Expect(f.actual.commandCount("adapter-start"),before)
                f.stop(thread)
            }finally{f.close()}
        }
    }

    private func runCorruptFrameModes(modes: Array<String>): Unit {
        for(mode in modes){
            let f=OwnedDapProductFixture();let thread="dap-owned-corrupt-"+mode
            try{
                @Expect(f.startSucceeded(thread));@Expect(!f.launch(thread,"launch-corrupt").isError)
                let writes=f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL)
                let command="fixture/"+mode
                @Expect(managedRejected(f.actual.call(thread,"corrupt-frame","debug",f.input("custom_request",
                    fields:[ValueField("command",textValue(command)),ValueField("arguments",objectValue([])),ValueField("timeout",integerValue(5))]),maxCalls:32)))
                @Expect(f.actual.commandCount(command),1);@Expect(f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL),writes+1)
                @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM operation_receipts WHERE outcome='unknown'"),1)
                var proof:Int64=0
                for(row in f.actual.database.query("SELECT payload FROM audit_events WHERE kind='managed_channel_actual_terminal_v1'")){
                    if(lifecycleText(decodeStoredValue(row.required(0)),"root_call_id")=="corrupt-frame"){proof+=1}}
                @Expect(proof,0)
                @Expect(managedRejected(f.actual.call(thread,"corrupt-no-replay","debug",f.input("threads"),maxCalls:32)))
                @Expect(f.actual.commandCount("threads"),0);f.stop(thread)
            }finally{f.close()}
        }
    }

    @TestCase
    func wrongCorrelationDuplicateAndTruncatedActualFramesCannotPublishKnown():Unit{
        runCorruptFrameModes(["wrong-sequence","wrong-command"])
    }

    @TestCase
    func wrongCorrelationDuplicateAndTruncatedActualFramesCannotPublishKnownPart2():Unit{
        runCorruptFrameModes(["duplicate","truncated"])
    }

    @TestCase
    func realPartialPipeWriteCannotTurnAnUnacknowledgedResponseIntoKnown():Unit{
        let f=OwnedDapProductFixture(payload:true,mode:"partial_write");let thread="dap-owned-partial-write"
        try{
            @Expect(f.startSucceeded(thread));@Expect(!f.launch(thread,"launch-partial").isError)
            let completed=f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL)
            let expression=String.fromUtf8(Array<Byte>(262144,repeat:b'x'))
            @Expect(managedRejected(f.actual.call(thread,"partial-no-ack","debug",f.input("evaluate",
                fields:[ValueField("expression",textValue(expression)),ValueField("timeout",integerValue(5))]),maxCalls:32)))
            f.actual.awaitCommand("partial-write-prefix",1)
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL),completed)
            @Expect(f.receipts(HOST_MANAGED_CHANNEL_WRITE_TOOL,outcome:"unknown"),1)
            var known:Int64=0
            for(row in f.actual.database.query("SELECT payload FROM audit_events WHERE kind='managed_channel_actual_terminal_v1'")){
                if(lifecycleText(decodeStoredValue(row.required(0)),"root_call_id")=="partial-no-ack"){known+=1}}
            @Expect(known,0)
            @Expect(f.actual.database.scalarInt("SELECT COUNT(*) FROM operations WHERE state IN ('prepared','executing','waiting_approval')"),0)
            f.stop(thread)
        }finally{f.close()}
    }
}
