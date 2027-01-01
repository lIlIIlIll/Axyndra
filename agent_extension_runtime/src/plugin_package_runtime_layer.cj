package agent_extension_runtime

import std.collection.*
import std.convert.*
import std.fs.*
import agent_domain.*
import oros.json.*
import json_support.*

// Runtime-layer opt-in. A package becomes a v3 runtime-layer package only when
// this exact root-level marker exists; every other package keeps the original
// v2 framing byte for byte. The marker never supplies a trusted digest: it
// declares the member set, and every declared value is proved against actual
// bytes by the inspection that reads the marker.
let PLUGIN_RUNTIME_LAYER_MARKER: String = "axyndra.runtime-layer.json"
let PLUGIN_RUNTIME_LAYER_SCHEMA: String = "axyndra.runtime-layer/v1"
let PLUGIN_RUNTIME_LAYER_MAX_LIBRARIES: Int64 = 128
let PLUGIN_RUNTIME_LAYER_MAX_BYTES: Int64 = 268435456

// One verified member of the shared runtime layer. `path` is the package
// relative name ("lib/<basename>" or "bin/<basename>"); `bytes` and `executable`
// are the facts measured from the actual file, never from the marker text.
public class PluginRuntimeLayerFile {
    public let path: String
    public let bytes: Int64
    public let executable: Bool
    public let veritySha256: String

    public init(path: String, bytes: Int64, executable: Bool, veritySha256: String) {
        this.path = path
        this.bytes = bytes
        this.executable = executable
        this.veritySha256 = veritySha256
    }
}

// The complete verified member set of one v3 package, sorted by path. The
// entrypoint is always `bin/<native manifest entrypoint basename>` and is
// measured with its own leaf digest like every library.
public class PluginRuntimeLayerManifest {
    public let libraries: Array<PluginRuntimeLayerFile>
    public let entrypoint: PluginRuntimeLayerFile

    public init(libraries: Array<PluginRuntimeLayerFile>, entrypoint: PluginRuntimeLayerFile) {
        this.libraries = libraries
        this.entrypoint = entrypoint
    }
}

// One retained launch member. `descriptor` is owned by
// withPluginPackageLaunchFiles and valid only until its callback returns.
// `copied` selects the sandbox mount form: an anonymous sealed memfd
// (--ro-bind-data) versus a read-only descriptor bind (--ro-bind-fd).
public class PluginPackageLaunchFile {
    public let relativePath: String
    public let descriptor: Int32
    public let executable: Bool
    public let copied: Bool
    public let bytes: Int64

    public init(relativePath: String, descriptor: Int32, executable: Bool, copied: Bool, bytes: Int64) {
        this.relativePath = relativePath
        this.descriptor = descriptor
        this.executable = executable
        this.copied = copied
        this.bytes = bytes
    }
}

func pluginRuntimeLayerDigestHex(value: String): Bool {
    if (value.size != 64) { return false }
    for (rune in value.toRuneArray()) {
        if (!((rune >= r'a' && rune <= r'f') || (rune >= r'0' && rune <= r'9'))) { return false }
    }
    true
}

// A private document frame is a child lease in the owner's ledger that can be
// retired once this bounded marker DOM is dead. Without that route the ordinary
// retained document charge stays in force for the owning transaction.
func pluginRuntimeLayerParse(root: String, document: String,
    metadataAccounting: ?PluginPackageMetadataAccounting): PluginPackageResult<PluginRuntimeLayerManifest> {
    match (metadataAccounting) {
        case Some(accounting) =>
            match (accounting as PluginPackagePrivateDocumentAccounting78) {
                case Some(private78) =>
                    let holder = PluginPrivateDocumentHolder78(private78.beginPrivateDocument78(document))
                    let result = pluginRuntimeLayerParseFrame(root, document, holder, None)
                    holder.value = None<JsonNode>
                    try {
                        holder.payment.retireDocument78(
                            PluginPackagePrivateDocumentRetirement78.issue78(holder))
                    } catch (_: Exception) {
                        return pluginPackageError("plugin.runtime_layer_invalid",
                            "runtime layer marker document lease could not be retired", source: root,
                            field: PLUGIN_RUNTIME_LAYER_MARKER)
                    }
                    return result
                case None => ()
            }
        case None => ()
    }
    pluginRuntimeLayerParseFrame(root, document, None<PluginPrivateDocumentHolder78>,
        metadataAccounting)
}

