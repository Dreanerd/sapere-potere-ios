import Foundation

typealias JSONObject = [String: Any]

struct DecodedPacket {
    enum Kind {
        case short
        case unknown
        case connectionInit
        case uidAck
        case ack
        case nack
        case fragment
        case data
    }

    let kind: Kind
    var id: Int32 = 0
    var messages: [JSONObject] = []
    var jpeg: Data?
    var transferID: Int32 = -1
}

/// Byte-for-byte Swift port of the codec in the GPL-3.0 web relay.
enum ProtocolCodec {
    static let serverPort: UInt16 = 9066
    static let clientPort: UInt16 = 9060

    private static let packetKip: [UInt8] = [0xae, 0x7f]
    private static let packetDecades: [UInt8] = [0xc1, 0x48]
    private static let bodyKip: [UInt8] = [0x33, 0x29]
    private static let bodyDecades: [UInt8] = [0xa3, 0xd3]
    private static let uidKip: [UInt8] = [0x0c, 0x89, 0xe8, 0x84, 0x61, 0x03, 0xf4]
    private static let uidDecades: [UInt8] = [0xaf, 0xe4, 0x87, 0x3d, 0x82, 0xed, 0x6c]
    private static let ackMagic: [UInt8] = [0x8a, 0x33]

    private static let typeJSON: Int32 = -7503
    private static let typeMultiJSON: Int32 = -297_790_844
    private static let typeJPEG: Int32 = -520_103_681
    private static let fragmentSize = 1002

    static func connectionRequest() -> Data {
        ack(messageID: -1)
    }

    static func ack(messageID: Int32) -> Data {
        var data = Data(ackMagic)
        data.appendInt32LE(messageID)
        data.append(Data(repeating: 0, count: 32))
        return data
    }

    static func deviceUID(_ uid: String, decades: Bool) -> Data {
        let uidBytes = Data(uid.utf8)
        var data = Data(decades ? uidDecades : uidKip)
        data.append(0x63)
        data.appendInt32LE(Int32(uidBytes.count))
        data.append(uidBytes)
        return data
    }

    static func chunk(body: Data, messageID: Int32, decades: Bool) -> [Data] {
        let total = max(1, Int(ceil(Double(body.count) / Double(fragmentSize))))
        var packets: [Data] = []
        packets.reserveCapacity(total)
        var offset = 0
        for index in 0..<total {
            let start = index * fragmentSize
            let end = min(start + fragmentSize, body.count)
            let part = start < end ? body.subdata(in: start..<end) : Data()
            var packet = Data(decades ? packetDecades : packetKip)
            packet.appendInt32LE(messageID)
            packet.appendInt32LE(Int32(total))
            packet.appendInt32LE(Int32(index))
            packet.appendInt32LE(Int32(part.count))
            packet.appendInt32LE(Int32(offset))
            packet.append(part)
            packets.append(packet)
            offset += part.count
        }
        return packets
    }

    static func jsonBody(_ object: JSONObject, decades: Bool) -> Data {
        let json = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        var body = Data(decades ? bodyDecades : bodyKip)
        body.appendInt32LE(typeJSON)
        body.appendInt32LE(Int32(json.count))
        body.append(json)
        return body
    }

    static func imageBody(jpeg: Data, transferID: Int32, decades: Bool) -> Data {
        var body = Data(decades ? bodyDecades : bodyKip)
        body.appendInt32LE(transferID)
        body.appendInt32LE(Int32(jpeg.count))
        body.append(jpeg)
        return body
    }

    static func ensureJFIF(_ jpeg: Data) -> Data {
        guard jpeg.count >= 4, jpeg[0] == 0xff, jpeg[1] == 0xd8 else { return jpeg }
        if jpeg[2] == 0xff && jpeg[3] == 0xe0 { return jpeg }
        let app0: [UInt8] = [
            0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46,
            0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01,
            0x00, 0x00,
        ]
        var result = jpeg.prefix(2)
        result.append(contentsOf: app0)
        result.append(jpeg.dropFirst(2))
        return result
    }

    static func shortType(_ type: String?) -> String {
        guard let type else { return "" }
        return type.split(separator: ".").last.map(String.init) ?? type
    }
}

final class PacketDecoder {
    private struct FragmentEntry {
        var parts: [Int32: Data] = [:]
        var receivedAt = Date()
    }

    private var fragments: [Int32: FragmentEntry] = [:]

    func reset() {
        fragments.removeAll()
    }

    func pruneFragments(olderThan seconds: TimeInterval = 15) {
        let cutoff = Date().addingTimeInterval(-seconds)
        fragments = fragments.filter { $0.value.receivedAt >= cutoff }
    }

