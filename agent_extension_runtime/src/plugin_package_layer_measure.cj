package agent_extension_runtime

import std.collection.*
import process4cj.*
import agent_domain.*

// Native measurement of runtime-layer members.
//
// Every digest is recomputed from the actual descriptor by the native helper:
// the kernel's FS_IOC_MEASURE_VERITY root for sealed members, or a locally
// computed fsverity Merkle/descriptor digest over the real current bytes for
// unsealed ones. The declared marker value is only ever compared, never used.

foreign func axyndra_layer_measure_members(root: CString, paths: CPointer<CString>,
    bytes: CPointer<Int64>, expected: CPointer<CString>, count: Int32,
    output: CPointer<UInt8>, capacity: Int64): Int32
foreign func axyndra_layer_launch_open(root: CString, paths: CPointer<CString>,
    bytes: CPointer<Int64>, executable: CPointer<Int32>, expected: CPointer<CString>,
    count: Int32, descriptors: CPointer<Int32>, copied: CPointer<Int32>): Int32
foreign func axyndra_layer_launch_copy(descriptor: Int32, expected: CString, bytes: Int64,
    copied: CPointer<Int32>): Int32
foreign func axyndra_layer_close_descriptor(descriptor: Int32): Int32

// One verified member before measurement. `digest` is the declared fs-verity
// digest the native helper must reproduce.
class PluginPackageLayerMember {
    let path: String
    let bytes: Int64
    let executable: Bool
    let digest: String

    init(path: String, bytes: Int64, executable: Bool, digest: String) {
        this.path = path; this.bytes = bytes; this.executable = executable; this.digest = digest
    }
}

// Native open/measure cost: fixed frame plus one 4 KiB block and bounded path
// copies per member. Prepaid before the helper touches any file.
func pluginLayerNativeCost(root: String, members: Array<PluginPackageLayerMember>): Int64 {
    // One fixed frame plus, per member, the physical path copy and the
    // expanded mount destination/option strings the launching owner builds
    // under this verification lease.
    var work: Int64 = 65536
    for (member in members) { work += 1024 + 16 * (root.size + member.path.size) }
    work
}

// Prove every declared member against its actual descriptor beneath `root`.
func pluginMeasureRuntimeLayer(root: String, members: Array<PluginPackageLayerMember>,
    accounting: ?PluginPackageMetadataAccounting): PluginPackageResult<Unit> {
    match (pluginLayerMemberBounds(root, members)) {
        case Some(error) => return PluginPackageResult.Err(error)
        case None => ()
    }
    match (accounting) {
        case Some(value) =>
            // Both native readers share the member set. Allow a second frame
            // and the rounded Merkle leaf arrays (32 bytes per 4 KiB block).
            var scratch: Int64 = 65536
            for (member in members) { scratch += 1024 + (member.bytes + 4095) / 4096 * 64 }
            value.beforeDigestWork(pluginLayerNativeCost(root, members) + scratch)
        case None => ()
    }
    if (members.isEmpty()) { return PluginPackageResult.Ok(()) }
    let outcome = unsafe {
        let rootName = LibC.mallocCString(root)
        let paths = LibC.malloc<CString>(count: members.size)
        let sizes = LibC.malloc<Int64>(count: members.size)
        let expected = LibC.malloc<CString>(count: members.size)
        try {
            for (index in 0..members.size) {
                paths.write(index, LibC.mallocCString(members[index].path))
                sizes.write(index, members[index].bytes)
                expected.write(index, LibC.mallocCString(members[index].digest))
            }
            // Verification is failure-only: no measured values are returned.
            let code = axyndra_layer_measure_members(rootName, paths, sizes, expected,
                Int32(members.size), CPointer<UInt8>(), 0)
            for (index in 0..members.size) {
                LibC.free(expected.read(index)); LibC.free(paths.read(index))
            }
            code
        } finally {
            LibC.free(expected); LibC.free(sizes); LibC.free(paths)
            LibC.free(rootName)
        }
    }
    if (outcome != 0) {
        return pluginPackageError("plugin.runtime_layer_measure_failed",
            "runtime layer member content does not match its verified digest (errno " +
            (-outcome).toString() + ")", source: root)
    }
    PluginPackageResult.Ok(())
}

