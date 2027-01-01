/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros.json

import std.sync.*

/**
 * 定义第一方加速包的 V1 激活协议。
 *
 * 运行时先读取标识、协议和 ABI，再协调初始化与首次普通调用。应用通过 JsonNativeAccel.initialize() 配置。
 *
 * @group 30-first-party-internal 第一方内部接口
 */
public interface JsonAccelerationProviderV1 {
    /**
     * 提供用于冻结和重复初始化比较的 provider 标识。
     *
     * 运行时要求非空；冻结后以该字符串判断是否为同一 provider。
     *
     * @group 30-first-party-internal 第一方内部接口
     * @return 非空且可稳定标识该 provider 的字符串。
     */
    func identity(): String
    /**
     * 提供加速激活协议版本。
     *
     * @group 30-first-party-internal 第一方内部接口
     * @return 该 provider 使用的协议编号；当前运行时要求 1。
     */
    func protocolVersion(): Int64
    /**
     * 提供原生接口 ABI 版本。
     *
     * @group 30-first-party-internal 第一方内部接口
     * @return 该 provider 使用的 ABI 编号；当前运行时要求 1。
     */
    func abiVersion(): Int64
    /**
     * 验证并激活 provider 依赖的实现。
     *
     * 运行时标记为初始化中后调用，执行时不持有运行时互斥锁。失败应抛出异常，运行时撤销本次初始化状态；回调不得递归初始化 provider 或使用普通 Json 入口。
     *
     * @group 30-first-party-internal 第一方内部接口
     */
    func activate(): Unit
}

/**
 * 为加速 provider 提供完整的 V1 原生原语集合。
 *
 * 运行时在激活成功后统一安装，避免部分安装。供第一方包集成。
 *
 * @group 30-first-party-internal 第一方内部接口
 */
public interface JsonNativePrimitivesProviderV1 <: JsonAccelerationProviderV1 {
    /**
     * 取得待安装的 V1 原生原语集合。
     *
     * 在初始化取得执行权、activate 调用前取得；实际安装发生在 activate 成功后。
     *
     * @group 30-first-party-internal 第一方内部接口
     * @return 同时实现扫描、数字解析和写出原语的集合。
     */
    func primitives(): JsonNativeAccelerationPrimitivesV1
}

private const JSON_ACCEL_PROTOCOL_V1: Int64 = 1
private const JSON_ACCEL_ABI_V1: Int64 = 1
private const JSON_RUNTIME_UNCONFIGURED: Int64 = 0
private const JSON_RUNTIME_INITIALIZING: Int64 = 1
private const JSON_RUNTIME_PURE_FROZEN: Int64 = 2
private const JSON_RUNTIME_NATIVE_FROZEN: Int64 = 3

private let jsonRuntimeMutex = Mutex()
private let jsonRuntimeChanged = synchronized(jsonRuntimeMutex) {
    jsonRuntimeMutex.condition()
}
// Ordinary calls are overwhelmingly made after the process engine is frozen.
// Publish that terminal state atomically so the hot path never enters Mutex.
private let jsonRuntimeFrozen = AtomicInt64(0)
// Package-visible test seam. The production path also updates the counter, so
// product-only builds do not acquire an unused test-helper declaration.
let jsonRuntimeSlowFreezeEntriesForTest = AtomicInt64(0)
private var jsonRuntimeState: Int64 = JSON_RUNTIME_UNCONFIGURED
private var jsonRuntimeProviderIdentity: String = ""
private var jsonRuntimeInitializationOwner: Int64 = 0

/**
 * Freezes the portable engine on the first ordinary Json call.
 */
func freezeJsonRuntime(): Unit {
    if (jsonRuntimeFrozen.load() != 0) { return }
    jsonRuntimeSlowFreezeEntriesForTest.fetchAdd(1)
    synchronized(jsonRuntimeMutex) {
        while (jsonRuntimeState == JSON_RUNTIME_INITIALIZING) {
            if (jsonRuntimeInitializationOwner == Thread.currentThread.id) {
                throw JsonException(
                    "Json cannot be used recursively while acceleration is initializing",
                    code: "acceleration_reentrant_use")
            }
            jsonRuntimeChanged.wait()
        }
        if (jsonRuntimeState == JSON_RUNTIME_UNCONFIGURED) {
            jsonRuntimeState = JSON_RUNTIME_PURE_FROZEN
            jsonRuntimeFrozen.store(1)
        }
    }
}

