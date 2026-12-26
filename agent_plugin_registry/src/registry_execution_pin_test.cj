package agent_plugin_registry

import std.fs.*
import std.collection.*
import std.unittest.*
import std.unittest.testmacro.*
import agent_domain.*
import agent_extension_runtime.{PluginPackageLaunchError, nativeControlMetadataCapacity113,
    reserveNativeControlMetadata, reserveNativeObservationBuffer}

// Diagnostic only: existing native path stat, no new Source gate or C API.
foreign func axyndra_read_view_probe(path:CString,output:CPointer<UInt8>,capacity:Int64):Int32
private func registryRewriteIdentity339a(path:String):String{
    unsafe{
        let name=LibC.mallocCString(path);let buffer=LibC.malloc<UInt8>(count:256)
        try{
            let code=axyndra_read_view_probe(name,buffer,256)
            if(code!=0){return "probe-error:"+code.toString()}
            CString(buffer).toString()
        }finally{LibC.free(buffer);LibC.free(name)}
    }
}
private func registryRewriteBytesEqual339a(left:Array<Byte>,right:Array<Byte>):Bool{
    if(left.size!=right.size){return false}
    for(index in 0..left.size){if(left[index]!=right[index]){return false}}
    true
}
private func pinRequire<T>(value:PluginImportResult<T>):T {
    match(value){case PluginImportResult.Ok(selected)=>selected
        case PluginImportResult.Err(error)=>throw IllegalStateException(error.code+": "+error.message)}
}
private func pinCode<T>(value:PluginImportResult<T>):String {
    match(value){case PluginImportResult.Ok(_)=>"unexpected-success";case PluginImportResult.Err(error)=>error.code}
}
private func pinRequire<T>(value:PluginRegistryResult<T>):T {
    match(value){case PluginRegistryResult.Ok(selected)=>selected
        case PluginRegistryResult.Err(error)=>throw registryTestOwnedFailure78(error)}
}
private func pinCode<T>(value:PluginRegistryResult<T>):String {
    match(value){case PluginRegistryResult.Ok(_)=>"unexpected-success"
        case PluginRegistryResult.Err(error)=>registryTestOwnedCode78(error)}
}
private class RegistryPinFixture {
    let root:String
    let registry:PluginRegistry
    let record:ProductPluginRecord
    private let peers=ArrayList<PluginRegistry>()
    init(){
        let path=Directory.createTemp("/tmp").toString();root=path
        let actual=PluginRegistry(path+"/settings",path);registry=actual
        try {
        let imported=registryFixtureRecord(actual.importLocal(registryFixturePackage(path,"1.0.0")))
        record=registryFixtureRecord(actual.setEnabled("pi:minimal-fixture",true)); imported.close()
        }catch(error:Exception){actual.close();throw error}
    }
    func pin():PluginRegistryExecutionPin {pinRequire(registry.captureExecutionPin(record))}
    func peer():PluginRegistry {
        let result=PluginRegistry(root+"/settings",root);peers.add(result);result
    }
    func close():Unit {
        for(peer in peers){peer.close()};peers.clear()
        record.close(); try{registry.close()}finally{remove(root,recursive:true)}
    }
}

private class RegistryPinLaunchCounter {
    var value: Int64 = 0
}

@Test
class RegistryExecutionPinTests {
    @TestCase
    func copyRefusalStopsBeforeLaunchAndLeavesThePinReusable(): Unit {
        let root = registryLayerTmpfsRoot().getOrThrow()
        let owners = RegistryTestOwners()
        try {
            let fixture = RegistryLayerFixture(root, "layer-budget", "1.0.0",
                "library".toArray(), "executable".toArray())
            let registry = owners.openRegistry(root + "/settings", root)
            pinRequire(registry.importLocal(fixture.root)).close()
            let record = pinRequire(registry.setEnabled("axyndra:layer-budget", true))
            try {
                let pin = pinRequire(registry.captureExecutionPin(record))
                try {
                    let snapshot = registryLayerRecordRoot(record)
                    let launches = RegistryPinLaunchCounter()
                    let copies = RegistryPinLaunchCounter()
                    let refused = pin.withLaunchFiles<Int64>(snapshot, { _ =>
                        copies.value += 1
                        if (copies.value == 2) {
                            throw PluginPackageLaunchError("plugin.runtime_copy_capacity", "private copy details")
                        }
                    }, { files => launches.value += 1; files.size })
                    @Expect(pinCode(refused), "plugin.runtime_copy_capacity")
                    @Expect(copies.value, 2)
                    @Expect(launches.value, 0)
                    let retry = pin.withLaunchFiles<Int64>(snapshot, { _ => () },
                        { files => launches.value += 1; files.size })
                    @Expect(pinRequire(retry), 2)
                    @Expect(launches.value, 1)
                } finally { pin.close() }
            } finally { record.close() }
        } finally { owners.close(); remove(root, recursive: true) }
    }

