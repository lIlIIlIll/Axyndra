package agent_host_runtime

import agent_domain.*
import tool_runtime.*
import agent_extension_runtime.{JavaScriptToolDescriptor, reserveNativeControlMetadata, nativeControlMetadataUsage113}
import agent_plugin_registry.*
import std.fs.*
import oros.json.*
import json_support.*
import std.unittest.*
import std.unittest.testmacro.*

private func registryDescriptorRecord159(value: PluginRegistryResult<ProductPluginRecord>): ProductPluginRecord {
    match (value) {
        case PluginRegistryResult.Ok(record) => record
        case PluginRegistryResult.Err(error) =>
            try { throw IllegalStateException("actual registry descriptor fixture failed") }
            finally { error.close() }
    }
}
private func registryDescriptorBorrowFrame159(owner: HostRegistryMountDescriptor159,
    original: OwnedPluginPackageDescriptor): Bool {
    let actual = owner.mountDescriptor159()
    actual.namespace == "pi:generation159" &&
        original.textEquals(PluginDescriptorText.Id, actual.id) &&
        original.textEquals(PluginDescriptorText.Version, actual.version) &&
        original.textEquals(PluginDescriptorText.Root, actual.root) &&
        original.textEquals(PluginDescriptorText.Entrypoint, actual.entrypoint) &&
        original.textEquals(PluginDescriptorText.ContentDigest, actual.contentDigest)
}
private func registryDescriptorThrowingCopyFrame1229(graph: HostRegistryCopiedGraph81): Unit {
    graph.bytes = Some("{\"partial\":[1,2,3]}".toArray())
    graph.source = Some(String.fromUtf8(graph.bytes.getOrThrow()))
    graph.document = Some(parseUnifiedJson(graph.source.getOrThrow()))
    throw IllegalStateException("actual private mount descriptor decode failure")
}
private func registryDescriptorUnknownCopyFrame1229(probe: LogicalJsonOwnerReservation): Unit {
    let payment = probe.deriveRetainedLease()
    payment.ensureRetainedPeak(65536)
    let graph = HostRegistryCopiedGraph81(payment)
    let owner = HostRegistryMountDescriptor159(graph)
    owner.beginPrivateCopyWork159(1048576)
    let held = probe.retainedCustodyUsage113()
    var earlyBorrowRefused = false
    try { let _ = owner.mountDescriptor159() }
    catch (_: LogicalJsonPayloadError) { earlyBorrowRefused = true }
    @Expect(earlyBorrowRefused)
    var failed = false
    try { registryDescriptorThrowingCopyFrame1229(graph) }
    catch (_: Exception) { owner.retainLegacy159(); failed = true }
    @Expect(failed)
    owner.returnedPrivateCopyFrame159()
    owner.returnedMountFrame159()
    @Expect(graph.bytes.isSome()); @Expect(graph.source.isSome()); @Expect(graph.document.isSome())
    let after = probe.retainedCustodyUsage113()
    @Expect(after[0], held[0]); @Expect(after[1], held[1]); @Expect(after[2], held[2])
}
private func registryDescriptorSaturatedCopyFrame1229(record: ProductPluginRecord,
    probe: LogicalJsonOwnerReservation): Bool {
    let descriptor = record.descriptor
    let copies = Array<?HostRegistryMountDescriptor159>(32, repeat: None<HostRegistryMountDescriptor159>)
    let floors = Array<?LogicalJsonOwnerReservation>(32, repeat: None<LogicalJsonOwnerReservation>)
    try {
        var saturated = false
        for (index in 0..floors.size) {
            try { floors[index] = Some(probe.acquireIndependentDataFrame(4096)) }
            catch (_: LogicalJsonPayloadError) { saturated = true; break }
        }
        if (!saturated) { throw IllegalStateException("original bank must reject another real message") }
        for (index in 0..copies.size) {
            let owner = match (hostRegistryMountDescriptorCopy159(descriptor)) {
                case Result.Ok(value) => value
                case Result.Err(_) => return false
            }
            copies[index] = Some(owner)
            if (!registryDescriptorBorrowFrame159(owner, descriptor)) { return false }
        }
        true
    } finally {
        // Every actual raw-descriptor helper returned; keep all copied DATA
        // alive until that point, then retire only those actual consumers.
        for (value in copies) { match (value) {
            case Some(owner) => owner.returnedMountFrame159(); case None => () } }
        for (value in floors) { match (value) {
            case Some(owner) => owner.close(); case None => () } }
    }
}
private func registryDescriptorSaturatedActualFrame1229(): Bool {
    let root = Directory.createTemp("/tmp").toString()
    var registry: ?PluginRegistry = None
    try {
        let directory = root + "/source/extensions/"
        Directory.create(directory, recursive: true)
        File.writeTo(root + "/source/package.json",
            "{\"name\":\"generation159\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"extensions/one.js\",\"extensions/two.js\",\"extensions/three.js\",\"extensions/four.js\",\"extensions/five.js\",\"extensions/six.js\",\"extensions/seven.js\",\"extensions/eight.js\"]}}".toArray())
        for (name in ["one", "two", "three", "four", "five", "six", "seven", "eight"]) {
            File.writeTo(directory + name + ".js",
                "throw new Error('MUST_NOT_EXECUTE_DURING_DATA_COPY');".toArray())
        }
        let actual = PluginRegistry(root + "/settings", root)
        registry = Some(actual)
        let record = registryDescriptorRecord159(actual.importLocal(root + "/source"))
        try {
            let probe = record.descriptor.deriveCopiedDataPayment(4096)
            try { registryDescriptorSaturatedCopyFrame1229(record, probe) }
            finally { probe.close() }
        } finally { record.close() }
    } finally {
        try { match (registry) { case Some(value) => value.close(); registry = None; case None => () } }
        finally { remove(root, recursive: true) }
    }
}
private func registryDescriptorActualFrame159(): Unit {
    let root = Directory.createTemp("/tmp").toString()
    var registry: ?PluginRegistry = None
    try {
        Directory.create(root + "/source-债/extensions", recursive: true)
        File.writeTo(root + "/source-债/package.json",
            "{\"name\":\"generation159\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"extensions/index.js\"]}}".toArray())
        File.writeTo(root + "/source-债/extensions/index.js",
            "throw new Error('MUST_NOT_EXECUTE_DURING_DATA_COPY');".toArray())
        let actual = PluginRegistry(root + "/settings", root)
        registry = Some(actual)
        let record = registryDescriptorRecord159(actual.importLocal(root + "/source-债"))
        try {
            let probe = record.descriptor.deriveCopiedDataPayment(4096)
            try {
                let before = probe.retainedCustodyUsage113()
                let bank = nativeControlMetadataUsage113()
                for (_ in 0..32) {
                    let owner = match (hostRegistryMountDescriptorCopy159(record.descriptor)) {
                        case Result.Ok(value) => value
                        case Result.Err(_) => throw IllegalStateException("actual descriptor copy was refused")
                    }
                    @Expect(probe.retainedCustodyUsage113()[0] > before[0])
                    @Expect(probe.retainedCustodyUsage113()[2], before[2] + 1)
                    @Expect(registryDescriptorBorrowFrame159(owner, record.descriptor))
                    // The exact raw-descriptor helper has physically returned.
                    owner.returnedMountFrame159()
                    let returned = probe.retainedCustodyUsage113()
                    @Expect(returned[0], before[0])
                    @Expect(returned[2], before[2])
                    @Expect(returned[1] >= before[1])
                    let custodyActual159b1 = nativeControlMetadataUsage113()
                    let custodyExpected159b1 = bank
                    @Expect(custodyActual159b1[0], custodyExpected159b1[0])
                    @Expect(custodyActual159b1[1], custodyExpected159b1[1])
                    var refused = false
                    try { let _ = owner.mountDescriptor159() }
                    catch (_: LogicalJsonPayloadError) { refused = true }
                    @Expect(refused)
                    owner.returnedMountFrame159()
                    let custodyActual159b2 = probe.retainedCustodyUsage113()
                    let custodyExpected159b2 = returned
                    @Expect(custodyActual159b2[0], custodyExpected159b2[0])
                    @Expect(custodyActual159b2[1], custodyExpected159b2[1])
                    @Expect(custodyActual159b2[2], custodyExpected159b2[2])
                }
            } finally { probe.close() }
        } finally { record.close() }
    } finally {
        try { match (registry) { case Some(value) => value.close(); registry = None; case None => () } }
        finally { remove(root, recursive: true) }
    }
}

