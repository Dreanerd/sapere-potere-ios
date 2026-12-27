import Foundation
import Network
import WebKit

/// Translates the web UI's relay operations into native discovery/session
/// calls, and native session events back into the same JSON vocabulary.
final class NativeBridge: NSObject, WKScriptMessageHandler {
    weak var webView: WKWebView?

    private let queue = DispatchQueue(label: "it.dreanerd.saperepotere.bridge")
    private let discoveryQueue = DispatchQueue(label: "it.dreanerd.saperepotere.discovery", qos: .userInitiated)
    private var pageReady = false
    private var queuedEvents: [JSONObject] = []
    private var consoles: [DiscoveredConsole] = []
    private var discoveryInFlight = false
    private var pendingDiscoveryEvents = false
    private var pendingDiscoveryCompletions: [() -> Void] = []
    private var deviceUID: String?
    private var device = DeviceInfo()
    private var session: ConsoleSession?
    private var pathMonitor: NWPathMonitor?

    override init() {
        super.init()
        startPathMonitor()
    }

    deinit {
        pathMonitor?.cancel()
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == "kipNative",
              let text = message.body as? String,
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let command = object as? JSONObject,
              let operation = command["op"] as? String else {
            return
        }
        queue.async { [weak self] in
            self?.handle(operation: operation, command: command)
        }
    }

    func applicationDidBecomeActive() {
        queue.async { [weak self] in
            guard let self else { return }
            if let session = self.session {
                session.resume()
                // Replay reconstructs the page if events were lost while
                // iOS suspended the app or WebContent.
                session.attach()
            } else {
                self.refreshConsoles(sendEvent: true)
            }
        }
    }

    func pageWillReload() {
        queue.async { [weak self] in
            self?.pageReady = false
        }
    }

    func applicationWillResignActive() {
        queue.async { [weak self] in
            // Do not tear the session down: iOS may suspend us, and resume()
            // retransmits/ACKs as soon as the player returns. Detach so
            // absent-phone answers can fire if we keep running briefly.
            self?.session?.detach()
        }
    }

    // MARK: - Commands (bridge queue only)

    private func handle(operation: String, command: JSONObject) {
        switch operation {
        case "bridgeReady":
            pageReady = true
            let pending = queuedEvents
            queuedEvents.removeAll()
            pending.forEach(sendToPage)
        case "hello":
            handleHello(command)
        case "discover":
            refreshConsoles(sendEvent: true)
        case "connect":
            handleConnect(command)
        case "send":
            session?.noteClientActivity()
            if let message = command["m"] as? JSONObject,
               message["TypeString"] is String {
                session?.sendMessage(message, fromPhone: true)
            }
        case "image":
            session?.noteClientActivity()
            if let guid = command["guid"] as? String,
               let encoded = command["data"] as? String,
               let jpeg = Data(base64Encoded: encoded) {
                let transferID = (command["transferId"] as? NSNumber)?.int32Value ?? 1000
                let imageType = (command["imgType"] as? NSNumber)?.int32Value ?? 2
                session?.sendImage(jpeg: jpeg, guid: guid, transferID: transferID, imageType: imageType)
            }
        case "leave":
            session?.closeSynchronously()
            session = nil
            sendToPage(["op": "status", "state": "idle"])
        case "ping":
            session?.noteClientActivity()
            var pong: JSONObject = ["op": "pong"]
            if let time = command["t"] {
                pong["t"] = time
            }
            sendToPage(pong)
        case "consoleError":
            NSLog("SaperePotere web console error: %@", (command["message"] as? String) ?? "")
        default:
            break
        }
    }

    private func handleHello(_ command: JSONObject) {
        let rawUID = (command["deviceUid"] as? String) ?? ""
        let sanitized = rawUID.filter { $0.isHexDigit }
        deviceUID = sanitized.isEmpty
            ? String(format: "%016llx", UInt64.random(in: UInt64.min...UInt64.max))
            : String(sanitized.prefix(64))
        if let deviceUID {
            UserDefaults.standard.set(deviceUID, forKey: "kip.deviceUid")
        }
        device = DeviceInfo(
            name: String(((command["name"] as? String) ?? "").prefix(24)),
            model: String(((command["model"] as? String) ?? "iPhone").prefix(60)),
            os: String(((command["os"] as? String) ?? "iOS").prefix(80)),
            factCount: (command["factCount"] as? NSNumber)?.intValue ?? 63
        )
        session?.updateDevice(device)
        session?.noteClientActivity()

        let sendWelcomeAndAttach = { [weak self] in
            guard let self else { return }
            self.sendToPage([
                "op": "welcome",
                "relayVersion": "native-0.1.0",
                "consoles": self.consoles.map(\.jsonObject),
                "multiPlayer": true,
                "playersConnected": self.session == nil ? 0 : 1,
                "maxPlayers": 6,
            ])
            self.session?.attach()
        }

        if consoles.isEmpty || session == nil {
            refreshConsoles(sendEvent: false, completion: sendWelcomeAndAttach)
        } else {
            sendWelcomeAndAttach()
        }
    }