    @TestCase
    func logicalLaunchPressureKeepsMetadataCodeAndDoesNotRevokePin(): Unit {
        let fixture = RegistryPinFixture()
        let pin = fixture.pin()
        try {
            registryTestWithRoot78(fixture.record, { root =>
                let pressure = reserveNativeControlMetadata(1)
                try {
                    let refused = pin.withLaunchFiles<Int64>(root, { _ => () }, { _ =>
                        // The live Registry already holds part of this same bank.
                        pressure.ensureRetainedPeak(nativeControlMetadataCapacity113())
                        0
                    })
                    @Expect(pinCode(refused), "plugin.registry_metadata_capacity")
                } finally { pressure.close() }
                @Expect(pin.current().isOk())
            })
        } finally { pin.close(); fixture.close() }
    }

    @TestCase
    func launchUsesInstalledRootAndRejectsSameSizeMemberReplacementBeforeSpawn(): Unit {
        let fixture = RegistryPinFixture()
        let pin = fixture.pin()
        try {
            registryTestWithRoot78(fixture.record, { root =>
                // The launch callback escapes this scope, so it cannot capture
                // a mutable local; the counter is a small heap-owned holder.
                let launches = RegistryPinLaunchCounter()
                let reserve: (Int64) -> Unit = { _ => throw IllegalStateException("v2 launch cannot reserve a layer copy") }
                let admitted = pin.withLaunchFiles<Int64>(root, reserve, { files =>
                    launches.value += 1; files.size
                })
                @Expect(pinRequire(admitted), 0)
                let other = pin.withLaunchFiles<Int64>(fixture.root, reserve, { _ => launches.value += 1; 0 })
                @Expect(pinCode(other), "plugin.registry_execution_stale")
                let entry = root + "/extensions/index.js"
                let bytes = File.readFrom(entry)
                bytes[0] = b'!'
                File.writeTo(entry, bytes)
                let replaced = pin.withLaunchFiles<Int64>(root, reserve, { _ => launches.value += 1; 0 })
                @Expect(pinCode(replaced), "plugin.registry_execution_stale")
                @Expect(launches.value, 1)
            })
        } finally { pin.close(); fixture.close() }
    }

