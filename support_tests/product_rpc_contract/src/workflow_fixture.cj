package product_rpc_contract
import std.collection.*
import std.sync.*

import agent_domain.*
import agent_product.*
import std.env.*
import std.fs.*
import oros.json.*
import json_support.*

// Ordinary installed package and operator configuration. No Host role factory,
// fixture-only Runtime implementation or fabricated delegation authority.
func installWorkflowContractPolicy(product: ProductRuntime): Unit {
    let packagePath = getVariable("AXYNDRA_WORKFLOW_PLUGIN_PACKAGE").getOrThrow()
    let record = match (product.importLocalPlugin(packagePath)) {
        case PluginRegistryResult.Ok(value) => value
        case PluginRegistryResult.Err(error) => throw IllegalStateException("workflow fixture import: " + supportRegistryExclusiveErrorCode96(error))
    }
    try {
        let namespaceSource = match (record.descriptor.copyText(PluginDescriptorText.Namespace)) {
            case PluginRegistryResult.Ok(value) => value
            case PluginRegistryResult.Err(error) => throw IllegalStateException("workflow fixture namespace: " + supportRegistryExclusiveErrorCode96(error))
        }
        try {
            let digestSource = match (record.descriptor.copyText(PluginDescriptorText.ContentDigest)) {
                case PluginRegistryResult.Ok(value) => value
                case PluginRegistryResult.Err(error) => throw IllegalStateException("workflow fixture digest: " + supportRegistryExclusiveErrorCode96(error))
            }
            try {
                let payment = namespaceSource.deriveCopiedDataPayment(
                    (namespaceSource.byteCount + digestSource.byteCount) * 256 + 2097152)
                try {
                    let namespace = String.fromUtf8(Array<UInt8>(namespaceSource.byteCount, { i => namespaceSource.byteAt(i) }))
                    let digest = String.fromUtf8(Array<UInt8>(digestSource.byteCount, { i => digestSource.byteAt(i) }))
                    configureTodoContractDocumentValues(product, namespace, digest)
                    configureWorkflowContractPrimitivesValues(product, namespace, digest)
                    match (product.setPluginEnabled(namespace, true)) {
                        case PluginRegistryResult.Ok(discard96) => supportRegistryDiscard96(discard96)
                        case PluginRegistryResult.Err(error) => throw IllegalStateException("workflow fixture enable: " + supportRegistryExclusiveErrorCode96(error))
                    }
                    let directory = product.settingsRoot + "/plugins"
                    let path = directory + "/policies.json"
                    let settings = if (exists(Path(path))) {
                        parseUnifiedJson(String.fromUtf8(File.readFrom(path)), maxBytes: 65536)
                    } else { objectValue([ValueField("version", integerValue(1)), ValueField("bindings", objectValue([]))]) }
                    if (settings.field("version").isNone() || settings.field("version").getOrThrow().asNumberText() != "1" ||
                        settings.field("bindings").isNone() || settings.field("bindings").getOrThrow().unifiedKind != ValueKind.Object) {
                        throw IllegalStateException("workflow fixture refuses unexpected operator policy settings") }
                    let expected = objectValue([ValueField("namespace", textValue(namespace)),
                        ValueField("provider", textValue("propose")), ValueField("package_digest", textValue(digest))])
                    let bindings = settings.field("bindings").getOrThrow()
                    match (bindings.field("workflow")) {
                        case Some(current) =>
                            if (canonicalAgentValue(current) != canonicalAgentValue(expected)) {
                                throw IllegalStateException("workflow fixture refuses to overwrite another selected provider") }
                        case None =>
                            bindings.put("workflow", expected)
                            if (!exists(Path(directory))) { Directory.create(directory, recursive: true) }
                            File.writeTo(path, stringifyUnifiedJson(settings).toArray())
                    }
                } finally { payment.close() }
            } finally { digestSource.close() }
        } finally { namespaceSource.close() }
    } finally { record.close() }
}