    private func handleConnect(_ command: JSONObject) {
        guard let deviceUID else { return }
        let requestedIP = (command["consoleIp"] as? String) ?? ""
        let canonicalRequestedIP = requestedIP.isEmpty ? nil : LocalNetwork.canonicalIPv4(requestedIP)
        if !requestedIP.isEmpty && canonicalRequestedIP == nil {
            sendToPage([
                "op": "status",
                "state": "failed",
                "error": "Indirizzo IP della PlayStation non valido: \(requestedIP)",
            ])
            return
        }
        let consoleIP = requestedIP.isEmpty
            ? (consoles.first(where: \.awake) ?? consoles.first)?.ip
            : canonicalRequestedIP

        guard let consoleIP else {
            sendToPage([
                "op": "status",
                "state": "failed",
                "error": "Nessuna PlayStation trovata su questa rete. Accendi la console, apri Sapere è Potere, controlla la Wi-Fi e il permesso Impostazioni → Privacy e sicurezza → Rete locale.",
            ])
            return
        }

        if let existing = session {
            let state = existing.currentState
            if existing.consoleIP == consoleIP && (state == .connecting || state == .connected) {
                existing.updateDevice(device)
                existing.attach()
                existing.resume()
                return
            }
            existing.closeSynchronously()
            session = nil
        }

        sendToPage([
            "op": "status",
            "state": "connecting",
            "consoleIp": consoleIP,
        ])

        let newSession = ConsoleSession(deviceUID: deviceUID, consoleIP: consoleIP, device: device)
        newSession.onEvent = { [weak self, weak newSession] event in
            self?.queue.async {
                guard let self, let newSession, self.session === newSession else { return }
                self.sendToPage(event)
            }
        }
        newSession.onTerminalState = { [weak self, weak newSession] _ in
            self?.queue.async {
                guard let self, let newSession, self.session === newSession else { return }
                // A failed/closed session is not reattachable; clearing it
                // lets hello/foreground rediscover consoles and IPs.
                self.session = nil
            }
        }
        session = newSession
        newSession.noteClientActivity()
        newSession.start()
    }

    private func refreshConsoles(sendEvent: Bool, completion: (() -> Void)? = nil) {
        guard !discoveryInFlight else {
            pendingDiscoveryEvents = pendingDiscoveryEvents || sendEvent
            if let completion {
                pendingDiscoveryCompletions.append(completion)
            }
            return
        }
        discoveryInFlight = true
        discoveryQueue.async { [weak self] in
            let found = ConsoleDiscovery.discover()
            self?.queue.async {
                guard let self else { return }
                self.discoveryInFlight = false
                self.consoles = found
                let shouldSendEvent = sendEvent || self.pendingDiscoveryEvents
                self.pendingDiscoveryEvents = false
                if shouldSendEvent {
                    self.sendToPage([
                        "op": "consoles",
                        "consoles": found.map(\.jsonObject),
                    ])
                }
                completion?()
                let pending = self.pendingDiscoveryCompletions
                self.pendingDiscoveryCompletions.removeAll()
                pending.forEach { $0() }
            }
        }
    }

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            self?.queue.async {
                guard let self else { return }
                if let session = self.session {
                    session.resume()
                } else {
                    self.refreshConsoles(sendEvent: true)
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "it.dreanerd.saperepotere.path"))
    }

    // MARK: - Page events (bridge queue only)

    private func sendToPage(_ event: JSONObject) {
        guard pageReady else {
            queuedEvents.append(event)
            if queuedEvents.count > 500 {
                queuedEvents.removeFirst(queuedEvents.count - 500)
            }
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: event),
              let json = String(data: data, encoding: .utf8),
              let literalData = try? JSONSerialization.data(withJSONObject: [json]),
              let literalArray = String(data: literalData, encoding: .utf8) else {
            return
        }
        // JSONSerialization produces a safely quoted JavaScript string when
        // the event JSON is encoded as the sole element of an array.
        let literal = String(literalArray.dropFirst().dropLast())
        DispatchQueue.main.async { [weak self] in
            guard let self, let webView = self.webView else { return }
            webView.evaluateJavaScript(
                "window.__kipNativeReceive && window.__kipNativeReceive(\(literal));"
            ) { [weak self] _, error in
                guard error != nil else { return }
                self?.queue.async {
                    guard let self else { return }
                    self.pageReady = false
                    self.queuedEvents.insert(event, at: 0)
                    if self.queuedEvents.count > 500 {
                        self.queuedEvents.removeLast(self.queuedEvents.count - 500)
                    }
                }
            }
        }
    }
}
