package agent_plugin_registry

import agent_extension_runtime.*
import std.collection.*
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*

// Focused runtime-layer store tests. Every package is built from real bytes and
// inspected by the production verifier; nothing injects a digest, a row, or a
// sealing result. Native helpers are called through the production FFI.
private let layerTestSdk: String = "[2.1.0,3.0.0)"

foreign func axyndra_layer_probe_directory(path: CString): Int32
foreign func axyndra_layer_merkle_path(path: CString, output: CPointer<UInt8>): Int32
foreign func axyndra_layer_prepare_directory(path: CString): Int32
foreign func axyndra_layer_same_file(left: CString, right: CString): Int32

// The unsealed fs-verity digest of a real file, computed by the same native
// construction the verifier uses. Fixtures therefore declare exactly the value
// production will independently prove against the same bytes.
func registryLayerFileDigest(path: String): String {
    unsafe {
        let name = LibC.mallocCString(path)
        let output = Array<UInt8>(65, repeat: 0)
        try {
            let raw = acquireArrayRawData(output)
            try {
                if (axyndra_layer_merkle_path(name, raw.pointer) != 0) {
                    throw IllegalStateException("layer fixture digest could not be measured")
                }
            } finally { releaseArrayRawData(raw) }
        } finally { LibC.free(name) }
        var text = ArrayList<UInt8>()
        for (index in 0..64) { text.add(output[index]) }
        String.fromUtf8(text.toArray())
    }
}

func registryLayerProbe(path: String): Int32 {
    unsafe {
        let name = LibC.mallocCString(path)
        try { axyndra_layer_probe_directory(name) } finally { LibC.free(name) }
    }
}

// Test-only inode identity probe; production uses the same native entry point
// internally but does not export a Cangjie wrapper.
func pluginLayerSameFile(left: String, right: String): Bool {
    unsafe {
        let first = LibC.mallocCString(left)
        try {
            let second = LibC.mallocCString(right)
            try { axyndra_layer_same_file(first, second) } finally { LibC.free(second) }
        } finally { LibC.free(first) }
    } == 1
}

func registryLayerPrepare(path: String): Int32 {
    unsafe {
        let name = LibC.mallocCString(path)
        try { axyndra_layer_prepare_directory(name) } finally { LibC.free(name) }
    }
}

// One opt-in v3 package: a shared `lib/` object plus a version-local native
// entrypoint, both described by the marker from their real measured bytes.
class RegistryLayerFixture {
    let root: String
    let libraryBytes: Array<Byte>
    let entryBytes: Array<Byte>
    let libraryDigest: String
    let entryDigest: String
    let libraryExecutable: Bool
    let entryExecutable: Bool

    init(parent: String, name: String, version: String, library: Array<Byte>, entry: Array<Byte>,
        libraryExecutable!: Bool = true, entryExecutable!: Bool = true) {
        root = parent + "/" + name + "-" + version
        libraryBytes = library
        entryBytes = entry
        this.libraryExecutable = libraryExecutable
        this.entryExecutable = entryExecutable
        Directory.create(root + "/lib", recursive: true)
        Directory.create(root + "/bin", recursive: true)
        File.writeTo(root + "/lib/libruntime.so", library)
        File.writeTo(root + "/bin/native-plugin", entry)
        let _ = FileInfo(root + "/lib/libruntime.so").setExecutable(libraryExecutable)
        let _ = FileInfo(root + "/bin/native-plugin").setExecutable(entryExecutable)
        libraryDigest = registryLayerFileDigest(root + "/lib/libruntime.so")
        entryDigest = registryLayerFileDigest(root + "/bin/native-plugin")
        File.writeTo(root + "/axyndra.plugin.json", (
            "{\"id\":\"" + name + "\",\"version\":\"" + version + "\"," +
            "\"entry_kind\":\"native-executable\",\"entrypoint\":\"bin/native-plugin\"," +
            "\"sdk_range\":\"" + layerTestSdk + "\",\"protocol_range\":\"axyndra-js-host-v2\"," +
            "\"capabilities\":[\"process.channel\"]," +
            "\"contributions\":[{\"kind\":\"service\",\"name\":\"session\"," +
            "\"supports_preparation_reference\":true}]}").toArray())
        let row = "{\"path\":\"lib/libruntime.so\",\"bytes\":" + library.size.toString() +
            ",\"executable\":" + libraryExecutable.toString() +
            ",\"verity_sha256\":\"" + libraryDigest + "\"}"
        let entryRow = "{\"path\":\"bin/native-plugin\",\"bytes\":" + entry.size.toString() +
            ",\"executable\":" + entryExecutable.toString() +
            ",\"verity_sha256\":\"" + entryDigest + "\"}"
        File.writeTo(root + "/axyndra.runtime-layer.json", (
            "{\"schema\":\"axyndra.runtime-layer/v1\",\"libraries\":[" + row +
            "],\"entrypoint\":" + entryRow + "}").toArray())
    }

}