// Test consumer DATA only. No copied metadata becomes an installed Source,
// pin, receipt, grant, operation, or replacement public Registry record.
// The source Registry byte carrier pays its complete copied graph before
// allocating an Array/String/DOM. Original configuration/public fixture text
// has no retirement protocol, so those independent loans remain paid.
class SupportRegistryCopyDebt96 {
    let payment:LogicalJsonOwnerReservation
    let previous:?SupportRegistryCopyDebt96
    init(payment:LogicalJsonOwnerReservation,previous:?SupportRegistryCopyDebt96){
        this.payment=payment;this.previous=previous}
}
class SupportRegistryRecordData96 {
    let record:ProductPluginRecord
    private let graph:AgentValue
    private let payment:LogicalJsonOwnerReservation
    private let lock=Mutex()
    private var pending:?LogicalJsonOwnerReservation=None<LogicalJsonOwnerReservation>
    let enabled:Bool
    let explicitlyDisabled:Bool
    let sourceKind:PluginSourceKind
    let scope:PluginInstallScope
    let previous:?SupportRegistryRecordData96
    init(record:ProductPluginRecord,graph:AgentValue,payment:LogicalJsonOwnerReservation,
        enabled:Bool,explicitlyDisabled:Bool,sourceKind:PluginSourceKind,scope:PluginInstallScope,
        previous:?SupportRegistryRecordData96){
        this.record=record;this.graph=graph;this.payment=payment
        this.enabled=enabled;this.explicitlyDisabled=explicitlyDisabled;this.sourceKind=sourceKind
        this.scope=scope;this.previous=previous}
    func text(key:String,descriptor!:Bool=false):String{
        lock.lock();try{
            if(pending.isSome()){throw LogicalJsonPayloadError("same copied metadata keeps its failed occurrence payment")}
            let value=if(descriptor){graph.field("descriptor").getOrThrow().field(key).getOrThrow().text}
                else{graph.field(key).getOrThrow().text}
            let loan=payment.deriveRetainedLease();pending=Some(loan)
            loan.ensureRetainedPeak(supportRegistryInvoice96(value.size,0))
            supportRegistryRetain96(loan);pending=None<LogicalJsonOwnerReservation>;value
        }finally{lock.unlock()}
    }
}
class SupportRegistryCopies96 {
    let lock=Mutex()
    var payments:?SupportRegistryCopyDebt96=None<SupportRegistryCopyDebt96>
    var records:?SupportRegistryRecordData96=None<SupportRegistryRecordData96>
}
let supportRegistryCopies96=SupportRegistryCopies96()
func supportRegistryInvoice96(bytes:Int64,nodes:Int64):Int64{
    if(bytes<0 || nodes<0 || nodes>(134217728-8192)/1024 ||
        bytes>(134217728-8192-nodes*1024)/64){
        throw LogicalJsonPayloadError("registry copied data cannot fit the original shared capacity")}
    bytes*64+nodes*1024+8192
}
func supportRegistryRetain96(payment:LogicalJsonOwnerReservation):Unit{
    supportRegistryCopies96.lock.lock();try{
        supportRegistryCopies96.payments=Some(SupportRegistryCopyDebt96(payment,supportRegistryCopies96.payments))
    }finally{supportRegistryCopies96.lock.unlock()}
}
func supportRegistryText96(result:PluginRegistryResult<OwnedRegistryUtf8>):String{
    let source=match(result){case PluginRegistryResult.Ok(value)=>value
        case PluginRegistryResult.Err(error)=>throw IllegalStateException(supportRegistryExclusiveErrorText96(error))}
    try{
        let size=source.byteCount
        let payment=source.deriveCopiedDataPayment(supportRegistryInvoice96(size,0))
        supportRegistryRetain96(payment)
        let bytes=Array<UInt8>(size,{index=>source.byteAt(index)})
        String.fromUtf8(bytes)
    }finally{source.close()}
}
func supportRegistryErrorText96(error:PluginRegistryOwnedError):String{
        match(error.staticReason){
            case PluginRegistryStaticReason.MetadataCapacity=>"registry metadata cannot fit the original shared capacity"
            case PluginRegistryStaticReason.ExecutionNotCurrent=>"installed execution pin is not current"
            case PluginRegistryStaticReason.InstalledRecordAbsent=>"installed record is absent"
            case PluginRegistryStaticReason.ComponentAliasInvalid=>"initial context configuration or its exact installed binding is unavailable"
            case PluginRegistryStaticReason.NoStaticReason=>supportRegistryText96(error.copyText(PluginRegistryErrorText.Message))}
}
func supportRegistryExclusiveErrorText96(error:PluginRegistryOwnedError):String{
    try{supportRegistryErrorText96(error)}finally{error.close()}
}
func supportRegistryExclusiveErrorCode96(error:PluginRegistryOwnedError):String{
    try{error.code}finally{error.close()}
}
func supportRegistryDiscard96(record:ProductPluginRecord):Unit{record.close()}
func supportRegistryOkay96(result:PluginRegistryResult<ProductPluginRecord>):Bool{
    match(result){case PluginRegistryResult.Ok(record)=>record.close();true
        case PluginRegistryResult.Err(error)=>error.close();false}
}
func supportRegistryData96(record:ProductPluginRecord):SupportRegistryRecordData96{
    supportRegistryCopies96.lock.lock();try{
        var current=supportRegistryCopies96.records
        while(current.isSome()){
            let row=current.getOrThrow()
            if(refEq(row.record,record)){return row};current=row.previous}
    }finally{supportRegistryCopies96.lock.unlock()}
    // Read real immutable scalar data while the actual view is live. State
    // replacement may revoke it later; the test's original metadata stays in
    // this independent same-bank copy instead of resurrecting that view.
    let enabled=record.enabled;let disabled=record.explicitlyDisabled
    let kind=record.sourceKind;let scope=record.scope
    let source=match(record.copyJson()){case PluginRegistryResult.Ok(value)=>value
        case PluginRegistryResult.Err(error)=>throw IllegalStateException(supportRegistryExclusiveErrorText96(error))}
    try{
        let size=source.byteCount
        var quoted=false;var escaped=false;var primitive=false;var nodes:Int64=0
        for(index in 0..size){
            let byte=source.byteAt(index)
            if(quoted){if(escaped){escaped=false}else if(byte==92u8){escaped=true}else if(byte==34u8){quoted=false};continue}
            if(byte==34u8){nodes+=1;quoted=true;primitive=false}
            else if(byte==123u8 || byte==91u8){nodes+=1;primitive=false}
            else if(byte==44u8 || byte==58u8 || byte==125u8 || byte==93u8 || byte<=32u8){primitive=false}
            else if(!primitive){nodes+=1;primitive=true}}
        let payment=source.deriveCopiedDataPayment(supportRegistryInvoice96(size,nodes))
        supportRegistryRetain96(payment)
        let bytes=Array<UInt8>(size,{index=>source.byteAt(index)})
        let graph=parseUnifiedJson(String.fromUtf8(bytes),maxBytes:size)
        supportRegistryCopies96.lock.lock();try{
            let row=SupportRegistryRecordData96(record,graph,payment,enabled,disabled,kind,scope,supportRegistryCopies96.records)
            supportRegistryCopies96.records=Some(row);row
        }finally{supportRegistryCopies96.lock.unlock()}
    }finally{source.close()}
}
func supportRegistryRecord96(record:ProductPluginRecord):ProductPluginRecord{
    let _=supportRegistryData96(record);record
}
func supportRegistryDescriptor96(record:ProductPluginRecord,key:String):String{
    let row=supportRegistryData96(record)
    // Each returned occurrence is separately paid before it can escape into
    // configuration, a path, a fixture field, an exception or another frame.
    row.text(key,descriptor:true)
}
func supportRegistryField96(record:ProductPluginRecord,key:String):String{
    supportRegistryData96(record).text(key)
}

