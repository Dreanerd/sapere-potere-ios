import Foundation

struct DeviceInfo {
    var name: String = ""
    var model: String = "iPhone"
    var os: String = "iOS"
    var factCount: Int = 63
}

/// One phone's direct UDP session with the console. This is the native
/// equivalent of ConsoleSession in the web relay, including history replay if
/// WKWebView reloads while the native process remains alive.
final class ConsoleSession {
    enum State: String {
        case connecting
        case connected
        case failed
        case closed
    }

    let deviceUID: String
    let consoleIP: String
    private(set) var device: DeviceInfo

    var onEvent: ((JSONObject) -> Void)?
    var onTerminalState: ((State) -> Void)?

    private let queue = DispatchQueue(label: "it.dreanerd.saperepotere.session")
    private let receiveQueue = DispatchQueue(label: "it.dreanerd.saperepotere.receive", qos: .userInitiated)
    private var state: State = .connecting
    private var errorMessage: String?
    private var decades = false
    private var counter: Int32 = 0
    private var lastReceivedID: Int32?
    private var seenIDs = Set<Int32>()
    private var seenOrder: [Int32] = []
    private let decoder = PacketDecoder()
    private var unacked: [Int32: (packets: [Data], sentAt: Date, tries: Int)] = [:]
    private var history: [JSONObject] = []
    private var images: [String: Data] = [:]
    private var ownImageGUIDs = Set<String>()
    private var pendingImageControls: [Int32: String] = [:]
    private var pendingImages: [Int32: Data] = [:]
    private var receivedResources = Set<String>()
    private var pendingResources: [String: Date] = [:]
    private var pendingRequirements: [JSONObject]?
    private var clientAttached = false
    private var lastClientAt = Date()
    private var uidAcks = 0
    private var connectStartedAt = Date()
    private var playerID: Any?
    private var slotID: Any?
    private let sessionID = String(format: "%08x", UInt32.random(in: UInt32.min...UInt32.max))
    private var sequence = 0

    private var sendSocket: UDPSocket?
    private var receiveSocket: UDPSocket?
    private var tickTimer: DispatchSourceTimer?
    private var retransmitTimer: DispatchSourceTimer?
    private var receiveGeneration = 0
    private var localIP: String?

    init(deviceUID: String, consoleIP: String, device: DeviceInfo) {
        self.deviceUID = deviceUID
        self.consoleIP = consoleIP
        self.device = device
    }

    var currentState: State {
        queue.sync { state }
    }

    func updateDevice(_ newDevice: DeviceInfo) {
        queue.async { [weak self] in
            self?.device = newDevice
        }
    }

    func start() {
        queue.async { [weak self] in
            guard let self, self.state == .connecting else { return }
            self.connectStartedAt = Date()
            do {
                try self.openSocketsLocked()
            } catch {
                self.failLocked("Impossibile aprire la connessione al gioco: \(error.localizedDescription)")
                return
            }
            self.startTimersLocked()
            self.tickLocked()
        }
    }

    func attach() {
        queue.async { [weak self] in
            guard let self else { return }
            self.clientAttached = true
            self.lastClientAt = Date()
            var status = self.statusMessageLocked()
            status["replay"] = true
            self.emit(status)
            self.emit(["op": "replayStart", "count": self.history.count])
            for (guid, jpeg) in self.images {
                self.emit(["op": "image", "guid": guid, "data": jpeg.base64EncodedString()])
            }
            let now = Date()
            for entry in self.history {
                var replay = entry
                let timestamp = (entry["t"] as? NSNumber)?.doubleValue ?? now.timeIntervalSince1970 * 1000
                replay["age"] = max(0, now.timeIntervalSince1970 * 1000 - timestamp)
                replay["replay"] = true
                replay.removeValue(forKey: "t")
                replay.removeValue(forKey: "auto")
                self.emit(replay)
            }
            self.emit(["op": "replayEnd"])
        }
    }

    func noteClientActivity() {
        queue.async { [weak self] in
            self?.clientAttached = true
            self?.lastClientAt = Date()
        }
    }

    func detach() {
        queue.async { [weak self] in
            self?.clientAttached = false
            self?.lastClientAt = Date()
        }
    }

    func sendMessage(_ message: JSONObject, fromPhone: Bool = false) {
        queue.async { [weak self] in
            guard let self, self.state == .connected else { return }
            self.sendMessageLocked(message, fromPhone: fromPhone)
        }
    }

