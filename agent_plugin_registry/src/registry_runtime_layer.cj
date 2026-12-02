package agent_plugin_registry

import agent_extension_runtime.*
import std.collection.*
import std.fs.*

foreign func axyndra_layer_prepare_directory(path: CString): Int32
foreign func axyndra_layer_same_device(left: CString, right: CString): Int32
foreign func axyndra_layer_probe_directory(path: CString): Int32
foreign func axyndra_layer_store_object(staged: CString, objects: CString, name: CString,
    bytes: Int64, executable: Int32, digest: CString): Int32
foreign func axyndra_layer_seal_staged(path: CString, bytes: Int64, executable: Int32,
    digest: CString): Int32
foreign func axyndra_layer_same_file(left: CString, right: CString): Int32

// Positive native policy outcomes mirror libs/process4cj/native/layer_store.h.
// Anything negative is -errno and stays a hard failure.
let pluginLayerOutcomeUnsupported: Int32 = 2

// A shared object is addressed by both its verified content digest and its
// file mode, because the fs-verity digest covers bytes only. Fixed derived
// suffixes: `.x` for an executable member, `.r` for a non-executable one.
// Objects are never chmod-ed after sealing; a different mode is a different
// object name, so identical bytes with different modes cannot collide.
func pluginRuntimeLayerObjectName(digest: String, executable: Bool): String {
    if (executable) { digest + ".x" } else { digest + ".r" }
}

// The physical store is a sibling of the snapshot collection, never inside it.
// Its scope part is the same identity the snapshot root uses, so both places
// always describe one install scope.
func pluginRuntimeLayerStoreRoot(settingsRoot: String, workspaceRoot: String,
    scope: PluginInstallScope): String {
    // Use the writer fence's physical spelling for native no-symlink opens.
    // Resolve leading parents against the actual cwd, not the authored path's interior.
    let settings = if (Path(settingsRoot).isAbsolute()) { settingsRoot }
        else { pluginRegistryFencePath180(settingsRoot, canonicalize(Path(".")).toString()) }
    let base = settings + "/plugins/runtime-layer"
    match (scope) {
        case PluginInstallScope.User => base + "/user"
        case PluginInstallScope.Workspace =>
            base + "/workspaces/" + pluginScopeStorageIdentity(workspaceRoot)
    }
}

func pluginRuntimeLayerObjectsRoot(settingsRoot: String, workspaceRoot: String,
    scope: PluginInstallScope): String {
    pluginRuntimeLayerStoreRoot(settingsRoot, workspaceRoot, scope) + "/objects"
}

private func pluginLayerExecutableFlag(executable: Bool): Int32 { if (executable) { 1 } else { 0 } }

private func pluginLayerPrepare(path: String): Int32 {
    unsafe {
        let name = LibC.mallocCString(path)
        try { axyndra_layer_prepare_directory(name) } finally { LibC.free(name) }
    }
}

private func pluginLayerProbe(path: String): Int32 {
    unsafe {
        let name = LibC.mallocCString(path)
        try { axyndra_layer_probe_directory(name) } finally { LibC.free(name) }
    }
}

private func pluginLayerSameDevice(left: String, right: String): Int32 {
    unsafe {
        let first = LibC.mallocCString(left)
        try {
            let second = LibC.mallocCString(right)
            try { axyndra_layer_same_device(first, second) } finally { LibC.free(second) }
        } finally { LibC.free(first) }
    }
}

// Seal and publish one staged member as the mode-keyed shared object, or adopt
// the already published object. The same held descriptor that was measured is
// the one linked; a mismatching published entry is never reused.
private func pluginLayerStoreObject(staged: String, objects: String, name: String,
    bytes: Int64, executable: Bool, digest: String): Int32 {
    unsafe {
        let stagedName = LibC.mallocCString(staged)
        try {
            let objectsName = LibC.mallocCString(objects)
            try {
                let objectName = LibC.mallocCString(name)
                try {
                    let digestName = LibC.mallocCString(digest)
                    try {
                        axyndra_layer_store_object(stagedName, objectsName, objectName, bytes,
                            pluginLayerExecutableFlag(executable), digestName)
                    } finally { LibC.free(digestName) }
                } finally { LibC.free(objectName) }
            } finally { LibC.free(objectsName) }
        } finally { LibC.free(stagedName) }
    }
}

// Seal one staged file in place and require its measured digest to match the
// verified row. Used for the version-local entrypoint, which is never shared.
private func pluginLayerSealStaged(path: String, bytes: Int64, executable: Bool,
    digest: String): Int32 {
    unsafe {
        let name = LibC.mallocCString(path)
        try {
            let digestName = LibC.mallocCString(digest)
            try {
                axyndra_layer_seal_staged(name, bytes, pluginLayerExecutableFlag(executable), digestName)
            } finally { LibC.free(digestName) }
        } finally { LibC.free(name) }
    }
}

// Whether two paths name one inode: install uses it to prove a snapshot member
// is the shared sealed object rather than a private copy of the same bytes.
private func pluginLayerSameFile(left: String, right: String): Bool {
    unsafe {
        let first = LibC.mallocCString(left)
        try {
            let second = LibC.mallocCString(right)
            try { axyndra_layer_same_file(first, second) } finally { LibC.free(second) }
        } finally { LibC.free(first) }
    } == 1
}

func pluginRuntimeLayerFailure<T>(code: String, message: String): PluginImportResult<T> {
    PluginImportResult.Err(PluginImportError(code, message))
}