/**
 * 校验 provider 并冻结进程级加速状态。
 *
 * 元数据和 activate 在锁外执行；初始化与首次普通调用由同一状态机协调。成功后不能更换 provider；同一 identity 重复调用在元数据校验后返回。取得原语或激活失败时回到未配置状态。
 *
 * @group 30-first-party-internal 第一方内部接口
 * @param provider 实现 V1 协议的第一方加速 provider。
 * @throws JsonException 标识为空、协议或 ABI 不符、Pure 已冻结、provider 冲突、递归初始化，或激活抛出 JsonException；其他激活异常包装为 acceleration_initialization_failed。
 * @throws Exception provider 元数据或 primitives 回调抛出的异常原样传播。
 */
public func initializeJsonAccelerationV1(provider: JsonAccelerationProviderV1): Unit {
    // Provider methods are callbacks into another package. Resolve metadata
    // before taking the runtime lock and run activation without holding it.
    let identity = provider.identity()
    let protocol = provider.protocolVersion()
    let abi = provider.abiVersion()
    if (identity.isEmpty()) {
        throw JsonException("Acceleration provider identity must not be empty",
            code: "acceleration_provider_identity_invalid")
    }
    if (protocol != JSON_ACCEL_PROTOCOL_V1) {
        throw JsonException(
            "Acceleration protocol mismatch: expected 1, got ${protocol}",
            code: "acceleration_protocol_mismatch")
    }
    if (abi != JSON_ACCEL_ABI_V1) {
        throw JsonException(
            "Acceleration ABI mismatch: expected 1, got ${abi}",
            code: "acceleration_abi_mismatch")
    }

    synchronized(jsonRuntimeMutex) {
        while (jsonRuntimeState == JSON_RUNTIME_INITIALIZING) {
            if (jsonRuntimeInitializationOwner == Thread.currentThread.id) {
                throw JsonException(
                    "Acceleration initialization cannot recursively initialize a provider",
                    code: "acceleration_reentrant_initialization")
            }
            jsonRuntimeChanged.wait()
        }
        if (jsonRuntimeState == JSON_RUNTIME_PURE_FROZEN) {
            throw JsonException(
                "Json is already frozen in portable mode; initialize acceleration before the first Json call",
                code: "acceleration_initialized_too_late")
        }
        if (jsonRuntimeState == JSON_RUNTIME_NATIVE_FROZEN) {
            if (jsonRuntimeProviderIdentity != identity) {
                throw JsonException(
                    "A different JSON acceleration provider is already active",
                    code: "acceleration_provider_conflict")
            }
            return
        }
        jsonRuntimeState = JSON_RUNTIME_INITIALIZING
        jsonRuntimeInitializationOwner = Thread.currentThread.id
    }

    var published = false
    try {
        let primitives = match (provider) {
            case nativeProvider: JsonNativePrimitivesProviderV1 => Some(nativeProvider.primitives())
            case _ => None<JsonNativeAccelerationPrimitivesV1>
        }
        try {
            provider.activate()
        } catch (error: JsonException) {
            throw error
        } catch (error: Exception) {
            throw JsonException(
                "JSON acceleration initialization failed: ${error.message}",
                code: "acceleration_initialization_failed")
        }

        synchronized(jsonRuntimeMutex) {
            // Readers observe either Pure or the complete, activated bundle.
            if (let Some(bundle) <- primitives) { installJsonNativePrimitivesLocked(bundle) }
            jsonRuntimeProviderIdentity = identity
            jsonRuntimeInitializationOwner = 0
            jsonRuntimeState = JSON_RUNTIME_NATIVE_FROZEN
            jsonRuntimeFrozen.store(1)
            published = true
            jsonRuntimeChanged.notifyAll()
        }
    } finally {
        if (!published) { rollbackJsonAccelerationInitialization() }
    }
}

private func rollbackJsonAccelerationInitialization(): Unit {
    synchronized(jsonRuntimeMutex) {
        jsonRuntimeProviderIdentity = ""
        jsonRuntimeInitializationOwner = 0
        jsonRuntimeState = JSON_RUNTIME_UNCONFIGURED
        jsonRuntimeChanged.notifyAll()
    }
}

/**
 * 取得当前运行时的生成代码协议编号。
 *
 * 供生成代码拒绝协议不匹配的运行时。
 *
 * @group 20-generated-spi 生成代码 SPI
 * @return 当前协议编号 1。
 */
public func jsonGeneratedProtocolVersion(): Int64 { 1 }