    func sendImage(jpeg: Data, guid: String, transferID: Int32, imageType: Int32 = 2) {
        queue.async { [weak self] in
            guard let self, self.state == .connected, jpeg.count >= 100 else { return }
            self.sendImageLocked(jpeg: jpeg, guid: guid, transferID: transferID, imageType: imageType)
        }
    }

    func resume() {
        queue.async { [weak self] in
            guard let self, self.state == .connecting || self.state == .connected else { return }
            if let boundIP = self.localIP,
               let currentIP = LocalNetwork.localAddress(forConsole: self.consoleIP),
               currentIP != boundIP {
                self.failLocked("La rete Wi-Fi o l’indirizzo IP del telefono è cambiato. Rientra nella partita dalla schermata di ingresso.")
                return
            }
            if self.sendSocket == nil || self.receiveSocket == nil
                || self.sendSocket?.isClosed == true || self.receiveSocket?.isClosed == true {
                do {
                    try self.openSocketsLocked()
                    self.startTimersLocked()
                } catch {
                    self.failLocked("Connessione locale interrotta: \(error.localizedDescription)")
                    return
                }
            }
            if self.state == .connecting && self.lastReceivedID == nil {
                // Background time must not consume the whole join window.
                self.connectStartedAt = Date()
            }
            self.answerPendingAbsentPhoneLocked()
            self.tickLocked()
            self.retransmitLocked()
        }
    }

    func close() {
        queue.async { [weak self] in
            self?.closeLocked()
        }
    }

    /// Used before creating a replacement session so two receivers never
    /// compete for UDP 9060 and stale events cannot race the new session.
    func closeSynchronously() {
        queue.sync {
            closeLocked()
        }
    }

    private func closeLocked() {
        guard state != .closed else { return }
        if state != .failed {
            state = .closed
        }
        stopLocked()
        onTerminalState?(state)
    }

    // MARK: - Socket and timers (session queue only)

    private func openSocketsLocked() throws {
        sendSocket?.close()
        receiveSocket?.close()
        receiveGeneration += 1
        let generation = receiveGeneration

        let bindIP = LocalNetwork.localAddress(forConsole: consoleIP) ?? "0.0.0.0"
        localIP = bindIP == "0.0.0.0" ? nil : bindIP
        let receiver = try UDPSocket(bindAddress: bindIP, port: ProtocolCodec.clientPort)
        do {
            let sender = try UDPSocket(bindAddress: bindIP, port: 0)
            receiveSocket = receiver
            sendSocket = sender
        } catch {
            receiver.close()
            throw error
        }

        receiveQueue.async { [weak self] in
            while let self {
                let shouldContinue = self.queue.sync {
                    self.receiveGeneration == generation
                        && (self.state == .connecting || self.state == .connected)
                        && self.receiveSocket === receiver
                }
                guard shouldContinue else { break }
                guard let packet = receiver.receive(timeoutMilliseconds: 250) else { continue }
                guard packet.host == self.consoleIP else { continue }
                self.queue.async { [weak self] in
                    guard let self, self.receiveGeneration == generation else { return }
                    self.onPacketLocked(packet.data)
                }
            }
        }
    }

    private func startTimersLocked() {
        tickTimer?.cancel()
        retransmitTimer?.cancel()

        let tick = DispatchSource.makeTimerSource(queue: queue)
        tick.schedule(deadline: .now() + 1, repeating: 1)
        tick.setEventHandler { [weak self] in self?.tickLocked() }
        tick.resume()
        tickTimer = tick

        let retransmit = DispatchSource.makeTimerSource(queue: queue)
        retransmit.schedule(deadline: .now() + 0.25, repeating: 0.25)
        retransmit.setEventHandler { [weak self] in self?.retransmitLocked() }
        retransmit.resume()
        retransmitTimer = retransmit
    }

    private func stopLocked() {
        tickTimer?.cancel()
        retransmitTimer?.cancel()
        tickTimer = nil
        retransmitTimer = nil
        receiveGeneration += 1
        sendSocket?.close()
        receiveSocket?.close()
        sendSocket = nil
        receiveSocket = nil
    }

