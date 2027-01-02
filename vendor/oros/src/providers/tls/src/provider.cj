/*
 * The AWS-LC provider instance behind `oros.tls.TlsProvider`.
 *
 * Source: Wirestack `src/internal/tls_engine/package.cj` (provider adapter) and
 * `src/internal/tls_engine/engine.cj` (`NativeTlsEngine` configuration paths) at
 * commit d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see
 * THIRD_PARTY_NOTICES.md and docs/oros/wirestack-tls.md).
 *
 * No CString or native handle crosses the provider boundary. Identity, trust,
 * protocol policy and ticket partitions belong to one immutable context of
 * one provider instance, not to its build fingerprint.
 */

package oros_awslc

import oros.bytes.ByteView
import oros.crypto.Sha256Digest
import oros.tls.{ClientAuthentication, TlsBoundExternalKeyEngine, TlsCapability, TlsCapabilities, TlsCertificate,
    TlsClientContext, TlsClientContextPreflight, TlsEngine, TlsErrorCode, TlsException, TlsExternalDecryptingEngine,
    TlsExternalIdentityValidator, TlsPeerEvidence, TlsPeerEvidenceReporting,
    TlsExternalKey, TlsExternalSigningEngine, TlsHandshakeInfo, TlsHandshakeReporting, TlsHandshakeStep,
    TlsLocalIdentity, TlsPinScope, TlsPlaintextRead, TlsPlaintextWrite, TlsProvider,
    TlsProviderManifest, TlsReferenceIdentity, TlsRoutedServerProvider, TlsRuntimeSnapshot, TlsSecurityPolicy,
    TlsSecurityProfile, TlsServerContext, TlsServerContextPreflight, TlsServerContextSelector,
    TlsServerNameSelectingEngine, TlsShutdownStep, TlsTrustPolicy, TlsTrustPolicyKind,
    TlsSignatureAlgorithm, TlsVersion}
import std.collection.ArrayList
import std.net.IPAddress
import std.sync.Monitor

/**
 * 创建独立的 AWS-LC TLS 提供方，校验原生 ABI 并读取后端能力。消费方须显式链接原生提供方。
 *
 * @param enableClientSessions 是否为本实例启用客户端会话票据存储，默认 `false`。启用不保证对端接受恢复。
 * @return 持有独立原生资源的提供方；使用完毕后由调用方关闭。
 * @throws TlsException ABI 版本不匹配、原生实例创建失败或缺少必要的后端标识，错误码为 `ProviderFailure`。
 */
public func openAwsLcProvider(enableClientSessions!: Bool = false): TlsProvider { AwsLcProvider(enableClientSessions) }

private func requiredText(value: CString, field: String): String {
    if (value.isNull()) {
        throw TlsException(TlsErrorCode.ProviderFailure,
            "TLS provider returned no ${field}")
    }
    value.toString()
}

