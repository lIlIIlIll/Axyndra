package oros_linux.net

import oros.io.IOErrorKind
import oros.net.{NetworkErrorCode, NetworkIOException, NetworkPhase, UdpSocketOptionName, UdpSocketSetting}
import std.collection.ArrayList
import std.net.{IPAddress, IPSocketAddress}

func udpOptionNumber(name: UdpSocketOptionName): Int32 {
    match (name) {
        case UdpSocketOptionName.ReuseAddress => 1
        case UdpSocketOptionName.ReusePort => 2
        case UdpSocketOptionName.Ipv6Only => 3
        case UdpSocketOptionName.Broadcast => 4
        case UdpSocketOptionName.ReceiveBuffer => 5
        case UdpSocketOptionName.SendBuffer => 6
        case UdpSocketOptionName.MulticastTtl => 7
        case UdpSocketOptionName.MulticastHopLimit => 8
        case UdpSocketOptionName.MulticastLoopback => 9
        case UdpSocketOptionName.MulticastInterface => 10
    }
}

func prepareUdpSettings(settings: Array<UdpSocketSetting>, ipv6: Bool): Array<(Int32, Int32)> {
    if (settings.size > 7) { throw IllegalArgumentException("Too many distinct UDP settings") }
    let encoded = Array<(Int32, Int32)>(settings.size, { i => encodeUdpSetting(settings[i], ipv6) })
    for (index in 0..encoded.size) {
        let (name, _) = encoded[index]
        for (earlier in 0..index) {
            let (priorName, _) = encoded[earlier]
            if (name == priorName) { throw IllegalArgumentException("Duplicate UDP setting") }
        }
    }
    encoded
}

private func encodeUdpSetting(setting: UdpSocketSetting, ipv6: Bool): (Int32, Int32) {
    let (name, value) = match (setting) {
        case UdpSocketSetting.Broadcast(on) =>
            if (ipv6) { udpFamilyUnsupported() }
            (UdpSocketOptionName.Broadcast, if (on) { 1i32 } else { 0i32 })
        case UdpSocketSetting.ReceiveBuffer(bytes) => (UdpSocketOptionName.ReceiveBuffer, udpBufferBytes(bytes))
        case UdpSocketSetting.SendBuffer(bytes) => (UdpSocketOptionName.SendBuffer, udpBufferBytes(bytes))
        case UdpSocketSetting.MulticastTtl(ttl) =>
            if (ipv6) { udpFamilyUnsupported() }
            (UdpSocketOptionName.MulticastTtl, Int32(ttl))
        case UdpSocketSetting.MulticastHopLimit(hops) =>
            if (!ipv6) { udpFamilyUnsupported() }
            (UdpSocketOptionName.MulticastHopLimit, Int32(hops))
        case UdpSocketSetting.MulticastLoopback(on) =>
            (UdpSocketOptionName.MulticastLoopback, if (on) { 1i32 } else { 0i32 })
        case UdpSocketSetting.MulticastInterface(interfaceIndex) =>
            (UdpSocketOptionName.MulticastInterface, udpInterfaceIndex(interfaceIndex))
    }
    (udpOptionNumber(name), value)
}

private func udpBufferBytes(bytes: Int64): Int32 {
    if (bytes < 1 || bytes > Int64(Int32.Max)) {
        throw IllegalArgumentException("UDP buffer size must fit a positive Int32")
    }
    Int32(bytes)
}

private func udpInterfaceIndex(index: UInt32): Int32 {
    if (index > UInt32(Int32.Max)) { throw IllegalArgumentException("UDP interface index must fit a nonnegative Int32") }
    Int32(index)
}

private func udpFamilyUnsupported(): Nothing {
    throw NetworkIOException(NetworkPhase.DatagramSend, NetworkErrorCode.Unsupported, IOErrorKind.Other, 0)
}

class UdpMembership {
    let address: IPSocketAddress
    let parts: NetAddressParts
    let index: Int32

    init(group: IPAddress, interfaceIndex: UInt32, ipv6: Bool) {
        index = udpInterfaceIndex(interfaceIndex)
        address = IPSocketAddress(group, 0)
        if (address.isIPv6() != ipv6) { udpFamilyUnsupported() }
        parts = splitNetAddress(address)
        let first = parts.octets[0]
        if (parts.scope != 0 || (ipv6 && first != 0xffu8) || (!ipv6 && (first & 0xf0u8) != 0xe0u8)) {
            throw IllegalArgumentException("UDP multicast group must be a multicast address without a zone")
        }
    }
}

/** Only the socket's exclusive control lane can mutate this membership table. */
class UdpMemberships {
    private let entries = ArrayList<UdpMembership>()

    func apply(request: UdpMembership, join: Bool, mutate: () -> Unit): Unit {
        let found = lookup(request, join)
        if (!join) {
            if (found < 0) { invalidMembership() }
            mutate()
            entries.remove(at: found)
            return
        }
        if (found >= 0) { invalidMembership() }
        if (entries.size == 16) {
            throw NetworkIOException(NetworkPhase.DatagramSend, NetworkErrorCode.ResourceExhausted, IOErrorKind.Busy, 0)
        }
        entries.add(request)
        try { mutate() }
        catch (failure: Exception) { entries.remove(at: entries.size - 1); throw failure }
        catch (failure: Error) { entries.remove(at: entries.size - 1); throw failure }
    }

    private func lookup(request: UdpMembership, join: Bool): Int64 {
        for (i in 0..entries.size) {
            let known = entries[i]
            if (known.address != request.address) { continue }
            if (known.index == request.index) { return i }
            // Linux can drop the first same-group membership when the interface is zero.
            if (join && (known.index == 0 || request.index == 0)) { invalidMembership() }
        }
        -1
    }

    private func invalidMembership(): Nothing {
        throw NetworkIOException(NetworkPhase.DatagramSend, NetworkErrorCode.InvalidState, IOErrorKind.Other, 0)
    }
}
