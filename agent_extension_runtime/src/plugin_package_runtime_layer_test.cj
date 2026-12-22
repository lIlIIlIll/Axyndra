package agent_extension_runtime

import std.collection.*
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*
import agent_domain.*
import process4cj.*
import std.sort.*

private let LAYER_TEST_MANIFEST = "{\"id\":\"layer\",\"version\":\"1.0.0\"," +
    "\"entry_kind\":\"native-executable\",\"entrypoint\":\"bin/worker\"," +
    "\"sdk_range\":\"[2.0.0,3.0.0)\",\"protocol_range\":\"axyndra-js-host-v2\"," +
    "\"capabilities\":[],\"contributions\":[{\"kind\":\"command\",\"name\":\"hello\"}]}"

// Independent digest of one test file, computed by the native fsverity Merkle
// construction over the file's own bytes (never the kernel path, which is
// unavailable on an unsealed fixture).
foreign func axyndra_layer_merkle_path(path: CString, output: CPointer<UInt8>): Int32
// Store-owned sealing primitive, used here only to place a real kernel verity
// descriptor on a fixture member so the sealed measurement path is exercised.
foreign func axyndra_layer_seal_staged(path: CString, bytes: Int64, executable: Int32,
    expectedDigest: CString): Int32

private func layerTestVerity(path: String): String {
    unsafe {
        let name = LibC.mallocCString(path)
        let output = LibC.malloc<UInt8>(count: 64)
        try {
            let code = axyndra_layer_merkle_path(name, output)
            if (code != 0) { throw IllegalStateException("fixture merkle digest failed " + code.toString()) }
            let bytes = ArrayList<Byte>()
            for (index in 0..64) { bytes.add(output.read(index)) }
            String.fromUtf8(bytes.toArray())
        } finally { LibC.free(output); LibC.free(name) }
    }
}

private class LayerTestAccounting <: PluginPackageMetadataAccounting {
    var digestWork: Int64 = 0
    var documents: Int64 = 0
    public func beforeDocument(source: String): Unit { documents += 1 }
    public func beforeTreePath(bytes: Int64): Unit {}
    public func beforeDigestWork(bytes: Int64): Unit { digestWork += bytes }
}

private func layerTestHex(digit: String): String {
    let builder = StringBuilder()
    for (_ in 0..64) { builder.append(digit) }
    builder.toString()
}

private func layerTestRow(root: String, relativePath: String, bytes: Int64,
    executable: Bool): String {
    return "{\"path\":\"" + relativePath + "\",\"bytes\":" + bytes.toString() +
        ",\"executable\":" + executable.toString() +
        ",\"verity_sha256\":\"" + layerTestVerity(Path(root).join(relativePath).toString()) + "\"}"
}

// Build a v3 package whose marker names exactly the actual member set.
// Returns the package root and the member rows that were written.
private func layerTestPackage(root: String, libraries: Array<(String, Int64, Bool)>): String {
    Directory.create(Path(root).join("lib"))
    Directory.create(Path(root).join("bin"))
    let rows = ArrayList<String>()
    for ((name, bytes, executable) in libraries) {
        let path = Path(root).join("lib/" + name)
        File.writeTo(path, Array<Byte>(bytes, { index => UInt8((index * 7 + name.size) % 251) }))
        let _ = FileInfo(path).setExecutable(executable)
        rows.add(layerTestRow(root, "lib/" + name, bytes, executable))
    }
    File.writeTo(Path(root).join("bin/worker"), Array<Byte>(1501, { index => UInt8(index % 239) }))
    let _ = FileInfo(Path(root).join("bin/worker")).setExecutable(true)
    let entrypoint = layerTestRow(root, "bin/worker", 1501, true)
    File.writeTo(Path(root).join("axyndra.plugin.json"), LAYER_TEST_MANIFEST.toArray())
    let _ = FileInfo(Path(root).join("axyndra.plugin.json")).setExecutable(false)
    File.writeTo(Path(root).join("notes.txt"), "layer notes".toArray())
    let _ = FileInfo(Path(root).join("notes.txt")).setExecutable(false)
    let marker = "{\"schema\":\"" + PLUGIN_RUNTIME_LAYER_SCHEMA + "\",\"libraries\":[" +
        String.join(rows.toArray(), delimiter: ",") + "],\"entrypoint\":" + entrypoint + "}"
    File.writeTo(Path(root).join(PLUGIN_RUNTIME_LAYER_MARKER), marker.toArray())
    let _ = FileInfo(Path(root).join(PLUGIN_RUNTIME_LAYER_MARKER)).setExecutable(false)
    marker
}

