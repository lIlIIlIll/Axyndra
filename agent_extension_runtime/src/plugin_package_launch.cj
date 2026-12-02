package agent_extension_runtime

import std.collection.*
import std.fs.*
import process4cj.*
import agent_domain.*

// Launch-time verification and retained member descriptors.
//
// The launch path never returns a declared digest: it first performs the same
// complete content-digest inspection every normal verification performs, and
// only then hands the sandbox descriptors opened beneath the package root with
// RESOLVE_NO_SYMLINKS and re-measured against the pinned member digests.
//
// Sealed members are used through the verified read-only descriptor and bound
// with --ro-bind-fd. Unsealed members are copied into an anonymous memfd,
// sealed, and measured again before the callback; those are bound with
// --ro-bind-data. The caller learns which form applies from
// PluginPackageLaunchFile.copied.

public class PluginPackageLaunchError <: Exception {
    public let code: String
    public let field: String
    public init(code: String, message: String, field!: String = "") {
        super(message); this.code = code; this.field = field
    }
}

// Verifies `root` against `expectedDigest`, then opens the exact launch member
// set retained for the duration of `launch`. Throws on any mismatch, refused
// accounting, or incomplete member set; the callback's value is returned only
// after every retained descriptor has been closed.
//
// `inspection` pays all digest and attribute work. `reserveCopiedBytes`, when
// supplied, is called with each unsealed member's byte length immediately
// before its memfd allocation so the calling owner can grow its persistent
// mount payment; those bytes are then not charged to the inspection owner.
// When it is None the inspection owner must fund each copy before allocation,
// otherwise the launch fails closed.
public func withPluginPackageLaunchFiles<T>(root: String, expectedDigest: String,
    inspection: PluginPackageMetadataAccounting,
    launch: (Array<PluginPackageLaunchFile>) -> T,
    reserveCopiedBytes!: ?(Int64) -> Unit = None): T {
    if (expectedDigest == "" || expectedDigest.size > 128) {
        throw IllegalArgumentException("expected package digest is not a bounded digest value")
    }
    // Control work for the verification frame itself is prepaid on the same
    // owner that will pay the digest; refusal fails the launch closed.
    inspection.beforeDigestWork(65536)
    // Staging/launch use the transient variant: identical digest and identical
    // row validation, but the verified typed rows come back for this call only.
    let descriptor = match (inspectPluginPackageWithRuntimeLayer(root,
        metadataAccounting: Some(inspection))) {
        case PluginPackageResult.Ok(value) => value
        case PluginPackageResult.Err(error) =>
            throw PluginPackageLaunchError(error.code, error.message, field: error.field)
    }
    if (descriptor.contentDigest != expectedDigest) {
        throw PluginPackageLaunchError("plugin.launch_digest_mismatch",
            "package content digest differs from the pinned digest", field: descriptor.entrypoint)
    }
    match (descriptor.runtimeLayer) {
        case None => launch(Array<PluginPackageLaunchFile>())
        case Some(layer) => withRuntimeLayerLaunchFiles(descriptor.root, layer, inspection, launch,
            reserveCopiedBytes)
    }
}

private func withRuntimeLayerLaunchFiles<T>(root: String, layer: PluginRuntimeLayerManifest,
    inspection: PluginPackageMetadataAccounting,
    launch: (Array<PluginPackageLaunchFile>) -> T,
    reserveCopiedBytes: ?(Int64) -> Unit): T {
    let members = ArrayList<PluginPackageLayerMember>()
    for (library in layer.libraries) {
        members.add(PluginPackageLayerMember(library.path, library.bytes, library.executable,
            library.veritySha256))
    }
    members.add(PluginPackageLayerMember(layer.entrypoint.path, layer.entrypoint.bytes,
        layer.entrypoint.executable, layer.entrypoint.veritySha256))
    // The native frame re-copies every pathname and holds both descriptor
    // arrays; prepay that before the helper allocates anything.
    inspection.beforeDigestWork(pluginLayerNativeCost(root, members.toArray()))
    let (opened, needCopy) = pluginLayerLaunchOpen(root, members.toArray())
    let retained = ArrayList<Int32>()
    for (descriptor in opened) { retained.add(descriptor) }
    try {
        let files = ArrayList<PluginPackageLaunchFile>()
        for (index in 0..members.size) {
            var descriptor = opened[index]
            let member = members[index]
            let copied = needCopy[index]
            if (copied) {
                match (reserveCopiedBytes) {
                    case Some(reserve) => reserve(member.bytes)
                    case None => inspection.beforeDigestWork(member.bytes * 2)
                }
                descriptor = pluginLayerLaunchCopy(descriptor, member)
                retained.add(descriptor)
            }
            files.add(PluginPackageLaunchFile(member.path, descriptor, member.executable, copied,
                member.bytes))
        }
        launch(files.toArray())
    } finally {
        for (descriptor in retained) { pluginLayerCloseDescriptor(descriptor) }
    }
}
