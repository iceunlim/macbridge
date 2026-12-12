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
    private let peerPub: Curve25519.Signing.PublicKey
    private let onPayload: @Sendable (Payload) -> Void
    private let onStatusChange: @Sendable (BridgeStatus) -> Void

    private let lock = NSLock()
    private var running = false
    private var task: URLSessionWebSocketTask?
    private var pendingSessionID: String?
    private var pendingEphemeral: Curve25519.KeyAgreement.PrivateKey?
    private var cipher: SessionCipher?
    private var status = BridgeStatus()
    private var backoffIndex = 0

    private let session: URLSession
    private let backoffs: [TimeInterval] = [1, 2, 5, 10, 30]
    private var pingTimer: DispatchSourceTimer?

    public init(
        config: AgentConfig,
        identity: IdentityKeyPair,
        onPayload: @escaping @Sendable (Payload) -> Void,
        onStatusChange: @escaping @Sendable (BridgeStatus) -> Void
    ) throws {
        self.config = config
        self.identity = identity
        self.peerPub = try IdentityKeyPair.parsePublicKey(base64: config.peer_pub)
        self.onPayload = onPayload
        self.onStatusChange = onStatusChange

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
        cipher = nil
        pendingSessionID = nil
        pendingEphemeral = nil
        let pt = pingTimer
        pingTimer = nil
        lock.unlock()

        pt?.cancel()
        t?.cancel(with: .normalClosure, reason: nil)
        updateStatus(BridgeStatus())
    }

    public func sendPayload(_ payload: Payload) {
        guard let plain = try? JSONEncoder().encode(payload) else { return }
        lock.lock()
        let activeCipher = cipher
        let activeTask = task
        lock.unlock()

        guard let activeCipher, let activeTask else { return }
        guard let env = try? activeCipher.seal(plain) else { return }
        sendEnvelope(env, over: activeTask)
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
        wsTask.maximumMessageSize = 16 * 1024 * 1024

        lock.lock()
        task = wsTask
        cipher = nil
        pendingSessionID = nil
        pendingEphemeral = nil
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
                let rawData: Data?
                switch message {
                case .string(let text): rawData = Data(text.utf8)
                case .data(let data): rawData = data
                @unknown default: rawData = nil
                }
                if let rawData, let env = try? JSONDecoder().decode(Envelope.self, from: rawData) {
                    self.handleEnvelope(env, over: wsTask)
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
            if peerOnline {
                initiateE2EEHandshake(over: wsTask)
            }

        case ProtocolConst.opPeerStatus:
            let peerOnline = env.peer_online ?? false
            log("peer_status changed: peer_online=\(peerOnline)")
            if peerOnline {
                updateStatus(BridgeStatus(connected: true, peerOnline: true, e2eeReady: false))
                initiateE2EEHandshake(over: wsTask)
            } else {
                lock.lock()
                cipher = nil
                pendingSessionID = nil
                pendingEphemeral = nil
                lock.unlock()
                updateStatus(BridgeStatus(connected: true, peerOnline: false, e2eeReady: false))
            }

        case ProtocolConst.opE2EEHelloAck:
            handleHandshakeAck(env)

        case ProtocolConst.opRelayData:
            handleRelayData(env)

        default:
            break
        }
    }

    private func initiateE2EEHandshake(over wsTask: URLSessionWebSocketTask) {
        let sessionID = UUID().uuidString.lowercased()
        let ek = Curve25519.KeyAgreement.PrivateKey()
        let ekPubRaw = ek.publicKey.rawRepresentation
        guard let sig = try? identity.signHandshake(sessionID: sessionID, role: ProtocolConst.roleMac, ekPub: ekPubRaw) else {
            return
        }

        lock.lock()
        pendingSessionID = sessionID
        pendingEphemeral = ek
        cipher = nil
        lock.unlock()

        let hello = Envelope(
            op: ProtocolConst.opE2EEHello,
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
        guard sid == pendingSessionID, let myEK = pendingEphemeral else {
            lock.unlock()
            return
        }
        lock.unlock()

        do {
            try IdentityKeyPair.verifyHandshake(
                peerPub: peerPub,
                sessionID: sid,
                role: ProtocolConst.roleLinux,
                ekPub: peerEKPub,
                sigBase64: sig
            )
            let keys = try KeyDerivation.deriveSessionKeys(
                myPrivateKey: myEK,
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
            cipher = newCipher
            pendingEphemeral = nil
            lock.unlock()

            log("E2EE session established: \(sid)")
            updateStatus(BridgeStatus(connected: true, peerOnline: true, e2eeReady: true))
        } catch {
            log("rejected invalid e2ee_hello_ack: \(error)")
        }
    }

    private func handleRelayData(_ env: Envelope) {
        lock.lock()
        let activeCipher = cipher
        lock.unlock()
        guard let activeCipher else { return }

        do {
            let plain = try activeCipher.open(env)
            let payload = try JSONDecoder().decode(Payload.self, from: plain)
            onPayload(payload)
        } catch {
            log("failed to open relay_data: \(error)")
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
        cipher = nil
        pendingSessionID = nil
        pendingEphemeral = nil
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