// Create the scope's object directory and require it to stay a user-owned 0700
// directory. A link where the store belongs is refused before creation.
func pluginRuntimeLayerEnsureStore(settingsRoot: String, workspaceRoot: String,
    scope: PluginInstallScope): PluginImportResult<String> {
    if (pluginScopeEquals(scope, PluginInstallScope.Workspace) && workspaceRoot.trimAscii() == "") {
        return pluginRuntimeLayerFailure("plugin.workspace_scope_missing",
            "workspace scope requires an identified workspace root")
    }
    let store = pluginRuntimeLayerStoreRoot(settingsRoot, workspaceRoot, scope)
    let objects = store + "/objects"
    for (path in [store, objects]) {
        if (exists(Path(path)) && FileInfo(Path(path)).isSymbolicLink()) {
            return pluginRuntimeLayerFailure("plugin.runtime_layer_store_invalid",
                "runtime layer store path must not be a symbolic link: " + path)
        }
    }
    try {
        pluginCreateDirectoryTree(objects)
    } catch (error: Exception) {
        return pluginRuntimeLayerFailure("plugin.runtime_layer_store_invalid", error.message)
    }
    for (path in [store, objects]) {
        let prepared = pluginLayerPrepare(path)
        if (prepared != 0) {
            return pluginRuntimeLayerFailure("plugin.runtime_layer_store_invalid",
                "runtime layer store is not a managed private directory, errno=" + (-prepared).toString())
        }
    }
    PluginImportResult.Ok(objects)
}

// Publish one staged snapshot that inspection has already verified as a v3
// runtime-layer package.
//
// Two explicit outcomes, both preserving independently verifiable bytes:
//
//  - The capability probe seals: every library becomes a sealed object under
//    the scope store and the snapshot hardlinks it. Shared inodes are sealed,
//    so no snapshot can ever write another's member.
//  - The capability probe reports the filesystem has no fs-verity: the
//    snapshot keeps its own private copied files exactly as the verifier read
//    them. Nothing is shared, nothing is linked to another snapshot, and the
//    ordinary post-publication inspection re-verifies those bytes.
//
// Only the probe's documented "unsupported" answer selects private copies. A
// tamper, permission or sealing failure is never downgraded to it.
func pluginRuntimeLayerStageSnapshot(staging: String, settingsRoot: String,
    workspaceRoot: String, scope: PluginInstallScope,
    manifest: PluginRuntimeLayerManifest,
    metadataAccounting: ?PluginPackageMetadataAccounting): PluginImportResult<Unit> {
    // One bounded reservation for the transient work this stage performs.
    let transient: Int64 = manifest.libraries.size * 2048 + 131072
    match (metadataAccounting) {
        case Some(value) =>
            try { value.beforeDigestWork(transient) } catch (_: Exception) {
                return pluginRuntimeLayerFailure("plugin.registry_metadata_capacity",
                    "runtime layer staging exceeds the retained metadata owner")
            }
        case None => ()
    }
    // The capability probe runs in the private staging directory, which is on
    // the same filesystem as the store. An unsupported filesystem therefore
    // leaves no store behind for private-copy snapshots.
    let probed = pluginLayerProbe(staging)
    if (probed == pluginLayerOutcomeUnsupported) {
        // Private copies: members stay exactly the bytes inspection verified,
        // each snapshot owning its own inode. No seal, no share, no store.
        return PluginImportResult.Ok(())
    }
    if (probed != 0) {
        return pluginRuntimeLayerFailure("plugin.runtime_layer_store_invalid",
            "runtime layer store cannot seal objects, errno=" + (-probed).toString())
    }
    let objects = match (pluginRuntimeLayerEnsureStore(settingsRoot, workspaceRoot, scope)) {
        case PluginImportResult.Ok(value) => value
        case PluginImportResult.Err(error) => return PluginImportResult.Err(error)
    }
    // Sharing requires one device: a hardlink cannot cross a filesystem and a
    // cross-device copy would be an unverified private duplicate.
    let shared = pluginLayerSameDevice(staging, objects)
    if (shared <= 0) {
        return pluginRuntimeLayerFailure("plugin.runtime_layer_store_invalid",
            "runtime layer staging and store must share one device, status=" + shared.toString())
    }
    for (library in manifest.libraries) {
        let name = pluginRuntimeLayerObjectName(library.veritySha256, library.executable)
        let outcome = pluginLayerStoreObject(staging + "/" + library.path, objects, name,
            library.bytes, library.executable, library.veritySha256)
        if (outcome != 0) {
            return pluginRuntimeLayerFailure("plugin.runtime_layer_object_failed",
                "runtime layer member could not be sealed or shared: " + library.path +
                    ", status=" + outcome.toString())
        }
        // The snapshot must hold the shared sealed object itself, never an
        // unverified private duplicate that merely has the same bytes.
        if (!pluginLayerSameFile(staging + "/" + library.path, objects + "/" + name)) {
            return pluginRuntimeLayerFailure("plugin.runtime_layer_object_failed",
                "staged runtime layer member is not the shared sealed object: " + library.path)
        }
    }
    // The entrypoint is version-local: sealed in place, never shared between
    // packages, so a later package cannot replace it under this snapshot.
    let entry = manifest.entrypoint
    let entryOutcome = pluginLayerSealStaged(staging + "/" + entry.path, entry.bytes,
        entry.executable, entry.veritySha256)
    if (entryOutcome != 0) {
        return pluginRuntimeLayerFailure("plugin.runtime_layer_entrypoint_failed",
            "runtime layer entrypoint could not be sealed: " + entry.path +
                ", status=" + entryOutcome.toString())
    }
    // Prove the staged tree now holds exactly the checked bytes. This is the
    // verifier's ordinary tree digest, not a stored row.
    let verified = inspectPluginPackage(staging, metadataAccounting: metadataAccounting)
    match (verified) {
        case PluginPackageResult.Err(error) => pluginRuntimeLayerFailure(error.code, error.message)
        case PluginPackageResult.Ok(_) => PluginImportResult.Ok(())
    }
}
