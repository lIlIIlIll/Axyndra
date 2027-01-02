package oros_linux

import std.net.TcpSocket

func connectLinuxWake(port: Int32, tokenByte: (Int32) -> Byte, probe: Option<Instrumentation>): TcpSocket {
    let link = TcpSocket("127.0.0.1", UInt16(port))
    var authenticated = false
    try {
        link.connect(timeout: Duration.second * 5)
        let token = Array<Byte>(16, { index => tokenByte(Int32(index)) })
        if (let Some(p) <- probe) {
            if (p.invalidAuthentication) { token[0] = token[0] ^ 1 }
        }
        link.write(token)
        let acknowledgement = Array<Byte>(1, repeat: 0)
        if (link.read(acknowledgement) != 1 || acknowledgement[0] != 0x41) {
            throw IllegalStateException("Notification authentication failed")
        }
        authenticated = true
        link
    } finally {
        if (!authenticated) { link.close() }
    }
}