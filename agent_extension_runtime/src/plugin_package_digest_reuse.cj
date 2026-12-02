package agent_extension_runtime

import std.collection.*

private enum PluginRegistryStartupDigestReusePhase { Capturing | Ready | Reusing | Closed }

private class PluginRegistryStartupDigestReuseEntry {
    let identity: String
    let digest: String
    var valid = true

    init(identity: String, digest: String) {
        this.identity = identity
        this.digest = digest
    }
}

// Registry owns this context across exactly one constructor load and the
// immediate first startup-fence reload. Checked identity includes tree paths,
// regular/non-symlink type, size and executable mode, but not bytes; same-
// identity byte changes in that gap may be missed.
public class PluginRegistryStartupDigestReuse {
    private let entries = HashMap<String, PluginRegistryStartupDigestReuseEntry>()
    private var phase = PluginRegistryStartupDigestReusePhase.Capturing

    public init() {}

    public func finishCapture(): Unit {
        if (!isCapturing()) { throw IllegalStateException("package digest capture is closed") }
        phase = PluginRegistryStartupDigestReusePhase.Ready
    }

    public func beginReuse(): Unit {
        if (!isReady()) { throw IllegalStateException("package digest reuse is not ready") }
        phase = PluginRegistryStartupDigestReusePhase.Reusing
    }

    public func close(): Unit {
        entries.clear()
        phase = PluginRegistryStartupDigestReusePhase.Closed
    }

    private func isCapturing(): Bool {
        match (phase) {
            case PluginRegistryStartupDigestReusePhase.Capturing => true
            case _ => false
        }
    }

    private func isReady(): Bool {
        match (phase) {
            case PluginRegistryStartupDigestReusePhase.Ready => true
            case _ => false
        }
    }

    private func isReusing(): Bool {
        match (phase) {
            case PluginRegistryStartupDigestReusePhase.Reusing => true
            case _ => false
        }
    }

    func capturesDigest(): Bool { isCapturing() }

    func checksIdentity(root: String): Bool {
        if (!isReusing()) { return false }
        match (entries.get(root)) {
            case Some(entry) => entry.valid
            case None => false
        }
    }

    func cachedDigest(root: String, identity: String): ?String {
        if (!isReusing()) { return None<String> }
        match (entries.get(root)) {
            case Some(entry) =>
                if (!entry.valid || entry.identity != identity) {
                    entry.valid = false
                    None<String>
                } else {
                    Some(entry.digest)
                }
            case None => None<String>
        }
    }

    func invalidate(root: String): Unit {
        if (!isReusing()) { return }
        match (entries.get(root)) {
            case Some(entry) => entry.valid = false
            case None => ()
        }
    }

    func remember(root: String, identity: String, digest: String,
        accounting: PluginPackageMetadataAccounting): Unit {
        if (!isCapturing()) { return }
        match (entries.get(root)) {
            case Some(entry) =>
                if (entry.valid && (entry.identity != identity || entry.digest != digest)) {
                    entry.valid = false
                }
            case None =>
                // The small retained map entry survives until the one-use
                // startup window closes, so prepay it through Registry custody.
                accounting.beforeDigestWork(1024)
                entries[root] = PluginRegistryStartupDigestReuseEntry(identity, digest)
        }
    }
}