// The actual Registry copy path retains the original Native bank. Deliberate
// unknown work uses a separate fixed bank, never another test's shared quota.
@Test
class HostRegistryMountDescriptor159Tests {
    @TestCase
    func actualRegistryCopiesReturnTheirCompleteGraphAfterThePrivateBorrowFrame159(): Unit {
        let before = nativeControlMetadataUsage113()
        let fixture = reserveNativeControlMetadata(65536)
        try { registryDescriptorActualFrame159() }
        finally { fixture.close() }
        let custodyActual159b3 = nativeControlMetadataUsage113()
        let custodyExpected159b3 = before
        @Expect(custodyActual159b3[0], custodyExpected159b3[0])
        @Expect(custodyActual159b3[1], custodyExpected159b3[1])
    }
    @TestCase
    func unknownPrivateParserFailureKeepsBothActualWorkAndRetainedData1229(): Unit {
        let probe = LogicalJsonOwnerBudget(maximumCharged: 33554432).acquire(65536)
        try { registryDescriptorUnknownCopyFrame1229(probe) }
        finally { probe.close() }
    }
    @TestCase
    func returnedPrivateWorkAllowsLiveDescriptorCopiesAtOriginalBankSaturation1229(): Unit {
        @Expect(registryDescriptorSaturatedActualFrame1229(), true)
    }
}