private func pluginLayerMemberBounds(root: String, members: Array<PluginPackageLayerMember>):
    ?PluginPackageError {
    if (members.size > 129) {
        return PluginPackageError("plugin.runtime_layer_limit",
            "runtime layer members exceed the 128-library plus entrypoint limit", source: root)
    }
    var total: Int64 = 0
    for (member in members) {
        if (member.bytes < 0 || member.bytes > 268435456 - total) {
            return PluginPackageError("plugin.runtime_layer_limit",
                "runtime layer members exceed the 256 MiB digest limit", source: root, field: member.path)
        }
        total += member.bytes
        if (!pluginRuntimeLayerDigestHex(member.digest)) {
            return PluginPackageError("plugin.runtime_layer_invalid",
                "runtime layer digest must be 64 lower-case hexadecimal characters",
                source: root, field: member.path)
        }
    }
    None
}

// Open and verify every launch member in one native pass. On return the
// descriptors are owned by the caller and remain valid until closed.
func pluginLayerLaunchOpen(root: String, members: Array<PluginPackageLayerMember>):
    (Array<Int32>, Array<Bool>) {
    match (pluginLayerMemberBounds(root, members)) {
        case Some(error) => throw PluginPackageLaunchError(error.code, error.message, field: error.field)
        case None => ()
    }
    let descriptors = ArrayList<Int32>()
    let flags = ArrayList<Bool>()
    let outcome = unsafe {
        let rootName = LibC.mallocCString(root)
        let paths = LibC.malloc<CString>(count: members.size)
        let sizes = LibC.malloc<Int64>(count: members.size)
        let expected = LibC.malloc<CString>(count: members.size)
        let modes = LibC.malloc<Int32>(count: members.size)
        let opened = LibC.malloc<Int32>(count: members.size)
        let copied = LibC.malloc<Int32>(count: members.size)
        try {
            for (index in 0..members.size) {
                paths.write(index, LibC.mallocCString(members[index].path))
                sizes.write(index, members[index].bytes)
                expected.write(index, LibC.mallocCString(members[index].digest))
                modes.write(index, if (members[index].executable) { 1 } else { 0 })
                opened.write(index, -1)
                copied.write(index, 0)
            }
            let code = axyndra_layer_launch_open(rootName, paths, sizes, modes, expected,
                Int32(members.size), opened, copied)
            for (index in 0..members.size) {
                LibC.free(expected.read(index)); LibC.free(paths.read(index))
            }
            if (code != 0) { throw PluginPackageLaunchError("plugin.runtime_layer_launch_failed",
                "runtime layer launch members could not be opened and measured (errno " +
                (-code).toString() + ")") }
            for (index in 0..members.size) {
                let descriptor = opened.read(index)
                if (descriptor < 0) {
                    throw PluginPackageLaunchError("plugin.runtime_layer_launch_failed",
                        "runtime layer launch member was not retained", field: members[index].path)
                }
                descriptors.add(descriptor)
                flags.add(copied.read(index) != 0)
            }
            0
        } finally {
            LibC.free(copied); LibC.free(opened); LibC.free(modes); LibC.free(sizes)
            LibC.free(expected); LibC.free(paths); LibC.free(rootName)
        }
    }
    if (outcome != 0) { throw PluginPackageLaunchError("plugin.runtime_layer_launch_failed",
        "runtime layer launch failed") }
    (descriptors.toArray(), flags.toArray())
}

// Replace one retained unsealed member with an anonymous sealed memfd over the
// same bytes, measured again after the copy. The caller pays for the copy
// before this call.
func pluginLayerLaunchCopy(descriptor: Int32, member: PluginPackageLayerMember): Int32 {
    unsafe {
        let expected = LibC.mallocCString(member.digest)
        let copied = LibC.malloc<Int32>()
        try {
            copied.write(-1)
            let code = axyndra_layer_launch_copy(descriptor, expected, member.bytes, copied)
            if (code != 0) {
                throw PluginPackageLaunchError("plugin.runtime_layer_copy_failed",
                    "runtime layer memfd copy did not reproduce the verified digest (errno " +
                    (-code).toString() + ")", field: member.path)
            }
            copied.read()
        } finally {
            LibC.free(copied); LibC.free(expected)
        }
    }
}

func pluginLayerCloseDescriptor(descriptor: Int32): Unit {
    if (descriptor >= 0) { unsafe { let _ = axyndra_layer_close_descriptor(descriptor) } }
}