// Independently assemble the v3 framing from the actual file bytes: named
// libraries and the entrypoint carry their fsverity leaf, everything else the
// ordinary SHA-256 of its bytes.
private func layerTestCollectNames(root: String, relative: String, names: ArrayList<String>): Unit {
    for (info in Directory.readFrom(if (relative == "") { Path(root) } else { Path(root).join(relative) })) {
        let name = if (relative == "") { info.name } else { relative + "/" + info.name }
        if (info.isDirectory() && !info.isSymbolicLink()) {
            layerTestCollectNames(root, name, names)
        } else if (info.isRegular() && !info.isSymbolicLink()) {
            names.add(name)
        }
    }
}

private func layerTestExpectedDigest(root: String): String {
    let payload = StringBuilder()
    payload.append("axyndra-package-tree-v3\n")
    let names = ArrayList<String>()
    layerTestCollectNames(root, "", names)
    sort(names)
    for (relativePath in names) {
        let info = FileInfo(Path(root).join(relativePath))
        let member = relativePath.startsWith("lib/") || relativePath == "bin/worker"
        let digest = if (member) {
            "verity-sha256:" + layerTestVerity(Path(root).join(relativePath).toString())
        } else {
            modelPolicySha256(File.readFrom(Path(root).join(relativePath)))
        }
        pluginAppendTreeDigestEntry(payload, relativePath, info.canExecute(), info.size, digest)
    }
    "sha256:" + modelPolicySha256Text(payload.toString())
}

@Test
class PluginPackageRuntimeLayerTests {
    @TestCase
    func bothLargeMemberRangesRejectSameSizeChanges(): Unit {
        let root = canonicalize(Directory.createTemp("/tmp")).toString()
        try {
            let _ = layerTestPackage(root, [("libone.so", 1048576, false), ("libsecond.so", 1048576, false)])
            let expected = layerTestExpectedDigest(root)
            for (name in ["libone.so", "libsecond.so"]) {
                let path = Path(root).join("lib/" + name)
                let bytes = File.readFrom(path)
                bytes[0] = 255u8
                File.writeTo(path, bytes)
                @Expect(layerTestErrorCode(root), "plugin.runtime_layer_measure_failed")
                bytes[0] = UInt8(name.size)
                File.writeTo(path, bytes)
                @Expect(layerTestErrorCode(root), "unexpected-ok:" + expected)
            }
        } finally { remove(root, recursive: true) }
    }

    @TestCase
    func validMarkerReproducesV3FramingAndExposesRows(): Unit {
        let root = canonicalize(Directory.createTemp("/tmp")).toString()
        try {
            let _ = layerTestPackage(root, [("libone.so", 7000, false), ("libtwo.so", 4096, true)])
            let expected = layerTestExpectedDigest(root)
            let descriptor = match (inspectPluginPackageWithRuntimeLayer(root)) {
                case PluginPackageResult.Ok(value) => value
                case PluginPackageResult.Err(error) => throw IllegalStateException(error.code + ": " + error.message)
            }
            @Expect(descriptor.contentDigest, expected)
            // Ordinary inspection keeps the same digest but never retains the
            // typed rows on the stored descriptor.
            match (inspectPluginPackage(root)) {
                case PluginPackageResult.Ok(value) =>
                    @Expect(value.contentDigest, expected)
                    @Expect(value.runtimeLayer.isNone(), true)
                case PluginPackageResult.Err(error) => throw IllegalStateException(error.code)
            }
            let layer = descriptor.runtimeLayer.getOrThrow()
            @Expect(layer.libraries.size, 2)
            @Expect(layer.libraries[0].path, "lib/libone.so")
            @Expect(layer.libraries[1].path, "lib/libtwo.so")
            @Expect(layer.libraries[0].bytes, 7000)
            @Expect(layer.libraries[0].executable, false)
            @Expect(layer.libraries[1].executable, true)
            @Expect(layer.entrypoint.path, "bin/worker")
            @Expect(layer.entrypoint.bytes, 1501)
            @Expect(layer.entrypoint.executable, true)
            @Expect(layer.entrypoint.veritySha256,
                layerTestVerity(Path(root).join("bin/worker").toString()))
            // v3 never reuses a captured digest, even inside the startup window.
            let reuse = PluginRegistryStartupDigestReuse()
            let accounting = LayerTestAccounting()
            match (inspectPluginPackageForRegistryStartupDigestWindow(root,
                metadataAccounting: accounting, digestReuse: reuse)) {
                case PluginPackageResult.Ok(value) => @Expect(value.contentDigest, expected)
                case PluginPackageResult.Err(error) => throw IllegalStateException(error.code)
            }
            reuse.finishCapture()
            reuse.beginReuse()
            match (inspectPluginPackageForRegistryStartupDigestWindow(root,
                metadataAccounting: accounting, digestReuse: reuse)) {
                case PluginPackageResult.Ok(value) => @Expect(value.contentDigest, expected)
                case PluginPackageResult.Err(error) => throw IllegalStateException(error.code)
            }
            reuse.close()
        } finally { remove(root, recursive: true) }
    }