// `fallbackAccounting` is only passed when no private frame owns this DOM, so
// the ordinary owner still pays `beforeDocument` for the parsed marker.
private func pluginRuntimeLayerParseFrame(root: String, document: String,
    frame: ?PluginPrivateDocumentHolder78,
    fallbackAccounting: ?PluginPackageMetadataAccounting): PluginPackageResult<PluginRuntimeLayerManifest> {
    let value = try {
        match (frame) {
            case Some(holder) =>
                let parsed = pluginInspectJson(document, None<PluginPackageMetadataAccounting>)
                holder.value = Some(parsed)
                parsed
            case None => pluginInspectJson(document, fallbackAccounting)
        }
    } catch (error: JsonException) {
        return pluginPackageError("plugin.runtime_layer_invalid", error.message,
            source: root, field: PLUGIN_RUNTIME_LAYER_MARKER)
    }
    if (value.unifiedKind != UnifiedJsonKind.Object) {
        return pluginPackageError("plugin.runtime_layer_invalid",
            "runtime layer marker root must be an object", source: root, field: PLUGIN_RUNTIME_LAYER_MARKER)
    }
    match (pluginRuntimeLayerStrictFields(value, ["schema", "libraries", "entrypoint"], root)) {
        case PluginPackageResult.Err(error) => return PluginPackageResult.Err(error)
        case PluginPackageResult.Ok(_) => ()
    }
    let schema = match (pluginRequiredText(value, "schema", root)) {
        case PluginPackageResult.Ok(text) => text
        case PluginPackageResult.Err(error) => return PluginPackageResult.Err(error)
    }
    if (schema != PLUGIN_RUNTIME_LAYER_SCHEMA) {
        return pluginPackageError("plugin.runtime_layer_schema",
            "runtime layer marker declares an unsupported schema", source: root, field: "schema")
    }
    let declared = match (value.field("libraries")) {
        case Some(items) => items
        case None => return pluginPackageError("plugin.runtime_layer_invalid",
            "runtime layer marker has no libraries array", source: root, field: "libraries")
    }
    if (declared.unifiedKind != UnifiedJsonKind.List) {
        return pluginPackageError("plugin.runtime_layer_invalid",
            "runtime layer libraries must be an array", source: root, field: "libraries")
    }
    if (declared.items.size > PLUGIN_RUNTIME_LAYER_MAX_LIBRARIES) {
        return pluginPackageError("plugin.runtime_layer_limit",
            "runtime layer libraries exceed the 128-row limit", source: root, field: "libraries")
    }
    let libraries = ArrayList<PluginRuntimeLayerFile>()
    let seen = HashMap<String, Bool>()
    var totalBytes: Int64 = 0
    for (item in declared.items) {
        let library = match (pluginRuntimeLayerRow(item, "lib/", root)) {
            case PluginPackageResult.Ok(value) => value
            case PluginPackageResult.Err(error) => return PluginPackageResult.Err(error)
        }
        if (seen.contains(library.path)) {
            return pluginPackageError("plugin.runtime_layer_invalid",
                "runtime layer marker lists one library more than once", source: root, field: library.path)
        }
        if (library.bytes > PLUGIN_RUNTIME_LAYER_MAX_BYTES - totalBytes) {
            return pluginPackageError("plugin.runtime_layer_limit",
                "runtime layer members exceed the 256 MiB digest limit", source: root, field: library.path)
        }
        totalBytes += library.bytes
        seen[library.path] = true
        libraries.add(library)
    }
    let entrypointNode = match (value.field("entrypoint")) {
        case Some(node) => node
        case None => return pluginPackageError("plugin.runtime_layer_invalid",
            "runtime layer marker has no entrypoint row", source: root, field: "entrypoint")
    }
    let entrypoint = match (pluginRuntimeLayerRow(entrypointNode, "bin/", root)) {
        case PluginPackageResult.Ok(value) => value
        case PluginPackageResult.Err(error) => return PluginPackageResult.Err(error)
    }
    if (!entrypoint.executable) {
        return pluginPackageError("plugin.runtime_layer_invalid",
            "runtime layer entrypoint must be executable", source: root, field: "entrypoint.executable")
    }
    if (entrypoint.bytes > PLUGIN_RUNTIME_LAYER_MAX_BYTES - totalBytes) {
        return pluginPackageError("plugin.runtime_layer_limit",
            "runtime layer members exceed the 256 MiB digest limit", source: root, field: entrypoint.path)
    }
    if (seen.contains(entrypoint.path)) {
        return pluginPackageError("plugin.runtime_layer_invalid",
            "runtime layer marker lists the entrypoint as a library too",
            source: root, field: entrypoint.path)
    }
    // The libraries array is canonical: sorted by path, no gaps.
    for (index in 1..libraries.size) {
        if (libraries[index - 1].path.compare(libraries[index].path) != Ordering.LT) {
            return pluginPackageError("plugin.runtime_layer_invalid",
                "runtime layer libraries must be sorted by unique path",
                source: root, field: libraries[index].path)
        }
    }
    PluginPackageResult.Ok(PluginRuntimeLayerManifest(libraries.toArray(), entrypoint))
}

