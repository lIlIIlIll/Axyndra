package oros_awslc.websocket

import oros.http.{WebSocketCrypto, WebSocketErrorCode, WebSocketException}

foreign {
    func oros_tls_websocket_random(output: CPointer<UInt8>, size: UInt64): Int32
    func oros_tls_websocket_sha1_base64(input: CPointer<UInt8>, size: UInt64, output: CPointer<UInt8>,
        capacity: UInt64, outSize: CPointer<UInt64>): Int32
}

/**
 * 通过与 TLS 相同的 AWS-LC 静态提供方显式接入 RFC 6455 所需的随机字节和握手计算。
 * SHA-1 仅用于握手的 Accept 变换，不用于证书验证。
 */
public class AwsLcWebSocketCrypto <: WebSocketCrypto {
    /**
     * 为 WebSocket 生成指定数量的随机字节。
     * @param size 所需字节数；零表示不调用原生随机源。
     * @return 长度为 `size` 的独立数组。
     * @throws IllegalArgumentException 请求数量为负。
     * @throws WebSocketException 原生随机源失败，错误码为 `CryptoFailure`。
     */
    public func randomBytes(size: Int64): Array<Byte> {
        if (size < 0) { throw IllegalArgumentException("Negative random byte count") }
        if (size == 0) { return Array<Byte>() }
        let bytes = Array<Byte>(size, repeat: 0)
        let status = unsafe {
            let pin = acquireArrayRawData(bytes)
            try { oros_tls_websocket_random(pin.pointer, UInt64(size)) } finally { releaseArrayRawData(pin) }
        }
        if (status != 0) { throw WebSocketException(WebSocketErrorCode.CryptoFailure, "AWS-LC WebSocket randomness unavailable") }
        bytes
    }

    /**
     * 计算输入的 SHA-1 摘要并编码为 Base64，不自动拼接 WebSocket GUID。
     * @param input 已由调用方拼好的握手输入字节。
     * @return 用于 Accept 字段的 28 个 ASCII 字符，不含终止零字节。
     * @throws WebSocketException 原生计算失败、输出长度或终止符不符，错误码为 `CryptoFailure`。
     */
    public func sha1Base64(input: Array<Byte>): String {
        let output = Array<Byte>(29, repeat: 0xff) // 28 ASCII bytes plus the ABI's NUL
        let length = Array<UInt64>(1, repeat: 0)
        let status = unsafe {
            let src = acquireArrayRawData(input)
            try {
                let dst = acquireArrayRawData(output)
                try {
                    let n = acquireArrayRawData(length)
                    try { oros_tls_websocket_sha1_base64(src.pointer, UInt64(input.size), dst.pointer, UInt64(output.size), n.pointer) }
                    finally { releaseArrayRawData(n) }
                } finally { releaseArrayRawData(dst) }
            } finally { releaseArrayRawData(src) }
        }
        if (status != 0 || length[0] != 28 || output[28] != 0) {
            throw WebSocketException(WebSocketErrorCode.CryptoFailure, "AWS-LC WebSocket Accept calculation failed")
        }
        String.fromUtf8(output[..28])
    }
}