private func layerTestRecord(value: PluginRegistryResult<ProductPluginRecord>): ProductPluginRecord {
    match (value) {
        case PluginRegistryResult.Ok(record) => record
        case PluginRegistryResult.Err(error) => throw registryTestOwnedFailure78(error)
    }
}

private func layerTestFailure(value: PluginImportResult<Unit>): String {
    match (value) {
        case PluginImportResult.Ok(_) => ""
        case PluginImportResult.Err(error) => error.message
    }
}

func registryLayerRecordRoot(record: ProductPluginRecord): String {
    let bytes = match (record.descriptor.copyText(PluginDescriptorText.Root)) {
        case PluginRegistryResult.Ok(value) => value
        case PluginRegistryResult.Err(error) => throw registryTestOwnedFailure78(error)
    }
    try {
        let result = Array<UInt8>(bytes.byteCount, repeat: 0)
        for (index in 0..result.size) { result[index] = bytes.byteAt(index) }
        String.fromUtf8(result)
    } finally { bytes.close() }
}

func registryLayerObjectRoot(settings: String, workspace: String): String {
    pluginRuntimeLayerObjectsRoot(settings, workspace, PluginInstallScope.User)
}

// Production re-verification of an installed snapshot is ordinary inspection:
// it recomputes the tree digest from current bytes, so sealed sharing and
// private copies are both proved without any stored row.
func registryLayerVerified(snapshot: String): Bool {
    match (inspectPluginPackage(snapshot)) {
        case PluginPackageResult.Ok(_) => true
        case PluginPackageResult.Err(_) => false
    }
}


func registryLayerBytesEqual(left: Array<Byte>, right: Array<Byte>): Bool {
    if (left.size != right.size) { return false }
    for (index in 0..left.size) { if (left[index] != right[index]) { return false } }
    true
}

// A temporary directory on a filesystem that really lacks fs-verity support,
// or None when this host offers none. The probe is the production capability
// probe, so the choice cannot be faked.
func registryLayerTmpfsRoot(): ?String {
    for (base in ["/dev/shm", "/tmp"]) {
        if (!exists(Path(base))) { continue }
        let path = try { Directory.createTemp(base).toString() } catch (_: Exception) { continue }
        if (!exists(Path(path))) { continue }
        let probe = registryLayerProbe(path)
        if (probe == pluginLayerOutcomeUnsupported) {
            return Some(try { canonicalize(Path(path)).toString() } catch (_: Exception) { path })
        }
        try { remove(Path(path), recursive: true) } catch (_: Exception) { () }
    }
    None
}

