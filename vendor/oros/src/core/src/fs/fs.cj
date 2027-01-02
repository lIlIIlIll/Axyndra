/*
 * The filesystem surface for Oros.
 *
 * This package deliberately does not mirror `std.fs`. Directory creation and
 * enumeration, `FileInfo`, canonical paths, temporary resources and symbolic
 * links stay with `std.fs`, which already defines them. What `std.fs` cannot
 * express is the Oros I/O contract: exact progress, the Async/Direct pair, and
 * the scope/stop/retirement accounting. `oros.fs` is only that bridge.
 *
 * Design: docs/oros/fs.md
 */
package oros.fs

import oros.io.{FileViews, IOErrorKind, IOException}
import oros.path.Path

/**
 * 指定文件访问、创建和初始位置策略；各后端只实现其声明支持的模式。
 */
public enum OpenMode {
    /**
     * 请求只读打开，不允许写入。
     */
    | ReadOnly
    /**
     * 请求读写打开已有文件，Linux 文件后端支持此模式。
     */
    | ReadWrite
    /**
     * 请求创建文件，不要求独占新建。
     */
    | Create
    /**
     * 请求独占创建新文件，已有目标不能按普通读写模式打开。
     */
    | CreateNew
    /**
     * 请求从文件末尾追加写入，不提供额外缓冲或排队。
     */
    | Append
    /**
     * 请求打开时截断文件内容。
     */
    | Truncate
}

/**
 * 一次打开得到的文件视图和原路径。通过 views.async.close() 或 views.direct.close() 关闭，两者指向同一个资源。
 */
public struct FileResource {
    /**
     * 提供同一文件的异步和直接访问入口。
     *
     * @return 共享资源和关闭状态的两种视图。
     */
    public let views: FileViews
    /**
     * 保留调用方请求打开的路径拼写。
     *
     * @return 打开时的原路径，不代表规范化结果。
     */
    public let path: Path

    /**
     * 关联已有文件视图和路径，不再次打开文件。
     *
     * @param views 共享同一文件资源的视图对。
     * @param path 调用方请求的文件路径。
     */
    public init(views: FileViews, path: Path) {
        this.views = views
        this.path = path
    }
}

/**
 * 显式声明打开能力并创建文件视图的后端，导入包不会自动选择实现。
 */
public interface FileBackend {
    /**
     * 声明可完整履行的打开模式，供 openWith 预先检查。
     *
     * @return 此后端支持的模式列表。
     */
    prop supportedModes: Array<OpenMode>

    /**
     * 按指定模式打开文件，不得静默降级。
     *
     * @param path 要交给后端的文件路径。
     * @param mode 后端已声明支持的访问策略。
     * @return 由调用者通过其中一个视图关闭的文件资源。
     * @throws IOException 后端打开文件失败。
     */
    func open(path: Path, mode: OpenMode): FileResource
}

/*
 * True when `mode` appears in `supportedModes` by discriminant.
 *
 * `OpenMode` is an enum, so `==` does not exist on it and values cannot be
 * compared by `equals` without an implementation; matching is the only exact
 * comparison the language offers.
 */
func supports(modes: Array<OpenMode>, mode: OpenMode): Bool {
    for (candidate in modes) {
        let same = match ((candidate, mode)) {
            case (ReadOnly, ReadOnly) => true
            case (ReadWrite, ReadWrite) => true
            case (Create, Create) => true
            case (CreateNew, CreateNew) => true
            case (Append, Append) => true
            case (Truncate, Truncate) => true
            case _ => false
        }
        if (same) { return true }
    }
    false
}

/**
 * 先检查后端选择与支持模式，再调用打开操作，不自动寻找替代后端。
 *
 * @param backend 显式选定的后端，None 表示未选择。
 * @param path 要打开的文件路径。
 * @param mode 必须由所选后端支持的模式。
 * @return 由调用者通过其中一个视图关闭的文件资源。
 * @throws IOException 未选择后端时类别为 Other，或底层打开失败。
 * @throws IllegalArgumentException 所选后端未声明支持该模式，尚未调用打开操作。
 */
public func openWith(backend: Option<FileBackend>, path: Path, mode: OpenMode): FileResource {
    let selected = match (backend) {
        case Some(found) => found
        case None =>
            /*
             * Reported as a missing backend, not as a missing file: conflating
             * the two would make a packaging mistake look like a data problem.
             */
            throw IOException(IOErrorKind.Other, "No file backend is selected")
    }
    /*
     * Checked here, before `open`, so that "refused before the resource was
     * touched" is a property of this package rather than a backend's promise.
     */
    if (!supports(selected.supportedModes, mode)) {
        throw IllegalArgumentException("The selected backend does not support this open mode")
    }
    selected.open(path, mode)
}