func configureWorkflowContractPrimitivesValues(product:ProductRuntime,namespace:String,digest:String):Unit{
    let directory=product.settingsRoot+"/plugins"
    if(!exists(Path(directory))){Directory.create(directory,recursive:true)}
    let tools=[objectValue([ValueField("name",textValue("task")),
        ValueField("profile",textValue("frozen-primitives-v1")),
        ValueField("services",listValue([textValue("child.start"),textValue("child.wait")])),
        ValueField("preparation_provider",textValue("prepare_child"))]),
        objectValue([ValueField("name",textValue("yield")),
        ValueField("profile",textValue("frozen-primitives-v1")),
        ValueField("services",listValue([textValue("child.result.write")])),
        ValueField("preparation_provider",textValue("prepare_child")),
        ValueField("invocation_capability",textValue("workspace.read"))])]
    // Explicit operator selection belongs to this isolated caller fixture,
    // before enable/preparation, never to Product defaults or a retry.
    File.writeTo(directory+"/primitives.json",stringifyUnifiedJson(objectValue([
        ValueField("version",integerValue(1)),ValueField("plugins",listValue([objectValue([
        ValueField("namespace",textValue(namespace)),
        ValueField("package_digest",textValue(digest)),
        ValueField("tools",listValue(tools))])]))])).toArray())
}