// The declared rows must describe the real bytes; this pins the fixture and
// the production verifier to the same measurement.
@Test
class RegistryRuntimeLayerFixtureTests {
    @TestCase
    func fixtureMarkerRowsAreProvedByProductionInspection(): Unit {
        let root = canonicalize(Directory.createTemp(".")).toString()
        try {
            let fixture = RegistryLayerFixture(root, "layer-fixture", "1.0.0",
                Array<Byte>(9001, { index => UInt8(index % 251) }),
                Array<Byte>(5000, { index => UInt8((index * 7) % 253) }))
            // Ordinary inspection verifies the same bytes but never retains
            // rows; only the explicit transient variant exposes them.
            let ordinary = match (inspectPluginPackage(fixture.root)) {
                case PluginPackageResult.Ok(value) => value
                case PluginPackageResult.Err(error) =>
                    throw IllegalStateException(error.code + ": " + error.message)
            }
            @Expect(ordinary.runtimeLayer.isNone(), true)
            let inspected = match (inspectPluginPackageWithRuntimeLayer(fixture.root)) {
                case PluginPackageResult.Ok(value) => value
                case PluginPackageResult.Err(error) =>
                    throw IllegalStateException(error.code + ": " + error.message)
            }
            @Expect(inspected.contentDigest, ordinary.contentDigest)
            @Expect(inspected.runtimeLayer.isSome(), true)
            let layer = inspected.runtimeLayer.getOrThrow()
            @Expect(layer.libraries.size, 1)
            @Expect(layer.libraries[0].path, "lib/libruntime.so")
            @Expect(layer.libraries[0].veritySha256, fixture.libraryDigest)
            @Expect(layer.entrypoint.path, "bin/native-plugin")
            @Expect(layer.entrypoint.veritySha256, fixture.entryDigest)
            // A changed library byte is rejected by the same inspection.
            File.writeTo(fixture.root + "/lib/libruntime.so",
                Array<Byte>(9001, { index => UInt8((index + 1) % 251) }))
            match (inspectPluginPackageWithRuntimeLayer(fixture.root)) {
                case PluginPackageResult.Ok(_) => @Expect(false)
                case PluginPackageResult.Err(_) => ()
            }
        } finally { remove(root, recursive: true) }
    }

    @TestCase
    func legacyPackageHasNoRuntimeLayerAndKeepsV2Digest(): Unit {
        let root = canonicalize(Directory.createTemp(".")).toString()
        try {
            let inspected = match (inspectPluginPackage(registryFixturePackage(root, "1.0.0"))) {
                case PluginPackageResult.Ok(value) => value
                case PluginPackageResult.Err(error) =>
                    throw IllegalStateException(error.code + ": " + error.message)
            }
            @Expect(inspected.runtimeLayer.isNone(), true)
            @Expect(inspected.contentDigest.startsWith("sha256:"), true)
        } finally { remove(root, recursive: true) }
    }
}

@Test
class RegistryRuntimeLayerInstallTests {
    @TestCase
    func standaloneV3PackageInstallsItsOwnSealedMembersWithNoHostLibraries(): Unit {
        let owners = RegistryTestOwners()
        let root = canonicalize(Directory.createTemp(".")).toString()
        try {
            let settings = root + "/settings"
            let fixture = RegistryLayerFixture(root, "layer-i", "1.0.0",
                Array<Byte>(12000, { index => UInt8(index % 249) }),
                Array<Byte>(7000, { index => UInt8((index * 3) % 247) }))
            // Full PTY starts the host in a workspace with a parent-relative settings root.
            let cwd = canonicalize(Path("."))
            let relativeSettings = "../" + cwd.fileName + "/" + Path(root).fileName + "/settings"
            let registry = owners.openRegistry(relativeSettings, root)
            let record = layerTestRecord(registry.importLocal(fixture.root))
            let snapshot = registryLayerRecordRoot(record)
            @Expect(snapshot.startsWith(pluginSnapshotPackageRoot(settings, root,
                PluginInstallScope.User)), true)
            @Expect(registryLayerVerified(snapshot), true)
            // The shared object store holds the same sealed library inode.
            let object = registryLayerObjectRoot(settings, root) + "/" +
                pluginRuntimeLayerObjectName(fixture.libraryDigest, true)
            @Expect(exists(Path(object)), true)
            @Expect(pluginLayerSameFile(snapshot + "/lib/libruntime.so", object), true)
            // The entrypoint is version-local, not a shared object.
            @Expect(pluginLayerSameFile(snapshot + "/bin/native-plugin", object), false)
            // Sealed members cannot be rewritten even by their owner.
            var rewritable = false
            try { let file = File(object, OpenMode.Write); file.close(); rewritable = true }
            catch (_: Exception) { rewritable = false }
            @Expect(rewritable, false)
        } finally {
            owners.close(); remove(root, recursive: true)
        }
    }

