/*
 * The combined Linux entry point (R2).
 *
 * A real file driver and a real stream driver share one `ProviderEngine`, so
 * they draw on the same ordinary credit, byte budget and binding count. Each
 * keeps its own native executor: the file lane's bounded worker pool and the
 * stream lane's poll thread are not merged, and neither is replaced by a
 * stand-in.
 *
 * Shutdown is two-phase on purpose. `ProviderEngine.shutdown` returns when the
 * host has retired its bindings; it says nothing about either native side, so
 * this entry then waits for both to confirm their own join and consumes their
 * final references before reporting the combined engine stopped.
 */
package oros_linux

import oros.io.{CapabilitySet, EngineLimits, FileViews, ProviderEngine, StreamViews}
import oros.time.{Clock, SystemClock}
import std.sync.Monitor

/* Prepared with the owner, never allocated by the dispatcher on a fault. */
class LinuxTeardown {
    private let gate = Monitor()
    private var requested = false
    private var end: Option<Future<Unit>> = None

    func start(retire: () -> Unit): Unit {
        end = Some(spawn {
            synchronized(gate) {
                while (!requested) { gate.wait() }
            }
            retire()
        })
    }

    func request(): Bool {
        synchronized(gate) {
            if (requested) { return false }
            requested = true
            gate.notifyAll()
            true
        }
    }

    func awaitExit(): Unit { end.getOrThrow().get() }
}

/**
 * 让文件和流共用一个宿主的绑定数、完成槽和字节预算。文件工作线程与流轮询线程仍独立运行。
 */
public class LinuxCombined {
    private let gate = Monitor()
    private let host: ProviderEngine
    private var fileDriver: Option<LinuxEngine> = None
    private var streamDriver: Option<LinuxStreamEngine> = None
    private let teardown = LinuxTeardown()
    private var stopped = false

    /**
     * 同时启动文件和流驱动；启动中途失败时回收已经启动的驱动。
     *
     * @param limits 资源预算，最多 4 个绑定、8 个普通完成槽。
     * @param maxPayloadBytes 每次文件数据请求的有效载荷上限，单位为字节，须为正数。
     * @param nativeBytes 单次文件请求的原生字节预算，至少比载荷上限多 1024 字节。
     * @param clock 截止时间使用的时钟，默认 `SystemClock()`。
     * @throws IllegalArgumentException 绑定数、完成数或字节预算超出支持范围。
     * @throws IllegalStateException 原生引擎无法启动。
     */
    public init(limits: EngineLimits, maxPayloadBytes: Int64, nativeBytes: Int64, clock!: Clock = SystemClock()) {
        this(limits, maxPayloadBytes, nativeBytes, clock, Option<Instrumentation>.None)
    }

    /*
     * The instrument is supplied by the qualification source only. It is a
     * package-internal parameter, so an ordinary consumer cannot name it and
     * cannot reach the fault controls even though both drivers stay identical.
     */
    init(limits: EngineLimits, maxPayloadBytes: Int64, nativeBytes: Int64, clock: Clock,
        probe: Option<Instrumentation>) {
        let host = ProviderEngine(limits, clock)
        this.host = host
        let files = LinuxEngine(limits, maxPayloadBytes, nativeBytes, clock, probe, host, Some(teardown))
        if (ObserveLinuxExit) { noteFileDriverReady(files) }
        this.fileDriver = Some(files)
        try {
            this.streamDriver = Some(LinuxStreamEngine(host, clock, limits, probe, Some(teardown)))
            teardown.start({ => retireDrivers() })
        } catch (e: Exception) {
            try { rollbackDrivers(files) } finally { throw e }
        } catch (e: Error) {
            try { rollbackDrivers(files) } finally { throw e }
        }
    }

    private func rollbackDrivers(files: LinuxEngine): Unit {
        try {
            if (let Some(streams) <- streamDriver) { streams.stopDriver() }
        } finally {
            try { files.stopDriver() }
            finally { host.shutdown() }
        }
    }

    /**
     * 查看两个驱动共用的宿主，便于读取整体资源指标。完整关闭请调用组合引擎的 `shutdown()`。
     *
     * @return 由组合引擎持有的宿主。
     */
    public prop provider: ProviderEngine { get() { host } }
    /**
     * 确定操作截止时间所属的时钟域。
     *
     * @return 创建引擎时选定的时钟。
     */
    public prop clock: Clock { get() { streamDriver.getOrThrow().clock } }