    func decode(_ data: Data) -> DecodedPacket {
        guard data.count >= 8 else { return DecodedPacket(kind: .short) }
        let magic = (UInt16(data[0]) << 8) | UInt16(data[1])
        if data.count == 8 && magic == 0x4edd {
            return DecodedPacket(kind: .uidAck)
        }
        if magic == 0x8a33 {
            guard let id = data.int32LE(at: 2) else { return DecodedPacket(kind: .short) }
            if id == -1 { return DecodedPacket(kind: .connectionInit, id: id) }
            let nack = data.dropFirst(6).contains { $0 != 0 }
            return DecodedPacket(kind: nack ? .nack : .ack, id: id)
        }
        guard magic == 0xae7f || magic == 0xc148 else {
            return DecodedPacket(kind: .unknown)
        }
        guard data.count >= 22,
              let id = data.int32LE(at: 2),
              let total = data.int32LE(at: 6),
              let index = data.int32LE(at: 10) else {
            return DecodedPacket(kind: .short)
        }

        let payload = data.subdata(in: 22..<data.count)
        if total <= 1 {
            return decodeBody(payload, id: id)
        }
        guard total > 0, total <= 100_000, index >= 0, index < total else {
            return DecodedPacket(kind: .unknown, id: id)
        }

        var entry = fragments[id] ?? FragmentEntry()
        entry.parts[index] = payload
        entry.receivedAt = Date()
        fragments[id] = entry
        guard entry.parts.count >= Int(total) else {
            return DecodedPacket(kind: .fragment, id: id)
        }
        fragments.removeValue(forKey: id)
        var whole = Data()
        for partIndex in 0..<total {
            if let part = entry.parts[partIndex] {
                whole.append(part)
            }
        }
        return decodeBody(whole, id: id)
    }

    private func decodeBody(_ body: Data, id: Int32) -> DecodedPacket {
        guard body.count >= 10,
              var type = body.int32LE(at: 2),
              let length = body.int32LE(at: 6) else {
            return DecodedPacket(kind: .data, id: id)
        }
        var position = 10
        var transferID: Int32 = -1

        if type > 0 {
            transferID = type
            guard let nestedType = body.int32LE(at: position) else {
                return DecodedPacket(kind: .data, id: id)
            }
            type = nestedType
        } else if type == ProtocolCodec.typeJSONForDecoder {
            let end = min(body.count, position + max(0, Int(length)))
            let json = position <= end ? body.subdata(in: position..<end) : Data()
            return DecodedPacket(kind: .data, id: id, messages: parseJSON(json))
        }

        if transferID > 0 && type == ProtocolCodec.typeJPEGForDecoder {
            return DecodedPacket(
                kind: .data,
                id: id,
                jpeg: body.subdata(in: position..<body.count),
                transferID: transferID
            )
        }

        if type == ProtocolCodec.typeMultiJSONForDecoder {
            if transferID > 0 { position += 4 }
            var messages: [JSONObject] = []
            while position + 8 <= body.count {
                guard let documentLength = body.int32LE(at: position),
                      let documentType = body.int32LE(at: position + 4) else {
                    break
                }
                let start = position + 8
                let end = start + Int(documentLength)
                guard documentLength > 0, end <= body.count else { break }
                if documentType == ProtocolCodec.typeJSONForDecoder {
                    messages.append(contentsOf: parseJSON(body.subdata(in: start..<end)))
                }
                position = end
            }
            return DecodedPacket(kind: .data, id: id, messages: messages, transferID: transferID)
        }

        if transferID > 0 {
            return DecodedPacket(
                kind: .data,
                id: id,
                jpeg: body.subdata(in: position..<body.count),
                transferID: transferID
            )
        }
        return DecodedPacket(kind: .data, id: id, transferID: transferID)
    }

    private func parseJSON(_ data: Data) -> [JSONObject] {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? JSONObject,
              dictionary["TypeString"] is String else {
            return []
        }
        return [dictionary]
    }
}

private extension ProtocolCodec {
    static var typeJSONForDecoder: Int32 { -7503 }
    static var typeMultiJSONForDecoder: Int32 { typeMultiJSON }
    static var typeJPEGForDecoder: Int32 { typeJPEG }
}

extension Data {
    mutating func appendInt32LE(_ value: Int32) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }

    func int32LE(at offset: Int) -> Int32? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        let bytes = [UInt8](self[offset..<(offset + 4)])
        let value = UInt32(bytes[0])
            | (UInt32(bytes[1]) << 8)
            | (UInt32(bytes[2]) << 16)
            | (UInt32(bytes[3]) << 24)
        return Int32(bitPattern: value)
    }
}
