package agent_host_runtime

import agent_domain.*
import std.fs.*
import std.unittest.*
import std.unittest.testmacro.*

private func checkManagedImage(root: String, paid: LogicalJsonOwnerReservation): Unit {
    let path = root + "/worker"
    let bytes = Array<Byte>(65539, repeat: 97u8)
    File.writeTo(path, bytes)
    let _ = FileInfo(path).setExecutable(true)
    let original = hostLifecycleExecutable(path)
    let image = HostManagedExecutableImage(original, paid)
    @Expect(hostLifecycleServiceExecutable("worker", root, image: Some(image)).digest, original.digest)
    for (offset in [0, 65535, 65536, 65538]) {
        bytes[offset] = 98u8
        File.writeTo(path, bytes)
        let rejected = try {
            let _ = hostLifecycleServiceExecutable("worker", root, image: Some(image))
            false
        } catch (error: Exception) { error.message == "plugin.lifecycle_executable_changed" }
        @Expect(rejected)
        bytes[offset] = 97u8
    }
    for (length in [65536, 65540]) {
        File.writeTo(path, Array<Byte>(length, repeat: 97u8))
        let rejected = try {
            let _ = hostLifecycleServiceExecutable("worker", root, image: Some(image))
            false
        } catch (error: Exception) { error.message == "plugin.lifecycle_executable_changed" }
        @Expect(rejected)
    }
}

@Test
class ManagedExecutableImageTests {
    @TestCase
    func exactContentRequiresEveryChunkAndOriginalEof(): Unit {
        let root = Directory.createTemp("/tmp").toString()
        let payment = LogicalJsonOwnerBudget().acquire(1048576)
        try { checkManagedImage(root, payment) }
        finally { payment.close(); remove(root, recursive: true) }
    }
}