    /**
     * 以读写方式打开已有文件，初始位置为零，不创建也不截断。
     *
     * @param path 不含 NUL 的文件路径。
     * @return 共享同一绑定和文件位置的视图，由调用方负责关闭。
     * @throws IllegalArgumentException 路径含 NUL。
     * @throws IOException 打开失败或引擎无法接纳绑定。
     */
    public func openFile(path: String): FileViews {
        if (let Some(driver) <- synchronized(gate) { fileDriver }) {
            return driver.openExisting(path)
        }
        throw IllegalStateException("The file driver is not available")
    }

    /**
     * 打开可信配置目录，供后续相对目录描述符读取文件；配置阶段会同步访问文件系统。
     *
     * @param path 非空、无 NUL 的目录路径，最多 4096 字节；相对路径以调用时的工作目录为基准。
     * @return 由调用方关闭的目录根，占用一个绑定。
     * @throws IllegalArgumentException 引擎配置的绑定数少于 3。
     * @throws IOException 路径无效、打开失败或无法接纳目录绑定。
     */
    public func openDirectory(path: String): LinuxDirectory {
        if (let Some(driver) <- synchronized(gate) { fileDriver }) {
            return driver.openDirectory(path)
        }
        throw IllegalStateException("The file driver is not available")
    }

    /**
     * 接管流端点，不提供 TCP 专用选项。仅成功时转移所有权，失败时描述符仍由调用方负责。
     *
     * @param fd 独占且无别名的已连接 TCP 套接字或系统管道端；TCP 的 linger 须关闭或为零。
     * @param capabilities 与端点方向相符的能力和字节限额；双工时两个方向平分原生预算。
     * @return 共享绑定的流视图。接管会设置非阻塞模式，成功后只通过视图操作和关闭。
     * @throws IllegalArgumentException 描述符不适用或单方向预算不足以容纳请求头及载荷。
     * @throws IOException 原生端点准备或绑定失败。
     */
    public func adoptStream(fd: Int32, capabilities: CapabilitySet): StreamViews {
        if (let Some(driver) <- synchronized(gate) { streamDriver }) {
            return driver.adopt(fd, capabilities)
        }
        throw IllegalStateException("The stream driver is not available")
    }

    /**
     * 验证并接管已连接的 IPv4 或 IPv6 TCP 套接字，支持 TCP 选项和关闭读方向。仅成功时转移所有权。
     *
     * @param fd 由调用方独占且没有别名的描述符，linger 须关闭或为零。
     * @param capabilities 与端点方向相符的能力和字节限额；双工时两个方向平分原生预算。
     * @return 共享绑定的流视图。接管会设置非阻塞模式，成功后只通过视图操作和关闭。
     * @throws IllegalArgumentException 描述符不适用或单方向预算不足以容纳请求头及载荷。
     * @throws IOException 原生端点准备或绑定失败。
     */
    public func adoptTcp(fd: Int32, capabilities: CapabilitySet): StreamViews {
        if (let Some(driver) <- synchronized(gate) { streamDriver }) {
            return driver.adoptTcp(fd, capabilities)
        }
        throw IllegalStateException("The stream driver is not available")
    }

    /**
     * 停止接纳，先退役共享绑定，再等待文件和流驱动退出。并发调用等待同一次关闭。
     *
     * @throws IllegalStateException 在文件完成分发线程上等待自身退出，或原生线程未能确认退出。
     */
    public func shutdown(): Unit {
        if (let Some(files) <- synchronized(gate) { fileDriver }) { files.requireOutsideFileDispatcher() }
        host.stopAdmission()
        if (!teardown.request() && ObserveLinuxExit && !isStopped) { noteCombinedShutdownFollower() }
        teardown.awaitExit()
    }

    private func retireDrivers(): Unit {
        /* The host retires bindings first; native sides are joined after it. */
        host.shutdown()
        let files = fileDriver.getOrThrow()
        try { files.stopDriver() }
        catch (failure: Exception) {
            try { finishRetiringDrivers(files) } finally { throw failure }
        } catch (failure: Error) {
            try { finishRetiringDrivers(files) } finally { throw failure }
        }
        finishRetiringDrivers(files)
    }

    private func finishRetiringDrivers(files: LinuxEngine): Unit {
        streamDriver.getOrThrow().stopDriver()
        if (!files.nativeFreed()) { return }
        synchronized(gate) {
            stopped = true
            gate.notifyAll()
        }
        if (ObserveLinuxExit) { noteCombinedStopped() }
    }

    /**
     * 判断两个原生驱动是否都已确认退出。
     *
     * @return 两个驱动都已停止时为 `true`；仅停止接纳时仍为 `false`。
     */
    public prop isStopped: Bool { get() { synchronized(gate) { stopped } } }
}
