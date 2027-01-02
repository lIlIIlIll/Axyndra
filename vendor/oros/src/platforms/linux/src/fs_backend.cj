/*
 * The `oros.fs` backend for the Linux leaf file provider.
 *
 * `oros.fs` itself never imports this package: selection is explicit, so a
 * consumer that only wants the pure surface never links a provider. This file
 * is the assembly point for the one qualified backend.
 */
package oros_linux

import oros.fs.{FileBackend, FileResource, OpenMode}
import oros.io.FileViews
import oros.path.Path

/**
 * 将 Linux 文件引擎接入 `oros.fs`，只提供已有文件的读写模式。
 */
public class LinuxFileBackend <: FileBackend {
    private let engine: LinuxEngine

    /**
     * 借用现有引擎，不接管其关闭责任。
     *
     * @param engine 在使用后端及所开文件期间保持运行的文件引擎。
     */
    public init(engine: LinuxEngine) {
        this.engine = engine
    }

    /**
     * 列出能按原语义执行的打开模式。
     *
     * @return 只含 `OpenMode.ReadWrite` 的新数组。
     */
    public prop supportedModes: Array<OpenMode> {
        get() { [OpenMode.ReadWrite] }
    }

    /**
     * 以读写模式打开已有文件，不创建、不截断。
     *
     * @param path 交给 Linux 引擎的文件路径。
     * @param mode 必须为 `OpenMode.ReadWrite`。
     * @return 保留给定路径的文件资源，由调用方关闭。
     * @throws IllegalArgumentException 模式不支持或路径包含 NUL。
     * @throws IOException 文件打开或绑定失败。
     */
    public func open(path: Path, mode: OpenMode): FileResource {
        /*
         * `openWith` already filtered the mode. This guard exists because
         * `open` is public: a caller reaching it directly must not get a
         * silently different open than the one it asked for.
         */
        let allowed = match (mode) {
            case ReadWrite => true
            case _ => false
        }
        if (!allowed) {
            throw IllegalArgumentException("The Linux file backend opens existing files read-write only")
        }
        let views: FileViews = engine.openExisting(path.toString())
        FileResource(views, path)
    }
}