private func registryCatalogIdentityCopyFrame159(owner: HostRegistryMountDescriptor159): HostRegistryCatalogIdentity159 {
    hostRegistryCatalogIdentity159(owner, owner.mountDescriptor159())
}
private func registryCatalogDeclarationFrame159(data: HostRegistryCatalogIdentity159, catalog: ToolCatalog): Bool {
    let input = JavaScriptToolDescriptor("catalog159", description: "private schema 借用",
        inputSchemaJson: "{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}}")
    data.reserveTool159(input, "fixture-executor-159")
    let schema = match (decodeAgentValue(input.inputSchemaJson)) {
        case Result.Ok(value) => value
        case Result.Err(_) => throw IllegalStateException("catalog fixture schema did not decode")
    }
    let actual = ToolDescriptor(ModelToolDefinition("plugin." + data.namespace + "." + input.name,
        input.description, schema), Capability(CapabilityKind.ExtensionInvoke, resource: data.namespace),
        implementationVersion: "fixture-executor-159", implementationFingerprint: "fixture159:retained",
        capabilityResolver: Some({ _ => Capability(CapabilityKind.ExtensionInvoke, resource: data.namespace) }))
    // The independent existing streaming implementation must preserve the
    // constructor's original full recursive canonical schema identity.
    let empty = catalog.registerBatch([], dataPayment: Some(data))
    empty.isOk() && actual.schemaDigest == canonicalAgentValueSha256(schema) &&
        actual.implementationFingerprint == "fixture159:retained"
}
private func registryCatalogActualUnpublishedFrame159(): Unit {
    let root = Directory.createTemp("/tmp").toString()
    var registry: ?PluginRegistry = None
    try {
        Directory.create(root + "/source-债/extensions", recursive: true)
        File.writeTo(root + "/source-债/package.json",
            "{\"name\":\"generation159\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"extensions/index.js\"]}}".toArray())
        File.writeTo(root + "/source-债/extensions/index.js", "throw new Error('MUST_NOT_EXECUTE');".toArray())
        let actual = PluginRegistry(root + "/settings", root)
        registry = Some(actual)
        let record = registryDescriptorRecord159(actual.importLocal(root + "/source-债"))
        try {
            let probe = record.descriptor.deriveCopiedDataPayment(4096)
            try {
                let before = probe.retainedCustodyUsage113()
                let bank = nativeControlMetadataUsage113()
                for (_ in 0..16) {
                    let owner = match (hostRegistryMountDescriptorCopy159(record.descriptor)) {
                        case Result.Ok(value) => value
                        case Result.Err(_) => throw IllegalStateException("catalog fixture owner was refused")
                    }
                    let data = registryCatalogIdentityCopyFrame159(owner)
                    let copied = probe.retainedCustodyUsage113()
                    @Expect(copied[2], before[2] + 2)
                    data.beginCatalogConstruction159()
                    var duplicate = false
                    try { data.beginCatalogConstruction159() }
                    catch (_: LogicalJsonPayloadError) { duplicate = true }
                    @Expect(duplicate)
                    let catalog = ToolCatalog()
                    @Expect(registryCatalogDeclarationFrame159(data, catalog))
                    @Expect(probe.retainedCustodyUsage113()[0] > copied[0])
                    // No declaration was published. The empty Catalog still owns its snapshot source.
                    @Expect(!catalog.retireCatalogData159())
                    data.returnedCatalogConstruction159()
                    owner.returnedMountFrame159()
                    @Expect(catalog.retireCatalogData159())
                    let returned = probe.retainedCustodyUsage113()
                    @Expect(returned[0], before[0])
                    @Expect(returned[2], before[2])
                    @Expect(returned[1] >= before[1])
                    let custodyActual159b4 = nativeControlMetadataUsage113()
                    let custodyExpected159b4 = bank
                    @Expect(custodyActual159b4[0], custodyExpected159b4[0])
                    @Expect(custodyActual159b4[1], custodyExpected159b4[1])
                    var closed = false
                    try { data.beginCatalogConstruction159() }
                    catch (_: LogicalJsonPayloadError) { closed = true }
                    @Expect(closed)
                    data.returnedCatalogConstruction159()
                    let custodyActual159b5 = probe.retainedCustodyUsage113()
                    let custodyExpected159b5 = returned
                    @Expect(custodyActual159b5[0], custodyExpected159b5[0])
                    @Expect(custodyActual159b5[1], custodyExpected159b5[1])
                    @Expect(custodyActual159b5[2], custodyExpected159b5[2])
                }
            } finally { probe.close() }
        } finally { record.close() }
    } finally {
        try { match (registry) { case Some(value) => value.close(); registry = None; case None => () } }
        finally { remove(root, recursive: true) }
    }
}