func configureTodoContractDocumentValues(product:ProductRuntime,namespace:String,digest:String):Unit{
    let directory=product.settingsRoot+"/plugins"
    if(!exists(Path(directory))){Directory.create(directory,recursive:true)}
    File.writeTo(directory+"/todo-tools.json",stringifyUnifiedJson(objectValue([
        ValueField("schema",textValue("axyndra.todo-tools/v1")),ValueField("namespace",textValue(namespace)),
        ValueField("package_digest",textValue(digest)),ValueField("tool",textValue("todo")),ValueField("command",textValue("todo"))])).toArray())
    File.writeTo(directory+"/documents.json",stringifyUnifiedJson(objectValue([
        ValueField("version",integerValue(1)),ValueField("plugins",listValue([objectValue([
            ValueField("namespace",textValue(namespace)),ValueField("package_digest",textValue(digest)),
            ValueField("tools",listValue([objectValue([ValueField("name",textValue("todo")),ValueField("preparation_provider",textValue("prepare_document")),
                ValueField("documents",listValue([objectValue([ValueField("key",textValue("todo")),ValueField("read",boolValue(true)),ValueField("write",boolValue(true))])]))])]))])]))])).toArray())
}

// The retired static read surface is replaced by an actual installed native
// contribution. This immutable selector grants no Root or resource permission.
func installWorkspaceContractSelection(product:ProductRuntime):String{
    let record=match(product.importLocalPlugin(getVariable("AXYNDRA_WORKSPACE_PLUGIN_PACKAGE").getOrThrow(),PluginInstallScope.Workspace)){
        case PluginRegistryResult.Ok(value)=>value
        case PluginRegistryResult.Err(error)=>throw IllegalStateException("workspace fixture import: "+supportRegistryExclusiveErrorCode96(error))}
    try{
        let nsSrc=match(record.descriptor.copyText(PluginDescriptorText.Namespace)){
            case PluginRegistryResult.Ok(v)=>v
            case PluginRegistryResult.Err(e)=>throw IllegalStateException("workspace fixture namespace: "+supportRegistryExclusiveErrorCode96(e))}
        try{
            let digestSrc=match(record.descriptor.copyText(PluginDescriptorText.ContentDigest)){
                case PluginRegistryResult.Ok(v)=>v
                case PluginRegistryResult.Err(e)=>throw IllegalStateException("workspace fixture digest: "+supportRegistryExclusiveErrorCode96(e))}
            try{
                let payment=nsSrc.deriveCopiedDataPayment((nsSrc.byteCount+digestSrc.byteCount)*256+2097152)
                try{
                    let ns=String.fromUtf8(Array<UInt8>(nsSrc.byteCount,{i=>nsSrc.byteAt(i)}))
                    if(ns!="axyndra:workspace"){throw IllegalStateException("actual packaged Workspace required")}
                    let digest=String.fromUtf8(Array<UInt8>(digestSrc.byteCount,{i=>digestSrc.byteAt(i)}))
                    let directory=product.settingsRoot+"/plugins"
                    if(!exists(Path(directory))){Directory.create(directory,recursive:true)}
                    File.writeTo(directory+"/workspace-tools.json",stringifyUnifiedJson(objectValue([
                        ValueField("schema",textValue("axyndra.workspace-tools/v1")),ValueField("namespace",textValue("axyndra:workspace")),
                        ValueField("package_digest",textValue(digest))])).toArray())
                    match(product.setPluginEnabled("axyndra:workspace",true,PluginInstallScope.Workspace)){
                        case PluginRegistryResult.Ok(value)=>supportRegistryDiscard96(value)
                        case PluginRegistryResult.Err(error)=>throw IllegalStateException("workspace fixture enable: "+supportRegistryExclusiveErrorCode96(error))}
                    "axyndra:workspace"
                }finally{payment.close()}
            }finally{digestSrc.close()}
        }finally{nsSrc.close()}
    }finally{record.close()}
}

