import Darwin
import Foundation

struct IPv4Interface {
    let name: String
    let address: String
    let netmask: String
    let broadcast: String
}

enum UDPSocketError: LocalizedError {
    case socket(String)
    case bind(String)
    case invalidAddress(String)

    var errorDescription: String? {
        switch self {
        case .socket(let message), .bind(let message), .invalidAddress(let message):
            return message
        }
    }
}

private func errnoMessage(_ operation: String) -> String {
    let code = errno
    return "\(operation): \(String(cString: strerror(code))) (\(code))"
}

private func makeSockaddr(address: String, port: UInt16) throws -> sockaddr_in {
    var result = sockaddr_in()
    result.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    result.sin_family = sa_family_t(AF_INET)
    result.sin_port = port.bigEndian
    let converted = address.withCString { inet_pton(AF_INET, $0, &result.sin_addr) }
    guard converted == 1 else {
        throw UDPSocketError.invalidAddress("Indirizzo IPv4 non valido: \(address)")
    }
    return result
}

private func stringFromSockaddr(_ address: sockaddr_in) -> String {
    var copy = address
    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    let result = inet_ntop(AF_INET, &copy.sin_addr, &buffer, socklen_t(buffer.count))
    guard result != nil else { return "" }
    return String(cString: buffer)
}

/// Small POSIX UDP wrapper. Network.framework is excellent for connected
/// flows, but this protocol needs broadcast discovery, a fixed receive port
/// (9060), a separate ephemeral send socket, and exact source-IP behaviour.
final class UDPSocket {
    private var fd: Int32
    private let lock = NSLock()
    private(set) var isClosed = false

    init(bindAddress: String = "0.0.0.0", port: UInt16 = 0, broadcast: Bool = false) throws {
        let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else {
            throw UDPSocketError.socket(errnoMessage("Impossibile creare il socket UDP"))
        }
        fd = descriptor

        var enabled: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &enabled, socklen_t(MemoryLayout<Int32>.size))
        if broadcast {
            _ = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &enabled, socklen_t(MemoryLayout<Int32>.size))
        }

        do {
            var address = try makeSockaddr(address: bindAddress, port: port)
            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    Darwin.bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else {
                throw UDPSocketError.bind(errnoMessage("Impossibile ascoltare su \(bindAddress):\(port)"))
            }
        } catch {
            Darwin.close(fd)
            fd = -1
            throw error
        }
    }

    deinit {
        close()
    }

    /// Duplicates the descriptor under the lock. A concurrent close() can
    /// then never make an in-flight syscall operate on a reused fd number.
    private func duplicatedDescriptor() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, fd >= 0 else { return nil }
        let duplicate = Darwin.dup(fd)
        return duplicate >= 0 ? duplicate : nil
    }

    func send(_ data: Data, to host: String, port: UInt16) {
        guard let descriptor = duplicatedDescriptor() else { return }
        defer { Darwin.close(descriptor) }

        guard var address = try? makeSockaddr(address: host, port: port) else { return }
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    _ = Darwin.sendto(
                        descriptor,
                        baseAddress,
                        data.count,
                        0,
                        sockaddrPointer,
                        socklen_t(MemoryLayout<sockaddr_in>.size)
                    )
                }
            }
        }
    }

    /// Returns nil on timeout. The receive loop uses short timeouts so closing
    /// the session never depends on interrupting a blocked recvfrom call.
    func receive(timeoutMilliseconds: Int32 = 250) -> (data: Data, host: String, port: UInt16)? {
        guard let descriptor = duplicatedDescriptor() else { return nil }
        defer { Darwin.close(descriptor) }

        var pollFD = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let ready = Darwin.poll(&pollFD, 1, timeoutMilliseconds)
        guard ready > 0, (pollFD.revents & Int16(POLLIN)) != 0 else { return nil }

        var buffer = [UInt8](repeating: 0, count: 65_535)
        var sender = sockaddr_in()
        var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &sender) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.recvfrom(
                    descriptor,
                    &buffer,
                    buffer.count,
                    0,
                    sockaddrPointer,
                    &senderLength
                )
            }
        }
        guard count > 0 else { return nil }
        return (
            data: Data(buffer.prefix(count)),
            host: stringFromSockaddr(sender),
            port: UInt16(bigEndian: sender.sin_port)
        )
    }

    func close() {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        isClosed = true
        let descriptor = fd
        fd = -1
        lock.unlock()
        if descriptor >= 0 {
            _ = Darwin.shutdown(descriptor, SHUT_RDWR)
            Darwin.close(descriptor)
        }
    }
}

enum LocalNetwork {
    static func ipv4Interfaces() -> [IPv4Interface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var result: [IPv4Interface] = []
        var seen = Set<String>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let interface = current.pointee
            guard let addressPointer = interface.ifa_addr,
                  addressPointer.pointee.sa_family == sa_family_t(AF_INET) else {
                continue
            }
            let flags = Int32(interface.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0 else {
                continue
            }

            let address = addressPointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                stringFromSockaddr($0.pointee)
            }
            guard !address.isEmpty, !address.hasPrefix("169.254."), !seen.contains(address) else {
                continue
            }

            var netmask = "255.255.255.0"
            if let maskPointer = interface.ifa_netmask {
                netmask = maskPointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    stringFromSockaddr($0.pointee)
                }
            }

            var broadcast = broadcastAddress(address: address, netmask: netmask)
            if (flags & IFF_BROADCAST) != 0, let destination = interface.ifa_dstaddr {
                let candidate = destination.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    stringFromSockaddr($0.pointee)
                }
                if !candidate.isEmpty {
                    broadcast = candidate
                }
            }

            seen.insert(address)
            result.append(
                IPv4Interface(
                    name: String(cString: interface.ifa_name),
                    address: address,
                    netmask: netmask,
                    broadcast: broadcast
                )
            )
        }
        return result
    }

    static func broadcastAddresses() -> [String] {
        var values = ["255.255.255.255"]
        for interface in ipv4Interfaces() where !values.contains(interface.broadcast) {
            values.append(interface.broadcast)
        }
        return values
    }

    static func localAddress(forConsole consoleIP: String) -> String? {
        ipv4Interfaces().first { sameSubnet($0.address, consoleIP, mask: $0.netmask) }?.address
            ?? ipv4Interfaces().first?.address
    }

    static func isValidIPv4(_ value: String) -> Bool {
        canonicalIPv4(value) != nil
    }

    static func canonicalIPv4(_ value: String) -> String? {
        var address = in_addr()
        guard value.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address, &buffer, socklen_t(buffer.count)) != nil else {
            return nil
        }
        return String(cString: buffer)
    }

    private static func ipv4Value(_ value: String) -> UInt32 {
        value.split(separator: ".").reduce(UInt32(0)) { partial, octet in
            (partial << 8) | (UInt32(octet) ?? 0)
        }
    }

    private static func stringValue(_ value: UInt32) -> String {
        [24, 16, 8, 0].map { String((value >> UInt32($0)) & 0xff) }.joined(separator: ".")
    }

    private static func broadcastAddress(address: String, netmask: String) -> String {
        let mask = ipv4Value(netmask)
        return stringValue((ipv4Value(address) & mask) | ~mask)
    }

    private static func sameSubnet(_ lhs: String, _ rhs: String, mask: String) -> Bool {
        let maskValue = ipv4Value(mask)
        return (ipv4Value(lhs) & maskValue) == (ipv4Value(rhs) & maskValue)
    }
}
