import CryptoKit
import Foundation

public struct BridgeStatus: Sendable, Equatable {
    public let connected: Bool
    public let peerOnline: Bool
    public let e2eeReady: Bool

    public init(connected: Bool = false, peerOnline: Bool = false, e2eeReady: Bool = false) {
        self.connected = connected
        self.peerOnline = peerOnline
        self.e2eeReady = e2eeReady
    }
}

/// Mac 端公网中继客户端：负责 WSS 保活重连、Ed25519 Challenge-Response 鉴权、主动发起 E2EE 握手与密文收发。
public final class RelayClient: @unchecked Sendable {
    private let config: AgentConfig
    private let identity: IdentityKeyPair
    private let onPayload: @Sendable (Payload, Data, String) -> Void
    private let onStatusChange: @Sendable (BridgeStatus) -> Void
    private let onSessionReady: @Sendable (String) -> Void
    private let linuxKeys: [String: Curve25519.Signing.PublicKey]

    private let lock = NSLock()
    private var running = false
    private var task: URLSessionWebSocketTask?
    private var pendingBySession: [String: (deviceID: String, ephemeral: Curve25519.KeyAgreement.PrivateKey)] = [:]
    private var ciphers: [String: SessionCipher] = [:]
    private var onlineLinux: Set<String> = []
    private var status = BridgeStatus()
    private var backoffIndex = 0

    private let session: URLSession
    private let backoffs: [TimeInterval] = [1, 2, 5, 10, 30]
    private var pingTimer: DispatchSourceTimer?

    public init(
        config: AgentConfig,
        identity: IdentityKeyPair,
        onPayload: @escaping @Sendable (Payload, Data, String) -> Void,
        onStatusChange: @escaping @Sendable (BridgeStatus) -> Void,
        onSessionReady: @escaping @Sendable (String) -> Void = { _ in }
    ) throws {
        self.config = config
        self.identity = identity
        self.onPayload = onPayload
        self.onStatusChange = onStatusChange
        self.onSessionReady = onSessionReady
        var keys: [String: Curve25519.Signing.PublicKey] = [:]
        for raw in config.pinnedLinuxKeys() {
            let pub = try IdentityKeyPair.parsePublicKey(base64: raw)
            keys[IdentityKeyPair.deviceID(fromPublicKey: pub.rawRepresentation)] = pub
        }
        self.linuxKeys = keys

        let sessionCfg = URLSessionConfiguration.default
        sessionCfg.waitsForConnectivity = true
        self.session = URLSession(configuration: sessionCfg)
    }

    public func start() {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        backoffIndex = 0
        lock.unlock()
        connectNow()
    }

    public func stop() {
        lock.lock()
        running = false
        let t = task
        task = nil
        dropAllLinuxSessions()
        pingTimer?.cancel()
        pingTimer = nil
        lock.unlock()

        t?.cancel(with: .normalClosure, reason: nil)
        updateStatus(BridgeStatus())
    }