/* The tuple a provider instance is: one native handle and its identity. */
class AwsLcProvider <: TlsProvider & TlsRoutedServerProvider & TlsExternalIdentityValidator &
    TlsClientContextPreflight & TlsServerContextPreflight & Sha256Digest {
    private let lease: ProviderLease
    private let gate = Monitor()
    private let providerManifest: TlsProviderManifest
    private let buildFingerprint: String
    private let sessions: ?AwsClientTicketStore

    init(enableClientSessions: Bool) {
        sessions = if (enableClientSessions) { Some(AwsClientTicketStore()) } else { None<AwsClientTicketStore> }
        let abi = unsafe { oros_tls_provider_abi_version() }
        if (abi != ProviderAbiVersion) {
            throw TlsException(TlsErrorCode.ProviderFailure,
                "TLS provider ABI version mismatch", providerStatus: Int32(abi))
        }
        let out = Array<UInt64>(1, repeat: 0u64)
        let status = unsafe {
            let raw = acquireArrayRawData(out)
            try { oros_tls_provider_create(raw.pointer) } finally { releaseArrayRawData(raw) }
        }
        if (status != ProviderOk || out[0] == 0u64) {
            throw TlsException(TlsErrorCode.ProviderFailure,
                "failed to create the AWS-LC TLS provider", providerStatus: status)
        }
        let created = out[0]
        let identity = unsafe {
            (requiredText(oros_tls_provider_id(created), "provider id"),
                requiredText(oros_tls_provider_version(created), "version"),
                requiredText(oros_tls_provider_fingerprint(created), "fingerprint"),
                requiredText(oros_tls_provider_backend(created), "backend"),
                requiredText(oros_tls_provider_patch_level(created), "patch level"),
                requiredText(oros_tls_provider_build_fingerprint(created), "build fingerprint"),
                oros_tls_provider_capabilities(created))
        }
        lease = ProviderLease(created)
        providerManifest = TlsProviderManifest(identity[0], identity[1], identity[2], identity[3],
            identity[4], identity[6])
        buildFingerprint = identity[5]
    }

    public func manifest(): TlsProviderManifest { providerManifest }

    public func validateExternalIdentity(leaf: TlsCertificate, key: TlsExternalKey): Unit {
        lease.withHandle({ _ => validateExternalLeaf(leaf.derBytes(), key) })
    }

    public func capabilities(): TlsCapabilities {
        /* System trust availability is a platform fact, decided by the caller. */
        TlsCapabilities.fromManifest(providerManifest)
    }

    public func runtimeSnapshot(): TlsRuntimeSnapshot {
        let snapshot = lease.withHandle({ current =>
            let external = unsafe { oros_tls_provider_external_openssl_dependency(current) }
            let target = unsafe {
                requiredText(oros_tls_provider_target_triple(current), "target triple")
            }
            (external, target)
        })
        let external = snapshot[0]
        let target = snapshot[1]
        if (external < 0) {
            throw TlsException(TlsErrorCode.ProviderFailure,
                "TLS provider returned no dependency identity")
        }
        let versions = ArrayList<String>()
        if (providerManifest.supports(TlsCapability.Tls12)) { versions.add("1.2") }
        if (providerManifest.supports(TlsCapability.Tls13)) { versions.add("1.3") }
        let httpVersions = ArrayList<String>()
        httpVersions.add("1.1")
        let flags = ArrayList<String>()
        if (providerManifest.supports(TlsCapability.CustomRoots)) { flags.add("custom-roots") }
        if (providerManifest.supports(TlsCapability.ClientCertificate)) {
            flags.add("client-certificate")
        }
        if (providerManifest.supports(TlsCapability.ServerMode)) { flags.add("server") }
        TlsRuntimeSnapshot(providerManifest, target,
            buildFingerprint, external != 0, "caller-supplied",
            versions.toArray(), httpVersions.toArray(), flags.toArray())
    }

    // SHA256 is synchronous and retains neither pin. Hold the same provider lease
    // as a random draw so a closed provider never starts a digest, even for "".
    public func sha256(input: Array<Byte>): Array<Byte> {
        let output = Array<Byte>(32, repeat: 0u8)
        let status = lease.withHandle({ _ =>
            unsafe {
                let dst = acquireArrayRawData(output)
                try {
                    let src = acquireArrayRawData(input)
                    try { oros_tls_sha256(src.pointer, UInt64(input.size), dst.pointer) }
                    finally { releaseArrayRawData(src) }
                } finally { releaseArrayRawData(dst) }
            }
        })
        if (status != ProviderOk) {
            throw TlsException(TlsErrorCode.ProviderFailure, "SHA-256 failed", providerStatus: status)
        }
        output
    }

    public func fillSecureRandom(output: Array<Byte>): Unit {
        if (output.isEmpty()) {
            /* Still refuse after close, with the same classification. */
            lease.withHandle({ _ => () })
            return
        }
        let status = lease.withHandle({ current =>
            unsafe {
                let raw = acquireArrayRawData(output)
                try { oros_tls_provider_random(current, raw.pointer, UInt64(output.size)) }
                finally { releaseArrayRawData(raw) }
            }
        })
        if (status != ProviderOk) {
            throw TlsException(TlsErrorCode.ProviderFailure,
                "secure random generation failed", providerStatus: status)
        }
    }

    public func createClientEngine(context: TlsClientContext, reference: TlsReferenceIdentity,
        serverName!: ?String = None, peerPort!: ?UInt16 = None): TlsEngine {
        /* The provider handle is leased for creation only; the engine owns its
         * own handle afterwards and the provider may close independently. */
        let engine = lease.withHandle({ current =>
            requireOwner(context.capabilities.manifest)
            AwsLcEngine(current, EngineClient, context.security, providerManifest)
        })
        var configured = false
        try {
            let sni = configureClient(engine, context, reference, serverName)
            if (let Some(store) <- sessions && let Some(port) <- peerPort) {
                engine.configureClientTickets(store.bind(context.sessionKey(reference, sni, port)))
            }
            configured = true
            engine
        } finally { if (!configured) { engine.close() } }
    }

    public func validateClientContext(context: TlsClientContext): Unit {
        // The client allocator does not read or rotate native server ticket
        // keys. The private engine never acquires a client ticket binding.
        lease.withHandle({ current =>
            requireOwner(context.capabilities.manifest)
            let engine = AwsLcEngine(current, EngineClient, context.security, providerManifest)
            try { let _ = configureClient(engine, context, TlsReferenceIdentity.Dns("preflight.invalid"), None) }
            finally { engine.close() }
        })
    }

    private func configureClient(engine: AwsLcEngine, context: TlsClientContext, reference: TlsReferenceIdentity,
        serverName: ?String): ?String {
        if (context.keyLogEnabled) {
            throw TlsException(TlsErrorCode.UnsupportedCapability, "key logging requires a dedicated provider")
        }
        let peer = reference.text
        let sni = serverName.map { name => TlsReferenceIdentity.Dns(name).text }
        engine.configureTrust(context.trust)
        if (let Some(name) <- sni) { engine.configureServerName(name) }
        match (reference) {
            case TlsReferenceIdentity.Dns(_) => engine.configureDnsReference(peer)
            case TlsReferenceIdentity.Ip(address) => engine.configureIpReference(address)
        }
        engine.enablePeerVerification(peer)
        if (let Some(identity) <- context.identity) { engine.configureIdentity(identity) }
        engine.configureAlpn(context.alpnProtocols(), optional: context.alpnOptional)
        sni
    }

    public func createServerEngine(context: TlsServerContext): TlsEngine {
        newServer(context.capabilities.manifest, context.security, { engine => engine.configureServer(context) })
    }

    public func validateServerContext(context: TlsServerContext): Unit {
        let engine = lease.withHandle({ current =>
            requireOwner(context.capabilities.manifest)
            AwsLcEngine(current, EngineServer, context.security, providerManifest, preflight: true)
        })
        try { engine.configureServer(context, preflight: true) }
        finally { engine.close() }
    }

    public func createRoutedServerEngine(selector: TlsServerContextSelector): TlsEngine {
        newServer(selector.manifest, TlsSecurityPolicy.forProfile(TlsSecurityProfile.Modern),
            { engine => engine.enableRoutes(selector) })
    }

    private func newServer(owner: TlsProviderManifest, security: TlsSecurityPolicy, configure: (AwsLcEngine) -> Unit): TlsEngine {
        let engine = lease.withHandle({ current =>
            requireOwner(owner)
            // Only server creation reads/rotates this provider's native ticket key.
            synchronized(gate) { AwsLcEngine(current, EngineServer, security, providerManifest) }
        })
        var configured = false
        try {
            configure(engine)
            configured = true
            engine
        } finally { if (!configured) { engine.close() } }
    }

    private func requireOwner(owner: TlsProviderManifest): Unit {
        if (!owner.sameProviderInstance(providerManifest)) {
            throw TlsException(TlsErrorCode.ProviderMismatch, "TLS context belongs to another provider instance")
        }
    }

    /* Waits for in-flight native calls, then destroys the handle once. */
    public func close(): Unit {
        try { lease.close() } finally { if (let Some(store) <- sessions) { store.close() } }
    }
}

