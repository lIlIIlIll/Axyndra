package oros.net

import oros.bytes.ByteView
import oros.io.StreamViews

/* Address forms adapted from Wirestack src/network_error.cj at
 * d496a242fec98cc3271f8f71b5a79a3aba60feea (Apache-2.0). Oros uses its
 * own read-only byte view and keeps an immutable copy of mutable inputs. */
/**
 * 区分 Linux Unix 域套接字的三种地址形态。
 */
public enum UnixEndpointKind {
    /**
     * 文件系统路径名，字节中不能含 NUL。
     */
    | Pathname
    /**
     * 抽象命名空间中的二进制名称，可包含 NUL。
     */
    | Abstract
    /**
     * 内核观察到的无名端点，不可用于主动绑定、拨号或发送。
     */
    | Unnamed
}

/**
 * 按形态和精确字节区分的 Linux Unix 域地址；构造不访问文件系统。
 */
public struct UnixEndpoint <: Equatable<UnixEndpoint> {
    private static let MaximumNameBytes: Int64 = 107
    /**
     * 地址所属的命名空间。
     *
     * @return 路径、抽象或未命名形态。
     */
    public let kind: UnixEndpointKind
    /**
     * 保留名称的原始拼写。
     *
     * @return 不含内核附加标识的只读字节，未命名时为空。
     */
    public let name: ByteView

    private init(kind: UnixEndpointKind, name: ByteView) {
        this.kind = kind
        this.name = name
    }

    /**
     * 保留原始 UTF-8 路径拼写。
     *
     * @param path 1 至 107 字节的路径，不含内核终止符。
     * @return 使用文件系统命名空间的端点。
     * @throws IllegalArgumentException 长度越界或路径含 NUL。
     */
    public static func pathname(path: String): UnixEndpoint {
        let name = ByteView(path)
        checkNamedSize(name.size)
        if (path.contains("\u{0}")) { throw IllegalArgumentException("Unix pathname cannot contain NUL") }
        UnixEndpoint(UnixEndpointKind.Pathname, name)
    }

    /**
     * 快照精确路径字节，不解码 UTF-8 或归一化路径。
     *
     * @param path 1 至 107 字节的路径，不含内核终止符。
     * @return 使用文件系统命名空间的端点。
     * @throws IllegalArgumentException 长度越界或路径含 NUL。
     */
    public static func pathname(path: ByteView): UnixEndpoint {
        checkNamedSize(path.size)
        for (index in 0..path.size) {
            if (path[index] == 0) { throw IllegalArgumentException("Unix pathname cannot contain NUL") }
        }
        UnixEndpoint(UnixEndpointKind.Pathname, ByteView(path.toArray()))
    }

    /**
     * 快照抽象名称，保留内嵌和尾随 NUL。
     *
     * @param name 1 至 107 个任意字节，不包含内核添加的起始命名空间标识。
     * @return 使用抽象命名空间的端点。
     * @throws IllegalArgumentException 名称为空或超过 107 字节。
     */
    public static func abstractName(name: ByteView): UnixEndpoint {
        checkNamedSize(name.size)
        UnixEndpoint(UnixEndpointKind.Abstract, ByteView(name.toArray()))
    }

    /**
     * 表示已观察到的无名地址，不可用作监听、绑定、连接或发送目标。
     *
     * @return 名称为空的 Unnamed 端点。
     */
    public static func unnamed(): UnixEndpoint { UnixEndpoint(UnixEndpointKind.Unnamed, ByteView.empty) }

    private static func checkNamedSize(size: Int64): Unit {
        if (size < 1 || size > MaximumNameBytes) {
            throw IllegalArgumentException("Unix address name must contain 1..107 bytes")
        }
    }

    /**
     * 按地址形态、名称长度和逐字节内容比较，不解析路径。
     *
     * @param other 参与比较的另一个端点。
     * @return 形态和精确名称字节均相同时为真。
     */
    public operator func ==(other: UnixEndpoint): Bool {
        let sameKind = match ((kind, other.kind)) {
            case (UnixEndpointKind.Pathname, UnixEndpointKind.Pathname) |
                 (UnixEndpointKind.Abstract, UnixEndpointKind.Abstract) |
                 (UnixEndpointKind.Unnamed, UnixEndpointKind.Unnamed) => true
            case _ => false
        }
        if (!sameKind || name.size != other.name.size) { return false }
        for (i in 0..name.size) {
            if (name[i] != other.name[i]) { return false }
        }
        true
    }
}

/**
 * Unix 域 连接交付时的两端地址和共享同一双向绑定的流视图。
 */
public struct UnixConnection {
    /**
     * 连接交付时记录的本地端点。
     *
     * @return 本地Unix 域 地址。
     */
    public let localAddress: UnixEndpoint
    /**
     * 连接交付时记录的对端。
     *
     * @return 远端Unix 域 地址。
     */
    public let remoteAddress: UnixEndpoint
    /**
     * 访问同一条已移交流。
     *
     * @return 共享关闭和退役状态的双向流视图。
     */
    public let views: StreamViews

    /**
     * 将端点记录和现有流组合成连接，不执行拨号。
     *
     * @param localAddress 交付时的本地地址。
     * @param remoteAddress 交付时的远端地址。
     * @param views 引用同一双向绑定的流视图。
     */

    public init(localAddress: UnixEndpoint, remoteAddress: UnixEndpoint, views: StreamViews) {
        this.localAddress = localAddress
        this.remoteAddress = remoteAddress
        this.views = views
    }
}