    @TestCase
    func declaredValueMismatchAndUnlistedMembersFailClosed(): Unit {
        let root = canonicalize(Directory.createTemp("/tmp")).toString()
        try {
            let _ = layerTestPackage(root, [("libone.so", 7000, false)])
            let markerPath = Path(root).join(PLUGIN_RUNTIME_LAYER_MARKER)
            // Declared size that disagrees with the actual file.
            File.writeTo(markerPath, ("{\"schema\":\"" + PLUGIN_RUNTIME_LAYER_SCHEMA +
                "\",\"libraries\":[" + layerTestRow(root, "lib/libone.so", 6999, false) +
                "],\"entrypoint\":" + layerTestRow(root, "bin/worker", 1501, true) + "}").toArray())
            @Expect(layerTestErrorCode(root), "plugin.runtime_layer_marker_mismatch")
            // Declared digest that is well formed but not the real bytes.
            File.writeTo(markerPath, ("{\"schema\":\"" + PLUGIN_RUNTIME_LAYER_SCHEMA +
                "\",\"libraries\":[{\"path\":\"lib/libone.so\",\"bytes\":7000,\"executable\":false," +
                "\"verity_sha256\":\"" + layerTestHex("0") + "\"}],\"entrypoint\":" +
                layerTestRow(root, "bin/worker", 1501, true) + "}").toArray())
            @Expect(layerTestErrorCode(root), "plugin.runtime_layer_measure_failed")
            // Restore a clean package, then add an unlisted regular library.
            remove(root, recursive: true)
            Directory.create(root)
            let _ = layerTestPackage(root, [("libone.so", 7000, false)])
            File.writeTo(Path(root).join("lib/shadows.so"), [1u8, 2u8, 3u8])
            let _ = FileInfo(Path(root).join("lib/shadows.so")).setExecutable(false)
            @Expect(layerTestErrorCode(root), "plugin.runtime_layer_unlisted_member")
        } finally { remove(root, recursive: true) }
    }

    @TestCase
    func malformedMarkerRejectsBeforeAnyDigestIsReturned(): Unit {
        let root = canonicalize(Directory.createTemp("/tmp")).toString()
        try {
            let _ = layerTestPackage(root, [("libone.so", 1024, false)])
            let markerPath = Path(root).join(PLUGIN_RUNTIME_LAYER_MARKER)
            let entry = "{\"path\":\"bin/worker\",\"bytes\":1501,\"executable\":true,\"verity_sha256\":\"" +
                layerTestHex("a") + "\"}"
            for ((document, code) in [
                ("{\"schema\":\"axyndra.runtime-layer/v2\",\"libraries\":[],\"entrypoint\":" + entry + "}",
                    "plugin.runtime_layer_schema"),
                ("{\"schema\":\"" + PLUGIN_RUNTIME_LAYER_SCHEMA + "\",\"libraries\":[],\"entrypoint\":" +
                    entry + ",\"extra\":true}", "plugin.runtime_layer_invalid"),
                ("{\"schema\":\"" + PLUGIN_RUNTIME_LAYER_SCHEMA + "\",\"libraries\":[],\"entrypoint\":" +
                    "{\"path\":\"bin/worker\",\"bytes\":1501,\"executable\":false,\"verity_sha256\":\"" +
                    layerTestHex("a") + "\"}}", "plugin.runtime_layer_invalid"),
                ("{\"schema\":\"" + PLUGIN_RUNTIME_LAYER_SCHEMA + "\",\"libraries\":[" +
                    "{\"path\":\"lib/../bin/worker\",\"bytes\":1,\"executable\":false,\"verity_sha256\":\"" +
                    layerTestHex("a") + "\"}],\"entrypoint\":" + entry + "}", "plugin.runtime_layer_invalid"),
                ("{\"schema\":\"" + PLUGIN_RUNTIME_LAYER_SCHEMA + "\",\"libraries\":[\"not-a-row\"]," +
                    "\"entrypoint\":" + entry + "}", "plugin.runtime_layer_invalid"),
                ("{\"schema\":\"" + PLUGIN_RUNTIME_LAYER_SCHEMA + "\",\"libraries\":[],\"entrypoint\":{\"path\":\"lib/x\"," +
                    "\"bytes\":1,\"executable\":true,\"verity_sha256\":\"" + layerTestHex("a") + "\"}}",
                    "plugin.runtime_layer_invalid"),
                ("{\"schema\":\"" + PLUGIN_RUNTIME_LAYER_SCHEMA + "\",\"libraries\":[{\"path\":\"lib/libone.so\"," +
                    "\"bytes\":1024,\"executable\":false,\"verity_sha256\":\"" + layerTestHex("A") + "\"}]," +
                    "\"entrypoint\":" + entry + "}", "plugin.runtime_layer_invalid")
            ]) {
                File.writeTo(markerPath, document.toArray())
                @Expect(layerTestErrorCode(root), code)
            }
        } finally { remove(root, recursive: true) }
    }