@Test
class HostRegistryCatalogUnpublished159Tests {
    @TestCase
    func unpublishedRecursiveSchemaAndCallbackCopiesRetireAfterTheirActualHelper159(): Unit {
        let before = nativeControlMetadataUsage113()
        let fixture = reserveNativeControlMetadata(1048576)
        try { registryCatalogActualUnpublishedFrame159() }
        finally { fixture.close() }
        let custodyActual159b6 = nativeControlMetadataUsage113()
        let custodyExpected159b6 = before
        @Expect(custodyActual159b6[0], custodyExpected159b6[0])
        @Expect(custodyActual159b6[1], custodyExpected159b6[1])
    }
}

private func registryCatalogStagingCallFrame159(data: HostRegistryCatalogIdentity159,
    probe: LogicalJsonOwnerReservation, catalog: ToolCatalog): Bool {
    let before = probe.retainedCustodyUsage113()
    let answer = catalog.registerBatch([], dataPayment: Some(data))
    let marked = probe.retainedCustodyUsage113()
    // Both the temporary registration and the Catalog snapshot source are live.
    // Returning the private staging helper must not retire either one early.
    answer.isOk() && marked[2] == before[2] + 2 && marked[0] > before[0]
}
private func registryCatalogStagingActualFrame159(): Unit {
    let root = Directory.createTemp("/tmp").toString()
    var registry: ?PluginRegistry = None
    try {
        Directory.create(root + "/source-债/extensions", recursive: true)
        File.writeTo(root + "/source-债/package.json",
            "{\"name\":\"generation159\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"extensions/index.js\"]}}".toArray())
        File.writeTo(root + "/source-债/extensions/index.js", "throw new Error('MUST_NOT_EXECUTE');".toArray())
        let actual = PluginRegistry(root + "/settings", root)
        registry = Some(actual)
        let record = registryDescriptorRecord159(actual.importLocal(root + "/source-债"))
        try {
            let probe = record.descriptor.deriveCopiedDataPayment(4096)
            try {
                let before = probe.retainedCustodyUsage113()
                let bank = nativeControlMetadataUsage113()
                for (_ in 0..32) {
                    let owner = match (hostRegistryMountDescriptorCopy159(record.descriptor)) {
                        case Result.Ok(value) => value
                        case Result.Err(_) => throw IllegalStateException("catalog staging fixture owner was refused")
                    }
                    let data = registryCatalogIdentityCopyFrame159(owner)
                    data.beginCatalogConstruction159()
                    let catalog = ToolCatalog()
                    @Expect(registryCatalogStagingCallFrame159(data, probe, catalog))
                    @Expect(!catalog.retireCatalogData159())
                    let staged = probe.retainedCustodyUsage113()
                    data.returnedCatalogConstruction159()
                    let published = probe.retainedCustodyUsage113()
                    @Expect(published[2] + 1, staged[2])
                    @Expect(published[0] < staged[0])
                    owner.returnedMountFrame159()
                    @Expect(catalog.retireCatalogData159())
                    let after = probe.retainedCustodyUsage113()
                    @Expect(after[0], before[0])
                    @Expect(after[2], before[2])
                    @Expect(after[1] >= before[1])
                    let custodyActual159b7 = nativeControlMetadataUsage113()
                    let custodyExpected159b7 = bank
                    @Expect(custodyActual159b7[0], custodyExpected159b7[0])
                    @Expect(custodyActual159b7[1], custodyExpected159b7[1])
                }
            } finally { probe.close() }
        } finally { record.close() }
    } finally {
        try { match (registry) { case Some(value) => value.close(); registry = None; case None => () } }
        finally { remove(root, recursive: true) }
    }
}
@Test
class HostRegistryCatalogTemporary159Tests {
    @TestCase
    func actualCatalogStagingReturnsOnlyAfterBothPrivateFrames159(): Unit {
        let before = nativeControlMetadataUsage113()
        let fixture = reserveNativeControlMetadata(1048576)
        try { registryCatalogStagingActualFrame159() }
        finally { fixture.close() }
        let custodyActual159b8 = nativeControlMetadataUsage113()
        let custodyExpected159b8 = before
        @Expect(custodyActual159b8[0], custodyExpected159b8[0])
        @Expect(custodyActual159b8[1], custodyExpected159b8[1])
    }
}