    private func tickLocked() {
        guard state == .connecting || state == .connected else { return }
        if lastReceivedID == nil {
            rawLocked(ProtocolCodec.connectionRequest())
            rawLocked(ProtocolCodec.deviceUID(deviceUID, decades: false))
            rawLocked(ProtocolCodec.deviceUID(deviceUID, decades: true))
            if state == .connecting, Date().timeIntervalSince(connectStartedAt) > 10 {
                failLocked(
                    uidAcks > 0
                        ? "La console conserva ancora una connessione precedente da questo telefono. Aspetta un minuto oppure esci e rientra nella schermata di ingresso sulla TV, poi riprova."
                        : "La console non ha risposto. Apri Sapere è Potere sulla TV, arriva alla schermata di ingresso e controlla che iPhone e PlayStation siano sulla stessa Wi-Fi e che il permesso Rete locale sia attivo."
                )
                return
            }
        } else if let lastReceivedID {
            rawLocked(ProtocolCodec.ack(messageID: lastReceivedID))
        }
        answerPendingAbsentPhoneLocked()
        retryResourcesLocked()
        decoder.pruneFragments()
    }

    private func rawLocked(_ data: Data) {
        guard state == .connecting || state == .connected else { return }
        sendSocket?.send(data, to: consoleIP, port: ProtocolCodec.serverPort)
    }

    private func sendBodyLocked(_ body: Data) {
        counter += 1
        let id = counter
        let packets = ProtocolCodec.chunk(body: body, messageID: id, decades: decades)
        packets.forEach(rawLocked)
        unacked[id] = (packets: packets, sentAt: Date(), tries: 1)
    }

    private func sendMessageLocked(_ message: JSONObject, fromPhone: Bool = false) {
        sendBodyLocked(ProtocolCodec.jsonBody(message, decades: decades))
        recordLocked(direction: "out", message: message, automatic: !fromPhone)
    }

    private func sendImageLocked(jpeg: Data, guid: String, transferID: Int32, imageType: Int32 = 2) {
        let fixed = ProtocolCodec.ensureJFIF(jpeg)
        images[guid] = fixed
        ownImageGUIDs.insert(guid)
        sendMessageLocked([
            "TypeString": "ClientImageResourceContentTransferMessage",
            "TransferID": NSNumber(value: transferID),
            "ImageGUID": guid,
            "ImgType": NSNumber(value: imageType),
        ])
        sendBodyLocked(ProtocolCodec.imageBody(jpeg: fixed, transferID: transferID, decades: decades))
    }

    private func retransmitLocked() {
        guard state == .connecting || state == .connected else { return }
        let now = Date()
        for (id, entry) in Array(unacked) {
            guard now.timeIntervalSince(entry.sentAt) >= 0.7 else { continue }
            if entry.tries >= 10 {
                unacked.removeValue(forKey: id)
                continue
            }
            entry.packets.forEach(rawLocked)
            unacked[id] = (packets: entry.packets, sentAt: now, tries: entry.tries + 1)
        }
    }

    private func onAckLocked(_ id: Int32) {
        unacked = unacked.filter { $0.key > id }
    }

    // MARK: - Incoming protocol (session queue only)

    private func onPacketLocked(_ data: Data) {
        let decoded = decoder.decode(data)
        switch decoded.kind {
        case .connectionInit, .fragment, .short, .unknown, .nack:
            return
        case .uidAck:
            uidAcks += 1
        case .ack:
            onAckLocked(decoded.id)
        case .data:
            onDataLocked(decoded)
        }
    }

    private func onDataLocked(_ decoded: DecodedPacket) {
        rawLocked(ProtocolCodec.ack(messageID: decoded.id))
        let isNewSession = decoded.messages.contains {
            ($0["TypeString"] as? String) == "InterfaceVersionMessage"
        }
        if isNewSession {
            seenIDs.removeAll()
            seenOrder.removeAll()
            unacked.removeAll()
        }
        guard !seenIDs.contains(decoded.id) else { return }
        seenIDs.insert(decoded.id)
        seenOrder.append(decoded.id)
        if seenOrder.count > 5000 {
            let kept = Array(seenOrder.suffix(2000))
            seenOrder = kept
            seenIDs = Set(kept)
        }
        lastReceivedID = decoded.id

        if let jpeg = decoded.jpeg {
            onImageDataLocked(transferID: decoded.transferID, jpeg: jpeg)
            return
        }
        for message in decoded.messages {
            if (message["TypeString"] as? String) == "ImageResourceContentTransferMessage" {
                onImageControlLocked(message)
                continue
            }
            handleProtocolLocked(message)
            recordLocked(direction: "in", message: message, automatic: false)
        }
    }

