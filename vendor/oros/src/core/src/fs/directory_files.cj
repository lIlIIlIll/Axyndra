package oros.fs

import oros.bytes.ByteView
import oros.io.IOOptions

/**
 * 通过已信任的父目录读取单个有界普通文件，不遍历路径。
 */
public interface FileSnapshotSource {
    /**
     * 在受管作用域内按打开时的长度读取，不追加后来增长的内容，不保证读取期间版本一致。
     *
     * @param name 单个子名，1 至 4096 字节，不得为点或双点，也不得含斜杠、反斜杠、控制字节或 DEL。
     * @param maxBytes 允许读取的最大字节数，含端点。
     * @param options 本次操作的取消及截止条件。
     * @return 按打开长度读取的独立字节数组。
     * @throws IllegalArgumentException 子名非法、上限为负或截止时钟域不匹配。
     * @throws IllegalStateException 未在受管任务作用域中调用。
     * @throws IOException 文件不可用、超限、停止或读写资源失败，提前结束为 UnexpectedEof。
     */
    func readFileBytes(name: String, maxBytes: Int64, options!: IOOptions): Array<Byte>
}

/**
 * 指定同目录发布时能否覆盖现有目标。
 */
public enum FilePublishMode {
    /**
     * 仅在目标不存在时创建，已有目标导致发布失败。
     */
    | CreateOnly
    /**
     * 允许创建目标或替换现有普通文件。
     */
    | Replace
}

/**
 * 将完整字节视图作为单个普通文件在可信父目录中原子发布，不承诺掉电持久性。
 */
public interface AtomicFilePublisher {
    /**
     * 在受管作用域中写满并关闭同目录暂存文件，经复查后发布。提交前失败保留原目标，已接受字节数只反映暂存进度，改名成功不可逆。
     *
     * @param name 单个子名，1 至 4096 字节，不得为点或双点，也不得含斜杠、反斜杠、控制字节或 DEL。
     * @param source 调用完成前须保持稳定的借用内容。
     * @param mode 仅新建或允许替换普通文件。
     * @param beforePublish 关闭暂存文件后的同步复查，抛错时撤销发布并传播原失败。
     * @param options 本次操作的取消及截止条件。
     * @throws IllegalArgumentException 子名非法或截止时钟域不匹配。
     * @throws IllegalStateException 未在受管任务作用域中调用。
     * @throws IOException 暂存、停止检查或发布失败。
     * @throws Exception 复查回调抛出异常。
     * @throws Error 复查回调抛出错误。
     */
    func writeAtomically(name: String, source: ByteView, mode: FilePublishMode,
        beforePublish: () -> Unit, options!: IOOptions): Unit
}
