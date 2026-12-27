import Foundation

struct DiscoveredConsole {
    let ip: String
    let name: String
    let type: String
    let awake: Bool

    var jsonObject: JSONObject {
        [
            "ip": ip,
            "name": name,
            "type": type,
            "awake": awake,
        ]
    }
}

enum ConsoleDiscovery {
    /// PlayStation second-screen discovery used by the relay: two SRCH
    /// broadcasts, then HTTP-like replies containing host name/type/status.
    static func discover(timeout: TimeInterval = 2.5) -> [DiscoveredConsole] {
        guard let socket = try? UDPSocket(port: 0, broadcast: true) else {
            return []
        }
        defer { socket.close() }

        let requests: [(String, UInt16)] = [
            ("SRCH * HTTP/1.1\ndevice-discovery-protocol-version:00020020\n", 987),
            ("SRCH * HTTP/1.1\ndevice-discovery-protocol-version:00030010\n", 9302),
        ]
        for address in LocalNetwork.broadcastAddresses() {
            for (text, port) in requests {
                socket.send(Data(text.utf8), to: address, port: port)
            }
        }

        var found: [String: DiscoveredConsole] = [:]
        var order: [String] = []
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let remaining = max(0.05, deadline.timeIntervalSinceNow)
            guard let packet = socket.receive(timeoutMilliseconds: Int32(min(250, remaining * 1000))) else {
                continue
            }
            let text = String(decoding: packet.data, as: UTF8.self)
            guard text.hasPrefix("HTTP/") else { continue }
            let lines = text.components(separatedBy: "\n")
            let status = lines.first?
                .split(separator: " ")
                .dropFirst()
                .first
                .flatMap { Int($0) } ?? 0
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let separator = line.firstIndex(of: ":") else { continue }
                let key = line[..<separator].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines)
                headers[key] = value
            }
            if found[packet.host] == nil { order.append(packet.host) }
            found[packet.host] = DiscoveredConsole(
                ip: packet.host,
                name: headers["host-name"] ?? headers["host-type"] ?? "PlayStation",
                type: headers["host-type"] ?? "PS",
                awake: status == 200
            )
        }
        return order.compactMap { found[$0] }
    }
}
