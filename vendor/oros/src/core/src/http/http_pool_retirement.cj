package oros.http

import oros.io.IOOptions
import std.deriving.Derive

/**
 * 控制旧代是否只停止新请求或同时撤销已有权限。
 */
@Derive[Equatable]
public enum HttpPoolRetirementMode {
    /**
     * 允许已授权的交换完成。
     */
    | Graceful
    /**
     * 停止旧代仍拥有的工作并撤销相关视图。
     */
    | SecurityReplacement
}

/**
 * 封闭连接池的物理退役证明，终止被拒仍占槽位，停止等待不接管清理。
 */
public class HttpPoolRetirement {
    private let checkRetired: () -> Bool
    private let waitRetired: (IOOptions) -> Unit

    init(isRetired: () -> Bool, awaitRetired: (IOOptions) -> Unit) {
        checkRetired = isRetired
        waitRetired = awaitRetired
    }

    /**
     * 读取原所有者是否已实际完成退役。
     * @return 原所有者是否已实际完成退役。
     */
    public prop isRetired: Bool { get() { checkRetired() } }

    /**
     * 使用原池时钟等待实际退役，不主动关闭资源。
     * @param options 本次 I/O 期限和取消选项，默认 IOOptions()。
     * @throws IllegalArgumentException 期限与时钟域不符。
     * @throws IOException 操作被停止、超时或传输失败。
     */
    public func awaitRetired(options!: IOOptions = IOOptions()): Unit { waitRetired(options) }
}