    public func sessionDeviceIDs() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(ciphers.keys)
    }

    /// onlyDeviceID 有值时只发给这一台，用于把当前剪贴板补给后上线的 Linux。
    /// exceptDeviceIDs 里的设备已经从局域网送达，这里不再转发。
    /// body 是剪贴板原文；短信、来电和设置传空 Data，仍走二进制帧。
    @discardableResult
    public func sendPayload(
        _ payload: Payload,
        body: Data = Data(),
        exceptDeviceID: String? = nil,
        onlyDeviceID: String? = nil,
        exceptDeviceIDs: Set<String> = []
    ) -> Bool {
        guard let plain = try? BinaryInner.encode(payload: payload, body: body) else { return false }
        lock.lock()
        let sessions = ciphers
        let activeTask = task
        lock.unlock()

        guard let activeTask, !sessions.isEmpty else { return false }
        var sent = false
        for (deviceID, activeCipher) in sessions {
            if let onlyDeviceID, deviceID != onlyDeviceID { continue }
            if deviceID == exceptDeviceID || exceptDeviceIDs.contains(deviceID) { continue }
            guard let frame = try? activeCipher.sealBinary(plain, to: deviceID, deviceID: nil) else { continue }
            sent = true
            activeTask.send(.data(frame)) { [weak self] error in
                if let error {
                    self?.handleDisconnect(wsTask: activeTask, reason: error.localizedDescription)
                }
            }
        }
        return sent
    }

    private func connectNow() {
        lock.lock()
        guard running else {
            lock.unlock()
            return
        }
        lock.unlock()

        guard let url = URL(string: config.relay_url) else {
            log("invalid relay_url: \(config.relay_url)")
            return
        }

        let wsTask = session.webSocketTask(with: url)
        wsTask.maximumMessageSize = ProtocolConst.maxWSMessageBytes

        lock.lock()
        task = wsTask
        dropAllLinuxSessions()
        lock.unlock()

        wsTask.resume()
        receiveNext(over: wsTask)
    }

    private func receiveNext(over wsTask: URLSessionWebSocketTask) {
        wsTask.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.handleDisconnect(wsTask: wsTask, reason: error.localizedDescription)
            case .success(let message):
                switch message {
                case .string(let text):
                    if let env = try? JSONDecoder().decode(Envelope.self, from: Data(text.utf8)) {
                        self.handleEnvelope(env, over: wsTask)
                    }
                case .data(let data):
                    self.handleBinaryFrame(data)
                @unknown default:
                    break
                }
                self.receiveNext(over: wsTask)
            }
        }
    }

    private func handleEnvelope(_ env: Envelope, over wsTask: URLSessionWebSocketTask) {
        switch env.op {
        case ProtocolConst.opAuthChallenge:
            guard let nonceB64 = env.nonce, let nonce = Data(base64Encoded: nonceB64) else { return }
            let ts = Int64(Date().timeIntervalSince1970)
            guard let sig = try? identity.signAuthChallenge(nonce: nonce, pairID: config.pair_id, ts: ts) else { return }
            let resp = Envelope(
                op: ProtocolConst.opAuthResponse,
                pair_id: config.pair_id,
                device_id: identity.deviceID,
                ts: ts,
                sig: sig
            )
            sendEnvelope(resp, over: wsTask)

        case ProtocolConst.opAuthOK:
            lock.lock()
            backoffIndex = 0
            lock.unlock()
            startPingTimer(over: wsTask)
            let peerOnline = env.peer_online ?? false
            log("connected to relay, peer_online=\(peerOnline)")
            updateStatus(BridgeStatus(connected: true, peerOnline: peerOnline, e2eeReady: false))

        case ProtocolConst.opPeerStatus:
            let deviceID = env.device_id ?? ""
            let peerOnline = env.peer_online ?? false
            log("peer_status device=\(deviceID) online=\(peerOnline)")
            var handshakeDevice: String?
            lock.lock()
            if deviceID.isEmpty || linuxKeys[deviceID] == nil {
                if deviceID.isEmpty && !peerOnline {
                    dropAllLinuxSessions()
                }
                lock.unlock()
                refreshPresence()
                return
            }
            if peerOnline {
                onlineLinux.insert(deviceID)
                handshakeDevice = deviceID
            } else {
                onlineLinux.remove(deviceID)
                ciphers[deviceID] = nil
                pendingBySession = pendingBySession.filter { $0.value.deviceID != deviceID }
            }
            lock.unlock()
            if let handshakeDevice {
                initiateE2EEHandshake(with: handshakeDevice, over: wsTask)
            }
            refreshPresence()

        case ProtocolConst.opE2EEHelloAck:
            handleHandshakeAck(env)

        case ProtocolConst.opRelayData:
            handleRelayData(env)

        default:
            break
        }
    }

    private func initiateE2EEHandshake(with deviceID: String, over wsTask: URLSessionWebSocketTask) {
        let sessionID = UUID().uuidString.lowercased()
        let ek = Curve25519.KeyAgreement.PrivateKey()
        let ekPubRaw = ek.publicKey.rawRepresentation
        guard let sig = try? identity.signHandshake(sessionID: sessionID, role: ProtocolConst.roleMac, ekPub: ekPubRaw) else {
            return
        }

        lock.lock()
        pendingBySession[sessionID] = (deviceID, ek)
        lock.unlock()

        let hello = Envelope(
            op: ProtocolConst.opE2EEHello,
            to: deviceID,
            role: ProtocolConst.roleMac,
            sig: sig,
            session_id: sessionID,
            ek_pub: ekPubRaw.base64EncodedString()
        )
        sendEnvelope(hello, over: wsTask)
    }

    private func handleHandshakeAck(_ env: Envelope) {
        guard env.role == ProtocolConst.roleLinux,
              let sid = env.session_id,
              let peerEKB64 = env.ek_pub,
              let peerEKPub = Data(base64Encoded: peerEKB64),
              let sig = env.sig else {
            return
        }

        lock.lock()
        guard let pending = pendingBySession[sid] else {
            lock.unlock()
            return
        }
        // 带了 device_id 就必须是这次握手的那台，避免把应答记到另一台 Linux 上。
        if let claimed = env.device_id, !claimed.isEmpty, claimed != pending.deviceID {
            lock.unlock()
            log("e2ee_hello_ack device_id \(claimed) does not match pending \(pending.deviceID)")
            return
        }
        pendingBySession[sid] = nil
        let peerKey = linuxKeys[pending.deviceID]
        lock.unlock()
        guard let peerKey else { return }

        do {
            try IdentityKeyPair.verifyHandshake(
                peerPub: peerKey,
                sessionID: sid,
                role: ProtocolConst.roleLinux,
                ekPub: peerEKPub,
                sigBase64: sig
            )
            let keys = try KeyDerivation.deriveSessionKeys(
                myPrivateKey: pending.ephemeral,
                peerPublicKeyBytes: peerEKPub,
                sessionID: sid
            )
            let newCipher = SessionCipher(
                sessionID: sid,
                localRole: ProtocolConst.roleMac,
                macToLinuxKey: keys.macToLinux,
                linuxToMacKey: keys.linuxToMac
            )
            lock.lock()
            ciphers[pending.deviceID] = newCipher
            lock.unlock()

            log("E2EE session established with \(pending.deviceID): \(sid)")
            refreshPresence()
            onSessionReady(pending.deviceID)
        } catch {
            log("rejected invalid e2ee_hello_ack: \(error)")
        }
    }

    private func handleRelayData(_ env: Envelope) {
        guard let deviceID = env.device_id, !deviceID.isEmpty else {
            log("relay_data missing device_id")
            return
        }
        lock.lock()
        let chosen = ciphers[deviceID]
        lock.unlock()
        guard let chosen else {
            log("relay_data has no session for \(deviceID)")
            return
        }

        do {
            let plain = try chosen.open(env)
            let payload = try JSONDecoder().decode(Payload.self, from: plain)
            onPayload(payload, Data(), deviceID)
        } catch {
            log("failed to open relay_data: \(error)")
        }
    }

    private func handleBinaryFrame(_ data: Data) {
        guard let decoded = try? BinaryFrame.decode(data) else {
            log("ignored malformed binary frame")
            return
        }
        let header = decoded.0
        guard let deviceID = header.device_id, !deviceID.isEmpty else {
            log("binary frame missing device_id")
            return
        }
        lock.lock()
        let chosen = ciphers[deviceID]
        lock.unlock()
        guard let chosen else {
            log("binary frame has no session for \(deviceID)")
            return
        }
        do {
            let plain = try chosen.openBinary(data)
            let (payload, body) = try BinaryInner.decode(plain)
            onPayload(payload, body, deviceID)
        } catch {
            log("failed to open binary frame: \(error)")
        }
    }

    private func sendEnvelope(_ env: Envelope, over wsTask: URLSessionWebSocketTask) {
        guard let data = try? JSONEncoder().encode(env),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        wsTask.send(.string(text)) { [weak self] error in
            if let error {
                self?.handleDisconnect(wsTask: wsTask, reason: error.localizedDescription)
            }
        }
    }

    private func startPingTimer(over wsTask: URLSessionWebSocketTask) {
        lock.lock()
        pingTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + .seconds(25), repeating: .seconds(25))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            wsTask.sendPing { [weak self] error in
                if let error {
                    self?.handleDisconnect(wsTask: wsTask, reason: "ping failed: \(error.localizedDescription)")
                }
            }
        }
        pingTimer = t
        lock.unlock()
        t.resume()
    }

    private func handleDisconnect(wsTask: URLSessionWebSocketTask, reason: String) {
        lock.lock()
        guard task === wsTask else {
            lock.unlock()
            return
        }
        task = nil
        dropAllLinuxSessions()
        pingTimer?.cancel()
        pingTimer = nil
        let shouldReconnect = running
        let delay = backoffs[min(backoffIndex, backoffs.count - 1)]
        backoffIndex += 1
        lock.unlock()

        wsTask.cancel(with: .goingAway, reason: nil)
        updateStatus(BridgeStatus())

        if shouldReconnect {
            log("disconnected (\(reason)), reconnecting in \(Int(delay))s")
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.connectNow()
            }
        }
    }

    /// 清空全部 Linux 会话。调用方必须已持有 lock。
    private func dropAllLinuxSessions() {
        ciphers = [:]
        pendingBySession = [:]
        onlineLinux = []
    }

    private func refreshPresence() {
        lock.lock()
        let ready = !ciphers.isEmpty
        let online = !onlineLinux.isEmpty || ready
        lock.unlock()
        updateStatus(BridgeStatus(connected: true, peerOnline: online, e2eeReady: ready))
    }

    private func updateStatus(_ next: BridgeStatus) {
        lock.lock()
        let changed = status != next
        status = next
        lock.unlock()
        if changed {
            onStatusChange(next)
        }
    }

    private func log(_ msg: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        fputs("[\(ts)] [RelayClient] \(msg)\n", stderr)
    }
}
