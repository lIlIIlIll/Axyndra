/* Adapted from Wirestack src/internal/tls_engine/package.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0; see THIRD_PARTY_NOTICES.md).
 * Provider-neutral execution and optional validation capabilities for Oros. */
package oros.tls

import oros.crypto.SecureRandom

/**
 * 应用显式选择的 TLS 执行接口。每个实现对象拥有一个提供方实例，原生句柄不向调用方暴露。
 */
public interface TlsProvider <: SecureRandom {
    /**
     * 查询当前实例的构建信息。
     *
     * @return 标识提供方及其版本和能力的清单。
     */
    func manifest(): TlsProviderManifest
    /**
     * 查询当前实例可用的功能。
     *
     * @return 用于构建上下文的能力集合。
     */
    func capabilities(): TlsCapabilities
    /**
     * 采集当前实例的运行时构建信息。
     *
     * @return 不含原生句柄的构建和功能快照。
     */
    func runtimeSnapshot(): TlsRuntimeSnapshot
    /**
     * 创建由调用方驱动并负责关闭的客户端引擎，不代为拨号。
     *
     * @param context 客户端信任、凭据和协议配置。
     * @param reference 必须按证书核验的对端身份。
     * @param serverName 要发送的 SNI，`None` 表示不发送。
     * @param peerPort 用于区分会话的对端端口，未知时为 `None`。
     * @return 尚待握手的客户端引擎。
     * @throws TlsException 提供方拒绝配置或无法创建引擎。
     */
    func createClientEngine(context: TlsClientContext, reference: TlsReferenceIdentity,
        serverName!: ?String, peerPort!: ?UInt16): TlsEngine
    /**
     * 使用固定身份创建服务端引擎。
     *
     * @param context 服务端身份、客户端认证和协议配置。
     * @return 由调用方驱动和关闭的引擎。
     * @throws TlsException 提供方拒绝配置或无法创建引擎。
     */
    func createServerEngine(context: TlsServerContext): TlsEngine
    /**
     * 将安全随机字节写满数组。即使数组为空也要检查实例是否可用。
     *
     * @param output 调用方提供的可写数组。
     */
    func fillSecureRandom(output: Array<Byte>): Unit

    /**
     * 新分配数组并填充安全随机字节。请求 0 字节仍检查提供方生命周期。
     *
     * @param size 请求的字节数，允许 0。
     * @return 调用方拥有的等长随机字节数组。
     * @throws IllegalArgumentException 请求字节数为负。
     */
    func randomBytes(size: Int64): Array<Byte> {
        if (size < 0) { throw IllegalArgumentException("Negative random byte count") }
        let output = Array<Byte>(size, repeat: 0u8)
        fillSecureRandom(output)
        output
    }
    /**
     * 结束提供方实例的使用。调用方仍须负责其创建的引擎的生命周期。
     */
    func close(): Unit
}

/**
 * 可选的 SNI 路由工厂。初始引擎没有默认身份或默认信任根。
 */
public interface TlsRoutedServerProvider {
    /**
     * 创建由 ClientHello 决定上下文的服务端引擎。
     *
     * @param selector 可选服务名及对应上下文的固定路由表。
     * @return 由调用方驱动和关闭的路由引擎。
     * @throws TlsException 提供方无法配置路由引擎。
     */
    func createRoutedServerEngine(selector: TlsServerContextSelector): TlsEngine
}

/**
 * 提供客户端离线预检，复用实际配置检查，不解析、拨号、握手、调用外部私钥服务或读写会话票据。
 */
public interface TlsClientContextPreflight {
    /**
     * 同步验证候选配置。无论成功或抛错，退出前释放所有临时引擎并归还凭据借用。
     *
     * @param context 仅在预检期间借用的客户端上下文。
     * @throws TlsException 提供方拒绝候选配置。
     */
    func validateClientContext(context: TlsClientContext): Unit
}

/**
 * 提供服务端离线预检，复用原生配置检查，不握手、不调用私钥服务，也不改变票据密钥年龄或缓存。
 */
public interface TlsServerContextPreflight {
    /**
     * 校验服务端配置而不将其发布到运行中的提供方。
     *
     * @param context 待验证的候选服务端上下文。
     * @throws TlsException 提供方拒绝候选配置。
     */
    func validateServerContext(context: TlsServerContext): Unit
}

/**
 * 在建立传输之前检查外部密钥与叶证书的公开材料是否一致，不证明私钥持有权或证书可信性。
 */
public interface TlsExternalIdentityValidator {
    /**
     * 在构造本地身份时校验叶证书的公钥绑定。
     *
     * @param leaf 证书链首张证书。
     * @param key 待核对的外部公钥和服务绑定。
     * @throws TlsException 提供方无法确认公钥匹配。
     */
    func validateExternalIdentity(leaf: TlsCertificate, key: TlsExternalKey): Unit
}