private func nativeVersion(version: TlsVersion): Int32 {
    match (version) { case TlsVersion.Tls12 => 12; case TlsVersion.Tls13 => 13 }
}

/* One engine; the provider handle stays owned by the provider instance. */
class AwsLcEngine <: TlsEngine & TlsHandshakeReporting & TlsPeerEvidenceReporting & TlsServerNameSelectingEngine &
    TlsExternalSigningEngine & TlsExternalDecryptingEngine & TlsBoundExternalKeyEngine {
    // One SSL object. Serialize native steps, their failure diagnostics and final release.
    private let gate = Monitor()
    private var handle: UInt64
    private let providerManifest: TlsProviderManifest
    private var routes: ?TlsServerContextSelector = None
    private var requested: ?String = None
    private var reference: ?String = None
    private var ticket: ?AwsClientTicket = None
    private var verifiedHandshake = false
    private var completedHandshake = false
    private var installedPins: Int64 = 0
    private var externalKey: ?TlsExternalKey = None

    init(providerHandle: UInt64, role: Int32, security: TlsSecurityPolicy,
        providerManifest: TlsProviderManifest, preflight!: Bool = false) {
        let out = Array<UInt64>(1, repeat: 0u64)
        let minimum = nativeVersion(security.minimumVersion)
        let maximum = nativeVersion(security.maximumVersion)
        let status = unsafe {
            let raw = acquireArrayRawData(out)
            try {
                // The fixed one-element output remains pinned for the FFI
                // call only. The preflight handle never changes provider state.
                if (preflight) { oros_tls_engine_create_server_preflight(providerHandle, minimum, maximum, raw.pointer) }
                else { oros_tls_engine_create(providerHandle, role, minimum, maximum, raw.pointer) }
            } finally {
                releaseArrayRawData(raw)
            }
        }
        if (status != ProviderOk || out[0] == 0u64) {
            throw TlsException(TlsErrorCode.ProviderFailure, "TLS engine creation failed",
                providerStatus: status)
        }
        handle = out[0]
        this.providerManifest = providerManifest
    }

    private func requireLive(): Unit {
        if (handle == 0u64) { throw TlsException(TlsErrorCode.Closed, "the TLS engine is closed") }
    }

    func enableRoutes(table: TlsServerContextSelector): Unit {
        requireOk("SNI routing", unsafe { oros_tls_engine_enable_server_name_selection(handle) })
        routes = Some(table)
    }

    func configureServer(context: TlsServerContext, preflight!: Bool = false): Unit {
        if (context.keyLogEnabled) { throw TlsException(TlsErrorCode.UnsupportedCapability, "key logging requires a dedicated provider") }
        if (!preflight) { configureTicketPartition(context.contextVersion) }
        configureIdentity(context.identity)
        configureAlpn(context.alpnProtocols())
        if (context.clientAuthentication != ClientAuthentication.None) {
            configureTrust(context.clientTrust.getOrThrow())
            configureClientAuthentication(context.clientAuthentication)
        }
    }

    public func selectServerContext(): Unit {
        synchronized(gate) {
            requireLive()
            let table = match (routes) {
                case Some(value) => value
                case None => throw TlsException(TlsErrorCode.ProtocolViolation, "no pending TLS SNI route")
            }
            let name = Array<Byte>(253, repeat: 0)
            let n = Array<UInt64>(1, repeat: 0)
            let status = unsafe {
                let bytes = acquireArrayRawData(name)
                let size = acquireArrayRawData(n)
                try { oros_tls_engine_server_name_selection_request(handle, bytes.pointer, UInt64(name.size), size.pointer) }
                finally { releaseArrayRawData(size); releaseArrayRawData(bytes) }
            }
            if (status != ProviderOk) { throw TlsException(TlsErrorCode.ProtocolViolation, "no native SNI request", providerStatus: status) }
            var applied = false
            try {
                requested = if (n[0] == 0u64) { None<String> } else { Some(String.fromUtf8(name[..Int64(n[0])])) }
                let context = table.select(requested)
                requireOk("SNI route versions", unsafe { oros_tls_engine_set_protocol_versions(handle,
                    nativeVersion(context.minimumVersion), nativeVersion(context.maximumVersion)) })
                configureServer(context)
                requireOk("SNI route completion", unsafe { oros_tls_engine_complete_server_name_selection(handle) })
                applied = true
            } finally {
                routes = None
                if (!applied) {
                    externalKey = None
                    unsafe { let _ = oros_tls_engine_fail_server_name_selection(handle) }
                }
            }
        }
    }


    /* ---- configuration, all before the first handshake byte ---- */

    func configureTrust(policy: TlsTrustPolicy): Unit {
        if (policy.kind == TlsTrustPolicyKind.System || policy.kind == TlsTrustPolicyKind.SystemPlusCustomRoots) {
            let source = match (policy.systemSource()) {
                case Some(value) => value
                case None => throw TlsException(TlsErrorCode.UnsupportedCapability,
                    "system trust requires a caller-selected CA snapshot")
            }
            var anchors = 0u32
            let count = Array<UInt32>(1, repeat: 0)
            for (part in source.pemInputs()) {
                let pem = part.pemBytes()
                let kind: Int32 = if (part.expectedHash.isNone()) { 0 } else if (part.isCrl) { 2 } else { 1 }
                let status = unsafe {
                    let input = acquireArrayRawData(pem)
                    try {
                        let output = acquireArrayRawData(count)
                        try { oros_tls_engine_import_system_pem(handle, input.pointer, UInt64(pem.size),
                            kind, part.expectedHash ?? 0u32, output.pointer) }
                        finally { releaseArrayRawData(output) }
                    } finally { releaseArrayRawData(input) }
                }
                requireOk("system trust material", status)
                anchors += count[0]
            }
            if (anchors == 0u32) { throw TlsException(TlsErrorCode.ProviderFailure, "CA snapshot contains no anchors") }
        }
        match (policy.kind) {
            case TlsTrustPolicyKind.CustomRoots | TlsTrustPolicyKind.SystemPlusCustomRoots =>
                match (policy.customRootsSnapshot()) {
                    case Some(chain) =>
                        for (certificate in chain.certificates()) {
                            let der = certificate.derBytes()
                            let status = unsafe {
                                let raw = acquireArrayRawData(der)
                                try {
                                    oros_tls_engine_add_trust_anchor_der(handle, raw.pointer,
                                        UInt64(der.size))
                                } finally {
                                    releaseArrayRawData(raw)
                                }
                            }
                            requireOk("trust anchor", status)
                        }
                    case None => ()
                }
            case TlsTrustPolicyKind.System => ()
            /* Pins are added below; the chain still verifies normally. */
            case TlsTrustPolicyKind.PinnedPublicKeys => ()
        }
        let pinned = match (policy.kind) {
            case TlsTrustPolicyKind.PinnedPublicKeys => true
            case _ => false
        }
        if (pinned) {
            for (pin in policy.pinsSnapshot()) {
                let digest = pin.digestBytes()
                let scope: Int32 = match (pin.scope) {
                    case TlsPinScope.LeafCertificateSpki => 0
                    case TlsPinScope.AnyCertificateSpki => 1
                }
                let status = unsafe {
                    let raw = acquireArrayRawData(digest)
                    try { oros_tls_engine_add_spki_sha256_pin(handle, raw.pointer, scope) }
                    finally { releaseArrayRawData(raw) }
                }
                requireOk("SPKI pin", status)
                installedPins++
            }
        }
    }

    func configureServerName(name: String): Unit {
        let status = unsafe {
            let raw = acquireArrayRawData(withNul(name.toArray()))
            try { oros_tls_engine_set_server_name(handle, CString(raw.pointer)) }
            finally { releaseArrayRawData(raw) }
        }
        requireOk("SNI server name", status)
    }

    func configureDnsReference(name: String): Unit {
        let status = unsafe {
            let raw = acquireArrayRawData(withNul(name.toArray()))
            try {
                oros_tls_engine_set_dns_reference_identity(handle, CString(raw.pointer))
            } finally {
                releaseArrayRawData(raw)
            }
        }
        requireOk("DNS reference identity", status)
    }

    /*
     * The provider ABI takes the raw 4- or 16-byte address. The standard value
     * supplies exactly that through `getAddressBytes()`, so no textual
     * re-parsing and no hand-written IP parser is involved.
     */
    func configureIpReference(address: IPAddress): Unit {
        let octets = address.getAddressBytes()
        if (octets.size != 4 && octets.size != 16) {
            throw TlsException(TlsErrorCode.ProviderFailure,
                "an IP reference identity must be 4 or 16 bytes")
        }
        let status = unsafe {
            let raw = acquireArrayRawData(octets)
            try {
                oros_tls_engine_set_ip_reference_identity(handle, raw.pointer, UInt64(octets.size))
            } finally {
                releaseArrayRawData(raw)
            }
        }
        requireOk("IP reference identity", status)
    }

    func enablePeerVerification(peer: String): Unit {
        requireOk("peer verification",
            unsafe { oros_tls_engine_enable_peer_verification(handle) })
        reference = Some(peer)
    }

    func configureClientAuthentication(mode: ClientAuthentication): Unit {
        let required: Int32 = match (mode) {
            case ClientAuthentication.Required => 1
            case _ => 0
        }
        requireOk("client certificate authentication",
            unsafe { oros_tls_engine_configure_client_authentication(handle, required) })
    }

    func configureIdentity(identity: TlsLocalIdentity): Unit {
        let certificates = identity.certificateChain.certificates()
        let leaf = certificates[0].derBytes()
        let delegated = identity.privateKey.externalBinding()
        if (let Some(key) <- delegated) { configureExternalKey(handle, leaf, key) }
        else { configurePkcs8(identity, leaf) }
        for (index in 1..certificates.size) {
            let der = certificates[index].derBytes()
            let status = unsafe {
                let raw = acquireArrayRawData(der)
                try {
                    oros_tls_engine_add_identity_chain_certificate_der(handle, raw.pointer,
                        UInt64(der.size))
                } finally {
                    releaseArrayRawData(raw)
                }
            }
            requireOk("local identity chain certificate", status)
        }
        externalKey = delegated
    }

    private func configurePkcs8(identity: TlsLocalIdentity, leaf: Array<Byte>): Unit {
        identity.privateKey.withPkcs8({ key =>
            let status = unsafe {
                let leafInput = acquireArrayRawData(leaf)
                try {
                    let keyInput = acquireArrayRawData(key)
                    try {
                        oros_tls_engine_set_identity_pkcs8(handle, leafInput.pointer, UInt64(leaf.size),
                            keyInput.pointer, UInt64(key.size))
                    } finally { releaseArrayRawData(keyInput) }
                } finally { releaseArrayRawData(leafInput) }
            }
            requireOk("local PKCS#8 identity", status)
        })
    }

    public func pendingExternalKey(): ?TlsExternalKey {
        synchronized(gate) { requireLive(); externalKey }
    }

    public func pendingSignatureAlgorithm(): TlsSignatureAlgorithm {
        synchronized(gate) { requireLive(); nativeSignatureAlgorithm(handle) }
    }

    public func pendingSignatureInput(): Array<Byte> {
        synchronized(gate) { requireLive(); nativeKeyInput(handle, true) }
    }

    public func pendingDecryptionCiphertext(): Array<Byte> {
        synchronized(gate) { requireLive(); nativeKeyInput(handle, false) }
    }

    public func completeSignature(signature: Array<Byte>): Unit {
        synchronized(gate) { requireLive(); finishNativeKey(handle, signature, true) }
    }

    public func completeDecryption(block: Array<Byte>): Unit {
        synchronized(gate) { requireLive(); finishNativeKey(handle, block, false) }
    }

    public func failSignature(): Unit {
        synchronized(gate) {
            requireLive()
            checkKeyStatus("provider refused to fail signature", unsafe { oros_tls_engine_fail_external_signature(handle) })
        }
    }

    public func failDecryption(): Unit {
        synchronized(gate) {
            requireLive()
            checkKeyStatus("provider refused to fail decryption", unsafe { oros_tls_engine_fail_external_decryption(handle) })
        }
    }

    func configureAlpn(protocols: Array<String>, optional!: Bool = false): Unit {
        if (protocols.isEmpty()) { return }
        let wire = ArrayList<Byte>()
        for (protocol in protocols) {
            wire.add(UInt8(protocol.size))
            for (value in protocol.toArray()) { wire.add(value) }
        }
        let encoded = wire.toArray()
        let status = unsafe {
            let raw = acquireArrayRawData(encoded)
            try {
                if (optional) { oros_tls_engine_set_optional_alpn_protocols(handle, raw.pointer, UInt64(encoded.size)) }
                else { oros_tls_engine_set_alpn_protocols(handle, raw.pointer, UInt64(encoded.size)) }
            } finally { releaseArrayRawData(raw) }
        }
        requireOk("ALPN protocol list", status)
    }

    func configureClientTickets(binding: AwsClientTicket): Unit {
        binding.offer(handle)
        ticket = Some(binding)
    }

    // Never run fallible cache work between SSL_read filling an application
    // buffer and reporting its plaintext count. Query only already received records.
    private func captureTicket(): Unit {
        if (verifiedHandshake && let Some(binding) <- ticket) { binding.capture(handle) }
    }

    func configureTicketPartition(epoch: UInt64): Unit {
        // Each immutable context has a process-unique epoch; provider keys never cross processes.
        let bytes = Array<Byte>(8, { i => UInt8((epoch >> UInt64(56 - i * 8)) & 255u64) })
        let status = unsafe {
            let raw = acquireArrayRawData(bytes)
            try { oros_tls_engine_set_session_id_context(handle, raw.pointer, UInt64(bytes.size)) }
            finally { releaseArrayRawData(raw) }
        }
        requireOk("server TLS ticket partition", status)
    }


    /* ---- stepping ---- */

    public func handshakeStep(): TlsHandshakeStep {
        synchronized(gate) { requireLive(); stepHandshake() }
    }
    private func stepHandshake(): TlsHandshakeStep {
        let out = Array<Int32>(1, repeat: 0)
        let status = unsafe {
            let raw = acquireArrayRawData(out)
            try { oros_tls_engine_handshake_step(handle, raw.pointer) }
            finally { releaseArrayRawData(raw) }
        }
        if (status != ProviderOk) { throw failure("TLS handshake") }
        match (out[0]) {
            case 0 =>
                // SSL initialization alone is insufficient: ALPN and ticket
                // checks must also have succeeded in the native step.
                completedHandshake = true
                TlsHandshakeStep.Complete
            case 1 => TlsHandshakeStep.WantRead
            case 2 => TlsHandshakeStep.WantWrite
            case 3 => TlsHandshakeStep.NeedSignature
            case 4 => TlsHandshakeStep.NeedServerSelection
            case 5 => TlsHandshakeStep.NeedDecryption
            case _ => throw TlsException(TlsErrorCode.ProtocolViolation, "unknown TLS engine handshake step")
        }
    }

    public func pendingCiphertext(): Int64 {
        synchronized(gate) { requireLive(); pending() }
    }
    private func pending(): Int64 {
        let out = Array<UInt64>(1, repeat: 0u64)
        let status = unsafe {
            let raw = acquireArrayRawData(out)
            try { oros_tls_engine_pending_ciphertext(handle, raw.pointer) }
            finally { releaseArrayRawData(raw) }
        }
        if (status != ProviderOk) { throw failure("TLS ciphertext query") }
        Int64(out[0])
    }

    public func drainCiphertext(destination: Array<Byte>): Int64 {
        synchronized(gate) { requireLive(); drain(destination) }
    }
    private func drain(destination: Array<Byte>): Int64 {
        if (destination.isEmpty()) { return 0 }
        let out = Array<UInt64>(1, repeat: 0u64)
        let status = unsafe {
            let target = acquireArrayRawData(destination)
            let count = acquireArrayRawData(out)
            try {
                oros_tls_engine_drain_ciphertext(handle, target.pointer, UInt64(destination.size),
                    count.pointer)
            } finally {
                releaseArrayRawData(count)
                releaseArrayRawData(target)
            }
        }
        if (status != ProviderOk) { throw failure("TLS ciphertext drain") }
        Int64(out[0])
    }

    public func feedCiphertext(source: ByteView): Int64 {
        synchronized(gate) { requireLive(); feed(source) }
    }
    private func feed(source: ByteView): Int64 {
        if (source.size == 0) { return 0 }
        let bytes = source.toArray()
        let out = Array<UInt64>(1, repeat: 0u64)
        let status = unsafe {
            let raw = acquireArrayRawData(bytes)
            let count = acquireArrayRawData(out)
            try {
                oros_tls_engine_feed_ciphertext(handle, raw.pointer, UInt64(bytes.size),
                    count.pointer)
            } finally {
                releaseArrayRawData(count)
                releaseArrayRawData(raw)
            }
        }
        if (status != ProviderOk) { throw failure("TLS ciphertext feed") }
        Int64(out[0])
    }

    public func readPlaintext(destination: Array<Byte>): TlsPlaintextRead {
        synchronized(gate) { requireLive(); readPlain(destination) }
    }
    private func readPlain(destination: Array<Byte>): TlsPlaintextRead {
        captureTicket()
        let count = Array<UInt64>(1, repeat: 0u64)
        let step = Array<Int32>(1, repeat: 0)
        let status = unsafe {
            let target = acquireArrayRawData(destination)
            let readCount = acquireArrayRawData(count)
            let stepOut = acquireArrayRawData(step)
            try {
                oros_tls_engine_read_plaintext(handle, target.pointer, UInt64(destination.size),
                    readCount.pointer, stepOut.pointer)
            } finally {
                releaseArrayRawData(stepOut)
                releaseArrayRawData(readCount)
                releaseArrayRawData(target)
            }
        }
        if (status != ProviderOk) { throw failure("TLS plaintext read") }
        match (step[0]) {
            case 0 => TlsPlaintextRead.Data(Int64(count[0]))
            case 1 => TlsPlaintextRead.WantRead
            case 2 => TlsPlaintextRead.WantWrite
            case 3 => TlsPlaintextRead.PeerClosed
            case _ => throw failure("TLS plaintext read")
        }
    }

    public func writePlaintext(source: ByteView): TlsPlaintextWrite {
        synchronized(gate) { requireLive(); writePlain(source) }
    }
    private func writePlain(source: ByteView): TlsPlaintextWrite {
        let bytes = source.toArray()
        let count = Array<UInt64>(1, repeat: 0u64)
        let step = Array<Int32>(1, repeat: 0)
        let status = unsafe {
            let raw = acquireArrayRawData(bytes)
            let writtenCount = acquireArrayRawData(count)
            let stepOut = acquireArrayRawData(step)
            try {
                oros_tls_engine_write_plaintext(handle, raw.pointer, UInt64(bytes.size),
                    writtenCount.pointer, stepOut.pointer)
            } finally {
                releaseArrayRawData(stepOut)
                releaseArrayRawData(writtenCount)
                releaseArrayRawData(raw)
            }
        }
        if (status != ProviderOk) { throw failure("TLS plaintext write") }
        match (step[0]) {
            case 0 => TlsPlaintextWrite.Consumed(Int64(count[0]))
            case 1 => TlsPlaintextWrite.WantRead
            case 2 => TlsPlaintextWrite.WantWrite
            case 3 => TlsPlaintextWrite.PeerClosed
            case _ => throw failure("TLS plaintext write")
        }
    }

    public func shutdownStep(): TlsShutdownStep {
        synchronized(gate) { requireLive(); stepShutdown() }
    }
    private func stepShutdown(): TlsShutdownStep {
        let step = Array<Int32>(1, repeat: 0)
        let status = unsafe {
            let raw = acquireArrayRawData(step)
            try { oros_tls_engine_shutdown_step(handle, raw.pointer) }
            finally { releaseArrayRawData(raw) }
        }
        if (status != ProviderOk) { throw failure("TLS shutdown") }
        captureTicket()
        match (step[0]) {
            case 0 => TlsShutdownStep.Complete
            case 4 => TlsShutdownStep.Sent
            case 1 => TlsShutdownStep.WantRead
            case 2 => TlsShutdownStep.WantWrite
            case _ => throw failure("TLS shutdown")
        }
    }

    public func handshakeInfo(): TlsHandshakeInfo {
        synchronized(gate) {
            requireLive()
            let (info, _) = negotiatedInfo()
            verifiedHandshake = true
            captureTicket()
            info
        }
    }

    public func peerEvidence(): TlsPeerEvidence {
        synchronized(gate) {
            requireLive()
            if (!completedHandshake) {
                throw TlsException(TlsErrorCode.ProtocolViolation, "TLS handshake has not completed")
            }
            let (info, pin) = negotiatedInfo()
            if (info.resumed) { return TlsPeerEvidence.Resumed }
            awsPeerEvidence(handle, reference, pin, installedPins)
        }
    }

    private func negotiatedInfo(): (TlsHandshakeInfo, Int64) {
        let version = Array<Int32>(1, repeat: 0)
        let cipherSize = Array<UInt64>(1, repeat: 0u64)
        let alpnSize = Array<UInt64>(1, repeat: 0u64)
        let resumed = Array<Int32>(1, repeat: 0)
        let pinIndex = Array<Int64>(1, repeat: -1)
        let cipherBuffer = Array<Byte>(128, repeat: 0)
        // An ALPN protocol name has a one-octet length, not a 64-byte cap.
        let alpnBuffer = Array<Byte>(255, repeat: 0)
        let status = unsafe {
            let versionOut = acquireArrayRawData(version)
            let cipherOut = acquireArrayRawData(cipherBuffer)
            let cipherSizeOut = acquireArrayRawData(cipherSize)
            let alpnOut = acquireArrayRawData(alpnBuffer)
            let alpnSizeOut = acquireArrayRawData(alpnSize)
            let resumedOut = acquireArrayRawData(resumed)
            let pinOut = acquireArrayRawData(pinIndex)
            try {
                oros_tls_engine_handshake_info(handle, versionOut.pointer, cipherOut.pointer,
                    UInt64(cipherBuffer.size), cipherSizeOut.pointer, alpnOut.pointer,
                    UInt64(alpnBuffer.size), alpnSizeOut.pointer, resumedOut.pointer,
                    pinOut.pointer)
            } finally {
                releaseArrayRawData(pinOut)
                releaseArrayRawData(resumedOut)
                releaseArrayRawData(alpnSizeOut)
                releaseArrayRawData(alpnOut)
                releaseArrayRawData(cipherSizeOut)
                releaseArrayRawData(cipherOut)
                releaseArrayRawData(versionOut)
            }
        }
        if (status != ProviderOk) { throw failure("TLS handshake info") }
        let negotiatedVersion = match (version[0]) {
            case 12 => TlsVersion.Tls12
            case 13 => TlsVersion.Tls13
            case _ => throw TlsException(TlsErrorCode.ProtocolViolation,
                "the provider reported an unsupported TLS version")
        }
        let cipher = String.fromUtf8(cipherBuffer[..Int64(cipherSize[0])])
        let alpn = if (alpnSize[0] == 0u64) {
            None<String>
        } else {
            Some<String>(String.fromUtf8(alpnBuffer[..Int64(alpnSize[0])]))
        }
        let info = TlsHandshakeInfo(negotiatedVersion, cipher, alpn, resumed[0] != 0, providerManifest,
            requestedServerName: requested, verifiedReferenceIdentity: reference)
        (info, pinIndex[0])
    }

    public func close(): Unit {
        synchronized(gate) {
            if (handle != 0u64) {
                unsafe { oros_tls_engine_destroy(handle) }
                handle = 0u64
                routes = None
                externalKey = None
            }
        }
    }

    public func isClosed(): Bool { synchronized(gate) { handle == 0u64 } }

    private func requireOk(operation: String, status: Int32): Unit {
        if (status != ProviderOk) {
            throw TlsException(TlsErrorCode.ProviderFailure,
                "TLS provider rejected ${operation}", providerStatus: status)
        }
    }

    /* Maps the provider's last classification; the shared kind is derived. */
    private func failure(operation: String): TlsException {
        let errorClass = Array<Int32>(1, repeat: 0)
        let nativeReason = Array<Int64>(1, repeat: 0)
        let verifyResult = Array<Int64>(1, repeat: 0)
        let peerAlert = Array<Int32>(1, repeat: 0)
        let status = unsafe {
            let classOut = acquireArrayRawData(errorClass)
            let reasonOut = acquireArrayRawData(nativeReason)
            let verifyOut = acquireArrayRawData(verifyResult)
            let alertOut = acquireArrayRawData(peerAlert)
            try {
                oros_tls_engine_last_error(handle, classOut.pointer, reasonOut.pointer,
                    verifyOut.pointer, alertOut.pointer)
            } finally {
                releaseArrayRawData(alertOut)
                releaseArrayRawData(verifyOut)
                releaseArrayRawData(reasonOut)
                releaseArrayRawData(classOut)
            }
        }
        if (status != ProviderOk) {
            return TlsException(TlsErrorCode.ProviderFailure, "${operation} failed",
                providerStatus: status)
        }
        TlsException(decodeProviderError(errorClass[0]),
            "${operation} failed", providerStatus: Int32(truncateStatus(nativeReason[0])),
            verificationCode: Some(verifyResult[0]),
            peerAlert: Some(peerAlert[0]))
    }
}