    private func handleProtocolLocked(_ message: JSONObject) {
        let type = ProtocolCodec.shortType(message["TypeString"] as? String)
        switch type {
        case "InterfaceVersionMessage":
            decades = ((message["InterfaceVersion"] as? String) ?? "").hasPrefix("KIP2_")
            history.removeAll()
            setStateLocked(.connected)
        case "SessionStateMessage":
            sendMessageLocked([
                "TypeString": "ClientRequestPlayerIDMessage",
                "UID": deviceUID,
            ])
        case "AssignPlayerIDAndSlotMessage":
            playerID = message["PlayerID"]
            slotID = message["SlotID"]
            sendMessageLocked([
                "TypeString": "DeviceInfoMessage",
                "Response": 10,
                "DeviceSize": 2,
                "DeviceOS": 1,
                "DeviceModel": device.model,
                "DeviceType": "Handheld",
                "DeviceUID": deviceUID,
                "DeviceOperatingSystem": device.os,
            ])
            sendMessageLocked([
                "TypeString": "KnowledgeIsPower.ClientRequestAvatarStatusMessage",
            ])
        case "ResourceRequirementsMessage":
            let requirements = (message["Requirements"] as? [JSONObject]) ?? []
            onResourceRequirementsLocked(requirements)
        case "RequestResourceMessage":
            if let guid = message["ResourceGUID"] as? String {
                onResourceRequestedLocked(guid)
            }
        case "ServerRequestEndOfGameFactCount":
            sendMessageLocked([
                "TypeString": "KnowledgeIsPower.ClientEndOfGameFactCount",
                "FactCount": device.factCount,
            ])
        case "ServerRequestPowerPlayChoice", "ServerRequestCategorySelectChoice", "ServerStopCategorySelectOverride":
            if !phoneReachableLocked() {
                answerForAbsentPhoneLocked(type)
            }
        default:
            break
        }
    }

    private func phoneReachableLocked() -> Bool {
        clientAttached && Date().timeIntervalSince(lastClientAt) < 20
    }

    private func sentSinceLocked(type: String, sinceType: String) -> JSONObject? {
        for entry in history.reversed() {
            guard let message = entry["m"] as? JSONObject else { continue }
            let entryType = ProtocolCodec.shortType(message["TypeString"] as? String)
            if (entry["dir"] as? String) == "out" && entryType == type {
                return message
            }
            if (entry["dir"] as? String) == "in" && entryType == sinceType {
                return nil
            }
        }
        return nil
    }

    private func answerPendingAbsentPhoneLocked() {
        guard state == .connected, !phoneReachableLocked() else { return }
        let critical: Set<String> = [
            "ServerRequestPowerPlayChoice",
            "ServerRequestCategorySelectChoice",
            "ServerStopCategorySelectOverride",
        ]
        for entry in history.reversed() {
            guard let message = entry["m"] as? JSONObject else { continue }
            let type = ProtocolCodec.shortType(message["TypeString"] as? String)
            if (entry["dir"] as? String) == "in" && critical.contains(type) {
                answerForAbsentPhoneLocked(type)
                return
            }
            if (entry["dir"] as? String) == "out" && [
                "ClientPowerPlayChoice",
                "ClientCategorySelectChoice",
                "ClientStopCategorySelectOverrideResponse",
            ].contains(type) {
                return
            }
        }
    }

    private func answerForAbsentPhoneLocked(_ type: String) {
        switch type {
        case "ServerRequestPowerPlayChoice":
            guard sentSinceLocked(type: "ClientPowerPlayChoice", sinceType: "ServerBeginPowerPlayPhase") == nil else { return }
            sendMessageLocked([
                "TypeString": "KnowledgeIsPower.ClientPowerPlayChoice",
                "PowerPlaySlotIndex": -1,
                "TargetSlotIndex": [Int](),
            ])
        case "ServerRequestCategorySelectChoice":
            let prior = sentSinceLocked(type: "ClientCategorySelectChoice", sinceType: "ServerCategorySelectChoices")
            sendMessageLocked([
                "TypeString": "KnowledgeIsPower.ClientCategorySelectChoice",
                "ChosenCategoryIndex": prior?["ChosenCategoryIndex"] ?? -1,
            ])
        default:
            let sent = sentSinceLocked(type: "ClientCategorySelectOverride", sinceType: "ServerBeginCategorySelectOverride") != nil
            sendMessageLocked([
                "TypeString": "KnowledgeIsPower.ClientStopCategorySelectOverrideResponse",
                "OverrideSent": sent,
            ])
        }
    }