private func pluginRuntimeLayerRow(value: JsonNode, prefix: String,
    source: String): PluginPackageResult<PluginRuntimeLayerFile> {
    if (value.unifiedKind != UnifiedJsonKind.Object) {
        return pluginPackageError("plugin.runtime_layer_invalid",
            "runtime layer member row must be an object", source: source, field: prefix)
    }
    match (pluginRuntimeLayerStrictFields(value, ["path", "bytes", "executable", "verity_sha256"], source)) {
        case PluginPackageResult.Err(error) => return PluginPackageResult.Err(error)
        case PluginPackageResult.Ok(_) => ()
    }
    let path = match (pluginRequiredText(value, "path", source)) {
        case PluginPackageResult.Ok(text) => text
        case PluginPackageResult.Err(error) => return PluginPackageResult.Err(error)
    }
    if (!path.startsWith(prefix) || path.size == prefix.size ||
        pluginNormalizeRelativePath(path) != path) {
        return pluginPackageError("plugin.runtime_layer_invalid",
            "runtime layer member path must be " + prefix + "<basename>", source: source, field: "path")
    }
    let suffix = path[prefix.size..]
    if (suffix.contains("/") || suffix == "." || suffix == "..") {
        return pluginPackageError("plugin.runtime_layer_invalid",
            "runtime layer member path must be " + prefix + "<basename>", source: source, field: "path")
    }
    let bytesNode = match (value.field("bytes")) {
        case Some(node) => node
        case None => return pluginPackageError("plugin.runtime_layer_invalid",
            "runtime layer member has no size", source: source, field: "bytes")
    }
    if (bytesNode.unifiedKind != UnifiedJsonKind.Number) {
        return pluginPackageError("plugin.runtime_layer_invalid",
            "runtime layer member size must be a bounded integer", source: source, field: "bytes")
    }
    let bytes = try { Int64.parse(bytesNode.numberText) } catch (_: Exception) { -1 }
    if (bytes < 0 || bytes > PLUGIN_RUNTIME_LAYER_MAX_BYTES) {
        return pluginPackageError("plugin.runtime_layer_limit",
            "runtime layer member size is outside the digest bounds", source: source, field: "bytes")
    }
    let executableNode = match (value.field("executable")) {
        case Some(node) => node
        case None => return pluginPackageError("plugin.runtime_layer_invalid",
            "runtime layer member has no executable flag", source: source, field: "executable")
    }
    if (executableNode.unifiedKind != UnifiedJsonKind.Boolean) {
        return pluginPackageError("plugin.runtime_layer_invalid",
            "runtime layer executable flag must be a boolean", source: source, field: "executable")
    }
    let executable = executableNode.boolValue
    let digest = match (pluginRequiredText(value, "verity_sha256", source)) {
        case PluginPackageResult.Ok(text) => text
        case PluginPackageResult.Err(error) => return PluginPackageResult.Err(error)
    }
    if (!pluginRuntimeLayerDigestHex(digest)) {
        return pluginPackageError("plugin.runtime_layer_invalid",
            "runtime layer digest must be 64 lower-case hexadecimal characters",
            source: source, field: "verity_sha256")
    }
    PluginPackageResult.Ok(PluginRuntimeLayerFile(path, bytes, executable, digest))
}

private func pluginRuntimeLayerStrictFields(value: JsonNode, allowed: Array<String>,
    source: String): PluginPackageResult<Unit> {
    for (entry in value.fields) {
        var known = false
        for (name in allowed) {
            if (entry.name == name) { known = true; break }
        }
        if (!known) {
            return pluginPackageError("plugin.runtime_layer_invalid",
                "runtime layer marker contains an unsupported field", source: source, field: entry.name)
        }
    }
    PluginPackageResult.Ok(())
}

// Reject a v3 layout in which the declared member set is not exactly the
// complete regular file set under lib/ plus the single launch entrypoint.
// `walked` holds every regular package-relative path the tree walk produced.
// The native manifest match happens in inspection, where that manifest is known.
func pluginRuntimeLayerValidateTree(root: String, manifest: PluginRuntimeLayerManifest,
    walked: ArrayList<String>): ?PluginPackageError {
    let declared = HashMap<String, Bool>()
    for (library in manifest.libraries) { declared[library.path] = true }
    declared[manifest.entrypoint.path] = true
    for (relativePath in walked) {
        if (relativePath.startsWith("lib/")) {
            if (relativePath["lib/".size..].contains("/")) {
                return PluginPackageError("plugin.runtime_layer_unlisted_member",
                    "runtime layer libraries must be listed as lib/<basename>",
                    source: root, field: relativePath)
            }
            if (!declared.contains(relativePath)) {
                return PluginPackageError("plugin.runtime_layer_unlisted_member",
                    "runtime layer package contains an unlisted file under lib/",
                    source: root, field: relativePath)
            }
        }
        // Additional real files under bin/ (for example a bundled engine) are
        // ordinary package content: they are hashed with plain SHA-256 exactly
        // like v2 and are never launch members or runtime libraries.
    }
    for (member in manifest.libraries) {
        if (!walked.contains(member.path)) {
            return PluginPackageError("plugin.runtime_layer_marker_mismatch",
                "runtime layer marker names a library that is not a regular package file",
                source: root, field: member.path)
        }
    }
    if (!walked.contains(manifest.entrypoint.path)) {
        return PluginPackageError("plugin.runtime_layer_marker_mismatch",
            "runtime layer marker entrypoint is not a regular package file",
            source: root, field: manifest.entrypoint.path)
    }
    None
}