    @TestCase
    func symlinkedAndHardlinkedMembersDoNotPassAsLibraries(): Unit {
        let root = canonicalize(Directory.createTemp("/tmp")).toString()
        try {
            let _ = layerTestPackage(root, [("libone.so", 2048, false)])
            // A symlink under lib/ is rejected by the tree walk itself.
            SymbolicLink.create(Path(root).join("lib/alias.so"), to: Path(root).join("lib/libone.so"))
            @Expect(layerTestErrorCode(root), "plugin.package_symlink_unsupported")
            remove(Path(root).join("lib/alias.so"))
            // A hardlink alias is a second unlisted regular member.
            HardLink.create(Path(root).join("lib/twin.so"), to: Path(root).join("lib/libone.so"))
            @Expect(layerTestErrorCode(root), "plugin.runtime_layer_unlisted_member")
        } finally { remove(root, recursive: true) }
    }

    @TestCase
    func markerEntrypointMustEqualNativeManifestEntrypoint(): Unit {
        let root = canonicalize(Directory.createTemp("/tmp")).toString()
        try {
            let _ = layerTestPackage(root, [("libone.so", 1024, false)])
            // The native manifest now names a different entrypoint than the
            // marker row; no extra bin/ file is added (that is its own refusal).
            File.writeTo(Path(root).join("axyndra.plugin.json"),
                LAYER_TEST_MANIFEST.replace("bin/worker", "bin/worker2").toArray())
            @Expect(layerTestErrorCode(root), "plugin.runtime_layer_entrypoint_mismatch")
        } finally { remove(root, recursive: true) }
    }

    @TestCase
    func legacyV2PackageKeepsItsDigestAndEmptyLaunchSet(): Unit {
        let root = canonicalize(Directory.createTemp("/tmp")).toString()
        try {
            File.writeTo(Path(root).join("axyndra.plugin.json"), LAYER_TEST_MANIFEST.toArray())
            Directory.create(Path(root).join("bin"))
            File.writeTo(Path(root).join("bin/worker"), [1u8, 2u8])
            let _ = FileInfo(Path(root).join("bin/worker")).setExecutable(true)
            let manifestBytes = File.readFrom(Path(root).join("axyndra.plugin.json"))
            let legacy = "axyndra-package-tree-v2\n" +
                "19:axyndra.plugin.json:false:" + manifestBytes.size.toString() +
                ":" + modelPolicySha256(manifestBytes) + "\n" +
                "10:bin/worker:true:2:" + modelPolicySha256([1u8, 2u8]) + "\n"
            let expected = "sha256:" + modelPolicySha256Text(legacy)
            let descriptor = match (inspectPluginPackage(root)) {
                case PluginPackageResult.Ok(value) => value
                case PluginPackageResult.Err(error) => throw IllegalStateException(error.code)
            }
            @Expect(descriptor.contentDigest, expected)
            @Expect(descriptor.runtimeLayer.isNone(), true)
            let accounting = LayerTestAccounting()
            let files = withPluginPackageLaunchFiles(root, expected, accounting,
                { selected => selected }, reserveCopiedBytes: None)
            @Expect(files.isEmpty(), true)
            @Expect(accounting.digestWork > 0, true)
        } finally { remove(root, recursive: true) }
    }