    @TestCase
    func twoSnapshotsShareOneSealedObjectAndKeepIndependentEntrypoints(): Unit {
        let owners = RegistryTestOwners()
        let root = canonicalize(Directory.createTemp(".")).toString()
        try {
            let settings = root + "/settings"
            let shared = Array<Byte>(9000, { index => UInt8(index % 241) })
            let first = RegistryLayerFixture(root, "layer-a", "1.0.0", shared,
                Array<Byte>(3000, { index => UInt8(index % 239) }))
            let second = RegistryLayerFixture(root, "layer-b", "1.0.0", shared,
                Array<Byte>(3001, { index => UInt8((index * 5) % 237) }))
            let registry = owners.openRegistry(settings, root)
            let firstRoot = registryLayerRecordRoot(layerTestRecord(registry.importLocal(first.root)))
            let secondRoot = registryLayerRecordRoot(layerTestRecord(registry.importLocal(second.root)))
            @Expect(firstRoot != secondRoot, true)
            @Expect(pluginLayerSameFile(firstRoot + "/lib/libruntime.so",
                secondRoot + "/lib/libruntime.so"), true)
            @Expect(pluginLayerSameFile(firstRoot + "/bin/native-plugin",
                secondRoot + "/bin/native-plugin"), false)
            var stored: Int64 = 0
            for (entry in Directory.readFrom(registryLayerObjectRoot(settings, root))) {
                if (entry.isRegular()) { stored++ }
            }
            @Expect(stored, 1)
            @Expect(registryLayerVerified(firstRoot), true)
            @Expect(registryLayerVerified(secondRoot), true)
        } finally {
            owners.close(); remove(root, recursive: true)
        }
    }

    // The fs-verity digest covers bytes only, so identical bytes with different
    // execute modes are distinct valid members. Each must get its own object
    // name and neither may be chmod-ed into the other.
    @TestCase
    func identicalBytesWithDifferentModesAreDistinctIndependentInstalls(): Unit {
        let owners = RegistryTestOwners()
        let root = canonicalize(Directory.createTemp(".")).toString()
        try {
            let settings = root + "/settings"
            let shared = Array<Byte>(7000, { index => UInt8(index % 251) })
            let executable = RegistryLayerFixture(root, "layer-mx", "1.0.0", shared,
                Array<Byte>(2000, { index => UInt8(index % 239) }))
            let plain = RegistryLayerFixture(root, "layer-mr", "1.0.0", shared,
                Array<Byte>(2001, { index => UInt8((index * 3) % 237) }),
                libraryExecutable: false)
            // The digest depends on bytes only, so the two rows share it.
            @Expect(executable.libraryDigest, plain.libraryDigest)
            let registry = owners.openRegistry(settings, root)
            let firstRoot = registryLayerRecordRoot(
                layerTestRecord(registry.importLocal(executable.root)))
            let secondRoot = registryLayerRecordRoot(layerTestRecord(registry.importLocal(plain.root)))
            @Expect(firstRoot != secondRoot, true)
            let objects = registryLayerObjectRoot(settings, root)
            let executableObject = objects + "/" +
                pluginRuntimeLayerObjectName(executable.libraryDigest, true)
            let plainObject = objects + "/" +
                pluginRuntimeLayerObjectName(plain.libraryDigest, false)
            @Expect(exists(Path(executableObject)), true)
            @Expect(exists(Path(plainObject)), true)
            @Expect(executableObject != plainObject, true)
            @Expect(pluginLayerSameFile(firstRoot + "/lib/libruntime.so", executableObject), true)
            @Expect(pluginLayerSameFile(secondRoot + "/lib/libruntime.so", plainObject), true)
            // Mode is a real fact of each installed member.
            @Expect(FileInfo(firstRoot + "/lib/libruntime.so").canExecute(), true)
            @Expect(FileInfo(secondRoot + "/lib/libruntime.so").canExecute(), false)
            @Expect(registryLayerVerified(firstRoot), true)
            @Expect(registryLayerVerified(secondRoot), true)
        } finally {
            owners.close(); remove(root, recursive: true)
        }
    }