    // MARK: - Player photos/resources (session queue only)

    private func onResourceRequirementsLocked(_ requirements: [JSONObject]) {
        let missing = requirements.filter { requirement in
            guard let guid = requirement["GUID"] as? String else { return true }
            return !receivedResources.contains(guid) && images[guid] == nil
        }
        guard !missing.isEmpty else {
            sendMessageLocked([
                "TypeString": "AllResourcesReceivedMessage",
                "Requirements": requirements,
            ])
            return
        }
        pendingRequirements = requirements
        for requirement in missing {
            guard let guid = requirement["GUID"] as? String else { continue }
            pendingResources[guid] = Date()
            sendMessageLocked([
                "TypeString": "RequestResourceMessage",
                "ResourceGUID": guid,
            ])
        }
    }

    private func retryResourcesLocked() {
        let now = Date()
        for (guid, requestedAt) in Array(pendingResources) {
            guard now.timeIntervalSince(requestedAt) >= 5 else { continue }
            pendingResources[guid] = now
            sendMessageLocked([
                "TypeString": "RequestResourceMessage",
                "ResourceGUID": guid,
            ])
        }
    }

    private func onResourceRequestedLocked(_ guid: String) {
        guard let jpeg = images[guid], ownImageGUIDs.contains(guid) else { return }
        sendImageLocked(
            jpeg: jpeg,
            guid: guid,
            transferID: Int32.random(in: 1000...50_999)
        )
    }

    private func onImageControlLocked(_ message: JSONObject) {
        guard let transferID = (message["TransferID"] as? NSNumber)?.int32Value,
              let guid = message["ImageGUID"] as? String else {
            return
        }
        if let jpeg = pendingImages.removeValue(forKey: transferID) {
            imageCompleteLocked(guid: guid, jpeg: jpeg)
        } else {
            pendingImageControls[transferID] = guid
        }
    }

    private func onImageDataLocked(transferID: Int32, jpeg: Data) {
        if let guid = pendingImageControls.removeValue(forKey: transferID) {
            imageCompleteLocked(guid: guid, jpeg: jpeg)
        } else {
            pendingImages[transferID] = jpeg
        }
    }

    private func imageCompleteLocked(guid: String, jpeg: Data) {
        images[guid] = jpeg
        receivedResources.insert(guid)
        pendingResources.removeValue(forKey: guid)
        emit(["op": "image", "guid": guid, "data": jpeg.base64EncodedString()])
        if let requirements = pendingRequirements, pendingResources.isEmpty {
            pendingRequirements = nil
            sendMessageLocked([
                "TypeString": "AllResourcesReceivedMessage",
                "Requirements": requirements,
            ])
        }
    }

    // MARK: - History/status (session queue only)

    private func recordLocked(direction: String, message: JSONObject, automatic: Bool) {
        sequence += 1
        let entry: JSONObject = [
            "op": "msg",
            "dir": direction,
            "m": message,
            "age": 0,
            "seq": sequence,
            "t": Date().timeIntervalSince1970 * 1000,
            "auto": automatic,
        ]
        history.append(entry)
        if history.count > 400 {
            history.removeFirst(history.count - 400)
        }
        if direction == "in" || automatic {
            var event = entry
            event.removeValue(forKey: "t")
            event.removeValue(forKey: "auto")
            emit(event)
        }
    }

    private func statusMessageLocked() -> JSONObject {
        var status: JSONObject = [
            "op": "status",
            "state": state.rawValue,
            "decades": decades,
            "consoleIp": consoleIP,
            "sid": sessionID,
        ]
        if let errorMessage {
            status["error"] = errorMessage
        }
        if let localIP = LocalNetwork.localAddress(forConsole: consoleIP) {
            status["localIp"] = localIP
        }
        if let playerID {
            status["playerId"] = playerID
        }
        if let slotID {
            status["slotId"] = slotID
        }
        return status
    }

    private func setStateLocked(_ newState: State, error: String? = nil) {
        state = newState
        errorMessage = error
        emit(statusMessageLocked())
    }

    private func failLocked(_ message: String) {
        guard state != .failed && state != .closed else { return }
        setStateLocked(.failed, error: message)
        stopLocked()
        onTerminalState?(.failed)
    }

    private func emit(_ event: JSONObject) {
        onEvent?(event)
    }
}