    @TestCase
    func launchRetainsEveryMeasuredMemberAndClosesAfterCallback(): Unit {
        let root = canonicalize(Directory.createTemp("/tmp")).toString()
        try {
            let _ = layerTestPackage(root, [("libone.so", 7000, false), ("libtwo.so", 4096, true)])
            let expected = layerTestExpectedDigest(root)
            let accounting = LayerTestAccounting()
            let observed = LayerTestLaunchObservation()
            let reserved: (Int64) -> Unit = { bytes => observed.charge += bytes }
            let returned = withPluginPackageLaunchFiles(root, expected, accounting,
                { selected =>
                    for (file in selected) {
                        observed.paths.add(file.relativePath)
                        observed.bytes += file.bytes
                        if (file.copied) { observed.copied += 1 }
                        observed.descriptors.add(file.descriptor)
                        @Expect(file.descriptor >= 0, true)
                        // The retained descriptor must read the verified bytes.
                        let chunk = readFdChunk(file.descriptor, maxBytes: min(file.bytes, 64))
                        @Expect(chunk.isSome(), true)
                    }
                    selected.size
                }, reserveCopiedBytes: Some(reserved))
            @Expect(returned, 3)
            @Expect(observed.paths.size, 3)
            @Expect(observed.paths[0], "lib/libone.so")
            @Expect(observed.paths[1], "lib/libtwo.so")
            @Expect(observed.paths[2], "bin/worker")
            @Expect(observed.bytes, 7000 + 4096 + 1501)
            // Unsealed fixtures are copied into sealed memfds, and each copy is
            // charged through the caller's reservation before allocation.
            @Expect(observed.copied, 3)
            @Expect(observed.charge, 7000 + 4096 + 1501)
            // One retained descriptor per member (the sealed memfd replaces the
            // source descriptor for copied members).
            @Expect(observed.descriptors.size, 3)
            // Every source and copied descriptor is closed after the callback.
            for (index in 0..observed.descriptors.size) {
                let descriptor = observed.descriptors[index]
                // Copy descriptors were appended in member order after the
                // sources; all are closed by the time the call returned.
                var closed = false
                try { let _ = readFdChunk(descriptor, maxBytes: 8) } catch (_: Exception) { closed = true }
                @Expect(closed, true)
            }
            // Accounting still pays for control work even when copies are paid
            // by the reservation owner.
            @Expect(accounting.digestWork > 0, true)
        } finally { remove(root, recursive: true) }
    }

    @TestCase
    func sealedMemberUsesKernelMeasureAndIsNotCopied(): Unit {
        let root = canonicalize(Directory.createTemp("/tmp")).toString()
        try {
            let _ = layerTestPackage(root, [("libone.so", 7000, false), ("libtwo.so", 4096, true)])
            let sealedPath = Path(root).join("lib/libone.so").toString()
            let digest = layerTestVerity(sealedPath)
            let sealed = unsafe {
                let name = LibC.mallocCString(sealedPath)
                let expected = LibC.mallocCString(digest)
                try { axyndra_layer_seal_staged(name, 7000, 0, expected) } finally {
                    LibC.free(expected); LibC.free(name)
                }
            }
            let descriptor = match (inspectPluginPackageWithRuntimeLayer(root)) {
                case PluginPackageResult.Ok(value) => value
                case PluginPackageResult.Err(error) => throw IllegalStateException(error.code + ": " + error.message)
            }
            // The framing is identical whether the member is sealed or not.
            @Expect(descriptor.contentDigest, layerTestExpectedDigest(root))
            @Expect(descriptor.runtimeLayer.getOrThrow().libraries[0].veritySha256, digest)
            let observed = LayerTestLaunchObservation()
            let reserved: (Int64) -> Unit = { bytes => observed.charge += bytes }
            withPluginPackageLaunchFiles(root, descriptor.contentDigest, LayerTestAccounting(),
                { selected =>
                    for (file in selected) {
                        observed.paths.add(file.relativePath)
                        if (file.copied) { observed.copied += 1 }
                        observed.bytes += file.bytes
                        observed.descriptors.add(file.descriptor)
                    }
                    selected.size
                }, reserveCopiedBytes: Some(reserved))
            @Expect(observed.paths.size, 3)
            if (sealed == 0) {
                // A sealed member is kernel-measured and bound directly.
                @Expect(observed.copied, 2)
                @Expect(observed.charge, 4096 + 1501)
            }
            for (descriptorIndex in 0..observed.descriptors.size) {
                var closed = false
                let descriptor = observed.descriptors[descriptorIndex]
                try { let _ = readFdChunk(descriptor, maxBytes: 8) } catch (_: Exception) { closed = true }
                @Expect(closed, true)
            }
        } finally { remove(root, recursive: true) }
    }