    @TestCase
    func secondRealRegistryDisableInvalidatesHeldPinAndCannotBeRearmedByRecordData():Unit {
        let f=RegistryPinFixture();let pin=f.pin()
        try{@Expect(pin.current().isOk())
            let _=pinRequire(f.peer().setEnabled("pi:minimal-fixture",false))
            @Expect(pinCode(pin.current()),"plugin.registry_execution_stale")
            @Expect(!f.registry.captureExecutionPin(f.record).isOk())
            @Expect(pinCode(pin.current()),"plugin.registry_execution_stale")
        }finally{pin.close();f.close()}
    }
    @TestCase
    func disableEnableAbaKeepsOldGenerationRevokedEvenWhenFinalEnabledBytesMatch():Unit {
        let f=RegistryPinFixture();let pin=f.pin()
        try{let other=f.peer();let _=pinRequire(other.setEnabled("pi:minimal-fixture",false))
            let enabled=pinRequire(other.setEnabled("pi:minimal-fixture",true))
            @Expect(pinCode(pin.current()),"plugin.registry_execution_stale")
            let replacement=pinRequire(f.registry.captureExecutionPin(enabled))
            try{@Expect(replacement.current().isOk());@Expect(!pin.current().isOk())}finally{replacement.close()}
        }finally{pin.close();f.close()}
    }
    @TestCase
    func activeShortLeaseBlocksActualWriterAndClosingPinDoesNotDropThatLease():Unit {
        let f=RegistryPinFixture();let pin=f.pin();let lease=pinRequire(pin.enter())
        try{pin.close()
            @Expect(pinCode(f.peer().setEnabled("pi:minimal-fixture",false)),"plugin.registry_busy")
            @Expect(!pin.current().isOk())
            lease.close();lease.close()
            @Expect(!pinRequire(f.peer().setEnabled("pi:minimal-fixture",false)).enabled)
        }finally{lease.close();pin.close();f.close()}
    }
    @TestCase
    func writerBusyDoesNotPermanentlyRevokeAnUnchangedPin():Unit {
        let f=RegistryPinFixture();let pin=f.pin()
        try{let writer=PluginRegistryWriterFence(f.root+"/settings",f.root)
            try{@Expect(pinCode(pin.current()),"plugin.registry_busy")}finally{writer.close()}
            @Expect(pin.current().isOk())
        }finally{pin.close();f.close()}
    }
    @TestCase
    func exactContentAndRetainedInodeRejectUnchangedLengthRewriteAndPathReplacement():Unit {
        for(replacePath in [false,true]){let f=RegistryPinFixture()
            let path=f.root+"/settings/plugins/lock.jsonl"
            let beforePin339a=registryRewriteIdentity339a(path);let pin=f.pin()
            try{let original=File.readFrom(path);let afterPin339a=registryRewriteIdentity339a(path)
                if(replacePath){rename(path,to:path+".old");File.writeTo(path,original)}
                else{File.writeTo(path,original)}
                let afterRewrite339a=registryRewriteIdentity339a(path)
                let equal339a=registryRewriteBytesEqual339a(File.readFrom(path),original)
                let code339a=pinCode(pin.current())
                println("registry-rewrite339a replacePath="+replacePath.toString()+
                    " beforePin="+beforePin339a+" afterPin="+afterPin339a+
                    " afterRewrite="+afterRewrite339a+" completeBytesEqual="+equal339a.toString()+" current="+code339a)
                @Expect(code339a,"plugin.registry_execution_stale")
            }finally{pin.close();f.close()}}
    }
    @TestCase
    func workspacePublicationMarkerAndGrantChangeNeverAuthorizeOldMountedGeneration():Unit {
        for(marker in [false,true]){let f=RegistryPinFixture();let pin=f.pin()
            try{if(marker){let writer=PluginRegistryWriterFence(f.root+"/settings",f.root)
                    try{writer.publication(true)}finally{writer.close()}}
                else{let _=pinRequire(f.peer().importLocal(registryFixturePackage(f.root,"2.0.0"),PluginInstallScope.Workspace))}
                @Expect(!pin.current().isOk())
                @Expect(!pin.current().isOk())
            }finally{pin.close();f.close()}}
    }
    @TestCase
    func absentWorkspaceMetadataBecomingPresentRevokesUserPinConservatively():Unit {
        let f=RegistryPinFixture();let pin=f.pin()
        try{@Expect(!exists(Path(f.root+"/.axyndra/plugins/lock.jsonl")))
            let _=pinRequire(f.peer().importLocal(registryFixturePackage(f.root,"2.0.0"),PluginInstallScope.Workspace))
            @Expect(pinCode(pin.current()),"plugin.registry_execution_stale")
        }finally{pin.close();f.close()}
    }
    @TestCase
    func heldMetadataRejectsSymlinkSubstitutionAndDoesNotFollowExternalContent():Unit {
        let f=RegistryPinFixture();let pin=f.pin()
        try{let path=f.root+"/settings/plugins/lock.jsonl";let original=File.readFrom(path)
            let external=f.root+"/outside";File.writeTo(external,original)
            remove(path);SymbolicLink.create(path,to:external)
            @Expect(pinCode(pin.current()),"plugin.registry_execution_stale")
            @Expect(File.readFrom(external),original)
        }finally{pin.close();f.close()}
    }
    @TestCase
    func unchangedOwnedBytePinValidatesUnderBankPressureButRejectsMutation1234():Unit {
        let f=RegistryPinFixture()
        try{
            let pin=f.pin()
            try{
                let pressure=f.record.descriptor.deriveCopiedDataPayment(4096)
                let guards=Array<?LogicalJsonFixedBufferReservation>(16,repeat:None<LogicalJsonFixedBufferReservation>)
                try{
                    let path=f.root+"/settings/plugins/lock.jsonl"
                    let changed=(String.fromUtf8(File.readFrom(path))+" ").toArray()
                    for(index in 0..guards.size){guards[index]=Some(reserveNativeObservationBuffer())}
                    var refused=false
                    for(step in 1..257){
                        try{pressure.ensureRetainedPeak(step*1048576)}
                        catch(_:LogicalJsonPayloadError){refused=true;break}
                    }
                    @Expect(refused)
                    // Unfilled, caller-owned guard reservations accepted no DATA.
                    // Returning them leaves room for the real short admission,
                    // not another decoded Registry-load working graph.
                    for(index in 0..guards.size){
                        guards[index].getOrThrow().close();guards[index]=None<LogicalJsonFixedBufferReservation>}
                    @Expect(pin.current().isOk())
                    File.writeTo(path,changed)
                    @Expect(pinCode(pin.current()),"plugin.registry_execution_stale")
                }finally{
                    for(guard in guards){match(guard){case Some(value)=>value.close();case None=>()}}
                    pressure.close()
                }
            }finally{pin.close()}
        }finally{f.close()}
    }
}