/* Provider error classes are ABI values; the mapping is explicit and total. */
private func decodeProviderError(value: Int32): TlsErrorCode {
    match (value) {
        case 0 => TlsErrorCode.ProviderFailure
        case 1 => TlsErrorCode.ProtocolViolation
        case 2 => TlsErrorCode.UnsupportedVersion
        case 3 => TlsErrorCode.NoSharedCipher
        case 4 => TlsErrorCode.NoSharedAlpn
        case 5 => TlsErrorCode.CertificateUntrusted
        case 6 => TlsErrorCode.IdentityMismatch
        case 7 => TlsErrorCode.CertificateExpired
        case 8 => TlsErrorCode.CertificateRevoked
        case 9 => TlsErrorCode.ClientCertificateRequired
        case 10 => TlsErrorCode.PrivateKeyFailure
        case 11 => TlsErrorCode.PeerAlert
        case 12 => TlsErrorCode.InvalidRecord
        case 13 => TlsErrorCode.BadMac
        case 14 => TlsErrorCode.SessionFailure
        case _ => TlsErrorCode.ProviderFailure
    }
}

private func truncateStatus(value: Int64): Int64 {
    if (value > Int64(Int32.Max)) { return Int64(Int32.Max) }
    if (value < Int64(Int32.Min)) { return Int64(Int32.Min) }
    value
}

/* A NUL-terminated copy for the C string parameters; never retained. */
private func withNul(bytes: Array<Byte>): Array<Byte> {
    let out = Array<Byte>(bytes.size + 1, repeat: 0)
    for (index in 0..bytes.size) { out[index] = bytes[index] }
    out
}