    @TestCase
    func extraBinEngineIsOrdinaryHashedContentNotALaunchMember(): Unit {
        let root = canonicalize(Directory.createTemp("/tmp")).toString()
        try {
            let _ = layerTestPackage(root, [("libone.so", 3000, false)])
            // A bundled engine under bin/ is real package content, not a
            // runtime library or launch overlay.
            File.writeTo(Path(root).join("bin/rg"),
                Array<Byte>(5408, { index => UInt8((index * 11) % 253) }))
            let _ = FileInfo(Path(root).join("bin/rg")).setExecutable(true)
            let expected = layerTestExpectedDigest(root)
            let descriptor = match (inspectPluginPackageWithRuntimeLayer(root)) {
                case PluginPackageResult.Ok(value) => value
                case PluginPackageResult.Err(error) => throw IllegalStateException(error.code + ": " + error.message)
            }
            @Expect(descriptor.contentDigest, expected)
            let layer = descriptor.runtimeLayer.getOrThrow()
            @Expect(layer.libraries.size, 1)
            @Expect(layer.entrypoint.path, "bin/worker")
            // Launch members stay exactly the libraries plus the entrypoint.
            let observed = LayerTestLaunchObservation()
            let reserved: (Int64) -> Unit = { bytes => observed.charge += bytes }
            withPluginPackageLaunchFiles(root, expected, LayerTestAccounting(),
                { selected =>
                    for (file in selected) { observed.paths.add(file.relativePath) }
                    selected.size
                }, reserveCopiedBytes: Some(reserved))
            @Expect(observed.paths.size, 2)
            @Expect(observed.paths.contains("bin/rg"), false)
            // Tampering with the engine must change the content digest.
            File.writeTo(Path(root).join("bin/rg"),
                Array<Byte>(5408, { index => UInt8((index * 11) % 253) }))
            let engine = File.readFrom(Path(root).join("bin/rg"))
            engine[engine.size - 1] += 1u8
            File.writeTo(Path(root).join("bin/rg"), engine)
            match (inspectPluginPackage(root)) {
                case PluginPackageResult.Ok(value) => @Expect(value.contentDigest != expected, true)
                case PluginPackageResult.Err(error) => throw IllegalStateException(error.code)
            }
            // The old pin no longer authorizes a launch.
            var refused = false
            try {
                withPluginPackageLaunchFiles(root, expected, LayerTestAccounting(),
                    { _ => 0 })
            } catch (_: PluginPackageLaunchError) { refused = true }
            @Expect(refused, true)
        } finally { remove(root, recursive: true) }
    }

    @TestCase
    func launchRefusesWrongPinAndChangedMemberBytes(): Unit {
        let root = canonicalize(Directory.createTemp("/tmp")).toString()
        try {
            let _ = layerTestPackage(root, [("libone.so", 5000, false)])
            let expected = layerTestExpectedDigest(root)
            var refused = false
            try {
                withPluginPackageLaunchFiles(root, "sha256:" + layerTestHex("1"), LayerTestAccounting(),
                    { _ => 0 })
            } catch (_: PluginPackageLaunchError) { refused = true }
            @Expect(refused, true)
            // Replace the library bytes with the same size after the marker was
            // written: the digest must be recomputed and rejected.
            File.writeTo(Path(root).join("lib/libone.so"),
                Array<Byte>(5000, repeat: 7u8))
            refused = false
            try {
                withPluginPackageLaunchFiles(root, expected, LayerTestAccounting(),
                    { _ => 0 })
            } catch (_: PluginPackageLaunchError) { refused = true }
            @Expect(refused, true)
        } finally { remove(root, recursive: true) }
    }
}

private class LayerTestLaunchObservation {
    var charge: Int64 = 0
    var bytes: Int64 = 0
    var copied: Int64 = 0
    let paths = ArrayList<String>()
    let descriptors = ArrayList<Int32>()
}

private func layerTestErrorCode(root: String): String {
    match (inspectPluginPackage(root)) {
        case PluginPackageResult.Ok(value) => "unexpected-ok:" + value.contentDigest
        case PluginPackageResult.Err(error) => error.code
    }
}