    @TestCase
    func updateThenRollbackRetainsBothGenerationsAndTheirObjects(): Unit {
        let owners = RegistryTestOwners()
        let root = canonicalize(Directory.createTemp(".")).toString()
        try {
            let settings = root + "/settings"
            let entry = Array<Byte>(2500, { index => UInt8(index % 227) })
            let first = RegistryLayerFixture(root, "layer-g", "1.0.0",
                Array<Byte>(8000, { index => UInt8(index % 233) }), entry)
            let second = RegistryLayerFixture(root, "layer-g", "2.0.0",
                Array<Byte>(8100, { index => UInt8((index * 11) % 229) }), entry)
            let registry = owners.openRegistry(settings, root)
            let firstRoot = registryLayerRecordRoot(layerTestRecord(registry.importLocal(first.root)))
            let secondRoot = registryLayerRecordRoot(layerTestRecord(
                registry.updateLocal("axyndra:layer-g", second.root)))
            @Expect(firstRoot != secondRoot, true)
            @Expect(registryLayerVerified(firstRoot), true)
            @Expect(registryLayerVerified(secondRoot), true)
            let objects = registryLayerObjectRoot(settings, root)
            // Rollback retention: both generations' objects remain addressable.
            @Expect(exists(Path(objects + "/" +
                pluginRuntimeLayerObjectName(first.libraryDigest, true))), true)
            @Expect(exists(Path(objects + "/" +
                pluginRuntimeLayerObjectName(second.libraryDigest, true))), true)
            let rolled = registryLayerRecordRoot(layerTestRecord(registry.rollback("axyndra:layer-g")))
            @Expect(rolled, firstRoot)
            @Expect(registryLayerVerified(rolled), true)
            @Expect(registryLayerVerified(secondRoot), true)
            let reopened = owners.openRegistry(settings, root)
            let current = reopened.get("axyndra:layer-g").getOrThrow()
            try { @Expect(registryLayerRecordRoot(current), firstRoot) } finally { current.close() }
        } finally {
            owners.close(); remove(root, recursive: true)
        }
    }

    @TestCase
    func changedRowBytesAreRefusedAndLeaveNoRecordOrStaging(): Unit {
        let owners = RegistryTestOwners()
        let root = canonicalize(Directory.createTemp(".")).toString()
        try {
            let settings = root + "/settings"
            let fixture = RegistryLayerFixture(root, "layer-t", "1.0.0",
                Array<Byte>(6000, { index => UInt8(index % 223) }),
                Array<Byte>(2000, { index => UInt8(index % 211) }))
            let registry = owners.openRegistry(settings, root)
            let marker = fixture.root + "/axyndra.runtime-layer.json"
            File.writeTo(marker, String.fromUtf8(File.readFrom(marker))
                .replace(fixture.libraryDigest, String.fromUtf8(Array<Byte>(64, repeat: b'0')))
                .toArray())
            match (registry.importLocal(fixture.root)) {
                case PluginRegistryResult.Ok(_) => @Expect(false)
                case PluginRegistryResult.Err(error) =>
                    try { @Expect(error.code, "plugin.runtime_layer_measure_failed") } finally { error.close() }
            }
            @Expect(registry.list().isEmpty(), true)
            let packages = pluginSnapshotPackageRoot(settings, root, PluginInstallScope.User)
            if (exists(Path(packages))) {
                for (entry in Directory.readFrom(packages)) {
                    // A rejected package leaves no temporary snapshot behind.
                    @Expect(entry.name.startsWith("tmpDir"), false)
                }
            }
            // The refused bytes were never published into the shared store.
            let objects = registryLayerObjectRoot(settings, root)
            if (exists(Path(objects))) {
                for (entry in Directory.readFrom(objects)) {
                    @Expect(entry.name.startsWith("tmpDir"), false)
                }
            }
        } finally {
            owners.close(); remove(root, recursive: true)
        }
    }