// Write a genuine operator document from the temporary copied descriptor. Its
// bytes are consumed by File.writeTo before the complete helper returns.
private func registryReadonlyOperatorDocument159(owner: HostRegistryMountDescriptor159, settings: String): Unit {
    let descriptor = owner.mountDescriptor159()
    File.writeTo(settings + "/plugins/services.json", ("{\"version\":1,\"plugins\":[{\"namespace\":\"" +
        descriptor.namespace + "\",\"package_digest\":\"" + descriptor.contentDigest +
        "\",\"configuration\":{},\"requests\":[],\"credentials\":[]}]}").toArray())
}
private func registryReadonlyConfigurationActual159(): HostPluginHttpConfiguration {
    let root = Directory.createTemp("/tmp").toString()
    var registry: ?PluginRegistry = None
    try {
        Directory.create(root + "/source/extensions", recursive: true)
        File.writeTo(root + "/source/package.json",
            "{\"name\":\"generation159\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"extensions/index.js\"]}}".toArray())
        File.writeTo(root + "/source/extensions/index.js", "throw new Error('NO_EXECUTION_IN_DATA_TEST');".toArray())
        let actual = PluginRegistry(root + "/settings", root)
        registry = Some(actual)
        let record = registryDescriptorRecord159(actual.importLocal(root + "/source"))
        try {
            let writer = hostRegistryMountDescriptorCopy159(record.descriptor).value().getOrThrow()
            registryReadonlyOperatorDocument159(writer, root + "/settings")
            writer.returnedMountFrame159()
            let probe = record.descriptor.deriveCopiedDataPayment(4096)
            try {
                let before = probe.retainedCustodyUsage113()
                var last: ?HostPluginHttpConfiguration = None
                for (_ in 0..32) {
                    let configuration = hostReadonlyConfiguration159(record.descriptor, root + "/settings").value().getOrThrow()
                    @Expect(configuration.namespace, "pi:generation159")
                    @Expect(configuration.stillCurrent().isOk(), true)
                    let after = probe.retainedCustodyUsage113()
                    @Expect(after[0], before[0]); @Expect(after[2], before[2])
                    last = Some(configuration)
                }
                last.getOrThrow()
            } finally { probe.close() }
        } finally { record.close() }
    } finally {
        try { match (registry) { case Some(value) => value.close(); case None => () } }
        finally { remove(root, recursive: true) }
    }
}

@Test
class HostReadonlyConfigurationView159Tests {
    @TestCase
    func operatorConfigurationOutlivesReturnedRegistryCopiesWithoutRetainingTheirLoans(): Unit {
        let before = nativeControlMetadataUsage113()
        let fixture = reserveNativeControlMetadata(65536)
        let configuration = try { registryReadonlyConfigurationActual159() }
            finally { fixture.close() }
        @Expect(configuration.namespace, "pi:generation159")
        @Expect(configuration.packageDigest.startsWith("sha256:"), true)
        let after = nativeControlMetadataUsage113()
        @Expect(after[0], before[0]); @Expect(after[1], before[1])
    }
}