func installShellContractSelection(product:ProductRuntime, thread:SessionId):Unit{
    let record=match(product.importLocalPlugin(getVariable("AXYNDRA_SHELL_PLUGIN_PACKAGE").getOrThrow())){
        case PluginRegistryResult.Ok(value)=>value
        case PluginRegistryResult.Err(error)=>throw IllegalStateException("shell fixture import: "+supportRegistryExclusiveErrorCode96(error))}
    try{
        let nsSrc=match(record.descriptor.copyText(PluginDescriptorText.Namespace)){
            case PluginRegistryResult.Ok(v)=>v
            case PluginRegistryResult.Err(e)=>throw IllegalStateException("shell fixture namespace: "+supportRegistryExclusiveErrorCode96(e))}
        try{
            let rootSrc=match(record.descriptor.copyText(PluginDescriptorText.Root)){
                case PluginRegistryResult.Ok(v)=>v
                case PluginRegistryResult.Err(e)=>throw IllegalStateException("shell fixture root: "+supportRegistryExclusiveErrorCode96(e))}
            try{
                let digestSrc=match(record.descriptor.copyText(PluginDescriptorText.ContentDigest)){
                    case PluginRegistryResult.Ok(v)=>v
                    case PluginRegistryResult.Err(e)=>throw IllegalStateException("shell fixture digest: "+supportRegistryExclusiveErrorCode96(e))}
                try{
                    let payment=nsSrc.deriveCopiedDataPayment((nsSrc.byteCount+rootSrc.byteCount+digestSrc.byteCount)*256+2097152)
                    try{
                        let ns=String.fromUtf8(Array<UInt8>(nsSrc.byteCount,{i=>nsSrc.byteAt(i)}))
                        if(ns!="axyndra:shell"){throw IllegalStateException("actual packaged Shell required")}
                        let root=String.fromUtf8(Array<UInt8>(rootSrc.byteCount,{i=>rootSrc.byteAt(i)}))
                        let digest=String.fromUtf8(Array<UInt8>(digestSrc.byteCount,{i=>digestSrc.byteAt(i)}))
                        match(product.setPluginEnabled("axyndra:shell",true)){
                            case PluginRegistryResult.Ok(value)=>supportRegistryDiscard96(value)
                            case PluginRegistryResult.Err(error)=>throw IllegalStateException("shell fixture enable: "+supportRegistryExclusiveErrorCode96(error))}
                        let args=[textValue("-u"),textValue(root+"/backend/shell_backend.py"),
                            textValue("--workspace"),textValue(product.workspace.rootPath()),textValue("--stream-output")]
                        let service=objectValue([
                            ValueField("id",textValue("stdio")),ValueField("executable",textValue("/usr/bin/python3")),
                            ValueField("arguments",listValue(args)),
                            ValueField("read_only_mounts",listValue([])),
                            ValueField("workspace_mode",textValue("workspace_readwrite")),
                            ValueField("network",networkPolicyCanonicalValue(NetworkPolicy(NetworkPolicyMode.Denied))),
                            ValueField("resources",objectValue([
                                ValueField("max_output_bytes",integerValue(16777216)),ValueField("address_space_bytes",integerValue(536870912)),
                                ValueField("file_size_bytes",integerValue(1048576)),ValueField("open_files",integerValue(64)),
                                ValueField("processes",integerValue(32)),ValueField("cpu_seconds",integerValue(10))])),
                            ValueField("lifetime_ms",integerValue(180000)),ValueField("max_input_bytes",integerValue(262144)),
                            ValueField("max_output_bytes",integerValue(16777216)),ValueField("startup",objectValue([
                                ValueField("timeout_ms",integerValue(30000)),ValueField("max_input_bytes",integerValue(4096)),
                                ValueField("max_output_bytes",integerValue(16384)),ValueField("max_writes",integerValue(4))])),
                            ValueField("protocol_limits",objectValue([
                                ValueField("max_frame_bytes",integerValue(524288)),ValueField("max_input_bytes",integerValue(16384)),
                                ValueField("max_prepare_bytes",integerValue(131072)),ValueField("max_result_bytes",integerValue(262144)),
                                ValueField("max_directory_bytes",integerValue(65536)),ValueField("max_tools",integerValue(64)),
                                ValueField("call_timeout_ms",integerValue(60000))])),
                            ValueField("environment",objectValue([])),ValueField("credential_refs",listValue([]))])
                        let document=objectValue([ValueField("version",integerValue(1)),ValueField("plugins",listValue([
                            objectValue([ValueField("namespace",textValue("axyndra:shell")),ValueField("package_digest",textValue(digest)),
                                ValueField("configuration",objectValue([ValueField("version",integerValue(1)),ValueField("request_timeout_ms",integerValue(60000))])),
                                ValueField("max_instances",integerValue(16)),ValueField("services",listValue([service]))])]))])
                        let directory=product.settingsRoot+"/plugins"
                        if(!exists(Path(directory))){Directory.create(directory,recursive:true)}
                        let lifecyclePath=directory+"/lifecycle.json"
                        if(exists(Path(lifecyclePath))){
                            let original=parseUnifiedJson(String.fromUtf8(File.readFrom(lifecyclePath)),maxBytes:1048576)
                            let retained=ArrayList<AgentValue>()
                            for(entry in original.field("plugins").getOrThrow().items where entry.field("namespace").getOrThrow().text!="axyndra:shell"){retained.add(entry)}
                            retained.add(document.field("plugins").getOrThrow().items[0])
                            document.put("plugins",listValue(retained.toArray()))}
                        File.writeTo(lifecyclePath,stringifyUnifiedJson(document).toArray())
                        let selection=objectValue([ValueField("schema",textValue("axyndra.shell-tools/v1")),ValueField("namespace",textValue("axyndra:shell")),
                            ValueField("package_digest",textValue(digest)),ValueField("service_id",textValue("stdio")),ValueField("route",textValue("session"))])
                        File.writeTo(directory+"/shell-tools.json",stringifyUnifiedJson(selection).toArray())
                    }finally{payment.close()}
                }finally{digestSrc.close()}
            }finally{rootSrc.close()}
        }finally{nsSrc.close()}
    }finally{record.close()}
    startShellServiceForSession(product, thread)
}

func startShellServiceForSession(product:ProductRuntime, thread:SessionId):Unit{
    match(product.startPluginService(thread,"axyndra:shell","stdio","session",approvalDecision:ApprovalDecision.Approve,
        budget:ResourceLedger(budget:ResourceBudget(maxToolCalls:Some(1),maxConcurrentTools:1)))){
        case Result.Ok(ToolInvocationResult.Completed(value))=>
            try{if(value.isError){throw IllegalStateException("shell fixture service start rejected")}}
            finally{value.releasePayload()}
        case Result.Err(error)=>throw IllegalStateException("shell fixture service start: "+error.code)
        case _=>throw IllegalStateException("shell fixture service start did not complete")}
}