    @TestCase
    func replacedInstalledMemberIsRejectedByCurrentByteVerification(): Unit {
        let owners = RegistryTestOwners()
        let root = canonicalize(Directory.createTemp(".")).toString()
        try {
            let settings = root + "/settings"
            let fixture = RegistryLayerFixture(root, "layer-s", "1.0.0",
                Array<Byte>(5000, { index => UInt8(index % 199) }),
                Array<Byte>(1800, { index => UInt8(index % 197) }))
            let registry = owners.openRegistry(settings, root)
            let snapshot = registryLayerRecordRoot(layerTestRecord(registry.importLocal(fixture.root)))
            // The sealed entrypoint cannot be rewritten in place.
            var rewritable = true
            try { let file = File(snapshot + "/bin/native-plugin", OpenMode.Write); file.close() }
            catch (_: Exception) { rewritable = false }
            @Expect(rewritable, false)
            // Replacing the path with different real bytes must fail on bytes.
            let entry = snapshot + "/bin/native-plugin"
            remove(Path(entry))
            File.writeTo(entry, Array<Byte>(1800, repeat: 0))
            @Expect(registryLayerVerified(snapshot), false)
            @Expect(!registry.setEnabled("axyndra:layer-s", true).isOk(), true)
        } finally {
            owners.close(); remove(root, recursive: true)
        }
    }

    // A real filesystem without fs-verity support (tmpfs here) must keep each
    // snapshot's own private copies of exactly the verified bytes: no sealing,
    // no shared inode, no store left behind.
    @TestCase
    func unsupportedFilesystemKeepsIndependentPrivateCopies(): Unit {
        let tmpfs = registryLayerTmpfsRoot()
        @Expect(tmpfs.isSome(), true)
        let root = tmpfs.getOrThrow()
        let owners = RegistryTestOwners()
        try {
            let settings = root + "/settings"
            let fixture = RegistryLayerFixture(root, "layer-u", "1.0.0",
                Array<Byte>(4000, { index => UInt8(index % 193) }),
                Array<Byte>(1600, { index => UInt8(index % 191) }))
            let registry = owners.openRegistry(settings, root)
            // Precondition: this filesystem genuinely cannot seal, so the
            // chosen root is a real unsupported case rather than a mock.
            let objects = registryLayerObjectRoot(settings, root)
            @Expect(exists(Path(objects)), false)
            let record = layerTestRecord(registry.importLocal(fixture.root))
            let snapshot = registryLayerRecordRoot(record)
            @Expect(registryLayerVerified(snapshot), true)
            @Expect(registryLayerBytesEqual(File.readFrom(snapshot + "/lib/libruntime.so"),
                fixture.libraryBytes), true)
            @Expect(registryLayerBytesEqual(File.readFrom(snapshot + "/bin/native-plugin"),
                fixture.entryBytes), true)
            // The unsupported filesystem produced no shared store at all.
            @Expect(!exists(Path(objects)), true)
            // A second, identical package keeps its own inode: nothing mutable
            // is shared between snapshots.
            let other = RegistryLayerFixture(root, "layer-u2", "1.0.0",
                Array<Byte>(4000, { index => UInt8(index % 193) }),
                Array<Byte>(1600, { index => UInt8(index % 191) }))
            let secondRecord = layerTestRecord(registry.importLocal(other.root))
            let secondSnapshot = registryLayerRecordRoot(secondRecord)
            @Expect(secondSnapshot != snapshot, true)
            @Expect(registryLayerVerified(secondSnapshot), true)
            @Expect(pluginLayerSameFile(snapshot + "/lib/libruntime.so",
                secondSnapshot + "/lib/libruntime.so"), false)
            @Expect(pluginLayerSameFile(snapshot + "/bin/native-plugin",
                secondSnapshot + "/bin/native-plugin"), false)
            // Legacy v2 packages keep the original install path here too.
            let legacy = layerTestRecord(registry.importLocal(registryFixturePackage(root, "0.9.0")))
            @Expect(registryLayerRecordRoot(legacy) != "", true)
        } finally { owners.close(); remove(root, recursive: true) }
    }
}