// Exercise the public owned-descriptor overload. Operator configuration is
// separately parsed caller DATA; it must outlive the temporary Registry copy.
private func publicHttpConfigurationDigestFrame226(bytes: OwnedRegistryUtf8,
    fixture: LogicalJsonOwnerReservation): String {
    let count=bytes.byteCount
    fixture.ensureRetainedPeak(1048576+count*32)
    let copied=Array<UInt8>(count,repeat:0)
    for(index in 0..count){copied[index]=bytes.byteAt(index)}
    String.fromUtf8(copied)
}
private func publicHttpConfigurationLoadBody226(fixture: LogicalJsonOwnerReservation): Unit {
    if(!exists(Path("target"))){Directory.create("target",recursive:true)}
    let root=Directory.createTemp("target").toString()
    var registry:?PluginRegistry=None
    var saved:?HostPluginHttpConfiguration=None
    try {
        Directory.create(root+"/source/extensions",recursive:true)
        File.writeTo(root+"/source/package.json",
            "{\"name\":\"http-copy226\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"extensions/index.js\"]}}".toArray())
        File.writeTo(root+"/source/extensions/index.js","throw new Error('DATA_ONLY_MUST_NOT_EXECUTE');".toArray())
        let actual=PluginRegistry(root+"/settings",root);registry=Some(actual)
        let record=match(actual.importLocal(root+"/source")){
            case PluginRegistryResult.Ok(value)=>value
            case PluginRegistryResult.Err(error)=>try{throw IllegalStateException("public configuration import failed")}finally{error.close()}}
        try {
            let bytes=match(record.descriptor.copyText(PluginDescriptorText.ContentDigest)){
                case PluginRegistryResult.Ok(value)=>value
                case PluginRegistryResult.Err(error)=>try{throw IllegalStateException("public configuration digest copy failed")}finally{error.close()}}
            let digest=try{publicHttpConfigurationDigestFrame226(bytes,fixture)}finally{bytes.close()}
            let settings=root+"/settings"
            File.writeTo(settings+"/plugins/services.json",("{\"version\":1,\"plugins\":[{\"namespace\":\"pi:http-copy226\",\"package_digest\":"+
                quoteUnifiedJson(digest)+",\"configuration\":{\"note\":\"配置雪\"},\"requests\":[],\"credentials\":[]}]}").toArray())
            let probe=record.descriptor.deriveCopiedDataPayment(4096)
            try {
                let before=probe.retainedCustodyUsage113()
                for(index in 0..32){
                    if(index==16){File.writeTo(settings+"/plugins/services.json","{".toArray())}
                    let result=loadHostPluginHttpConfiguration(settings,record.descriptor)
                    if(index<16){
                        let value=result.value().getOrThrow()
                        @Expect(value.namespace,"pi:http-copy226")
                        @Expect(value.packageDigest,digest)
                        @Expect(value.configuration.field("note").getOrThrow().text,"配置雪")
                        @Expect(value.stillCurrent().isOk())
                        saved=Some(value)
                    }else{
                        @Expect(result.error().getOrThrow().code,"plugin.http_configuration_invalid")
                    }
                    let after=probe.retainedCustodyUsage113()
                    @Expect(after[0],before[0])
                    @Expect(after[2],before[2])
                }
            }finally{probe.close()}
        }finally{record.close()}
        actual.close();registry=None
        // The complete public loader and original Registry scopes have ended.
        // Only separately parsed operator DATA survives, paid by the fixture.
        @Expect(saved.getOrThrow().namespace,"pi:http-copy226")
        @Expect(saved.getOrThrow().configuration.field("note").getOrThrow().text,"配置雪")
    }finally{
        try{match(registry){case Some(value)=>value.close();case None=>()}}
        finally{remove(root,recursive:true)}
    }
}
@Test
class HostPublicHttpConfigurationCopy226Tests {
    @TestCase
    func publicHttpConfigurationLoadsRetireOnlyTheTemporaryDescriptorCopies226(): Unit {
        let before=nativeControlMetadataUsage113()
        let fixture=reserveNativeControlMetadata(1048576)
        try{publicHttpConfigurationLoadBody226(fixture)}finally{fixture.close()}
        let after=nativeControlMetadataUsage113()
        @Expect(after[0],before[0])
        @Expect(after[1],before[1])
    }
}
