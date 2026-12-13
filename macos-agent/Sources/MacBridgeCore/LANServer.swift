import CryptoKit
import Darwin
import Foundation
import Network

/// Mac 上的局域网 TCP 服务。控制帧是 JSON Envelope，业务帧是现有的二进制加密帧，外面再加 4 字节长度。
public final class LANServer: @unchecked Sendable {
    private let pairID: String
    private let identity: IdentityKeyPair
    private let linuxKeys: [String: Curve25519.Signing.PublicKey]
    private let onPayload: @Sendable (Payload, Data, String) -> Void
    private let queue = DispatchQueue(label: "macbridge.lan")
    private let lock = NSLock()
    private var listener: NWListener?
    private var monitor: NWPathMonitor?
    private var links: [UUID: LANLink] = [:]
    private var byDevice: [String: UUID] = [:]
    private var lastEndpoints: LANEndpoints?
    private var endpointsHandler: (@Sendable (LANEndpoints) -> Void)?
    private var sessionsHandler: (@Sendable (Set<String>) -> Void)?

    public init(
        pairID: String,
        identity: IdentityKeyPair,
        pinnedLinuxKeys: [String],
        onPayload: @escaping @Sendable (Payload, Data, String) -> Void
    ) throws {
        self.pairID = pairID
        self.identity = identity
        self.onPayload = onPayload
        var keys: [String: Curve25519.Signing.PublicKey] = [:]
        for raw in pinnedLinuxKeys {
            let pub = try IdentityKeyPair.parsePublicKey(base64: raw)
            keys[IdentityKeyPair.deviceID(fromPublicKey: pub.rawRepresentation)] = pub
        }
        self.linuxKeys = keys
    }

    public func setEndpointsHandler(_ handler: @escaping @Sendable (LANEndpoints) -> Void) {
        lock.lock()
        endpointsHandler = handler
        lock.unlock()
    }

    public func setSessionsHandler(_ handler: @escaping @Sendable (Set<String>) -> Void) {
        lock.lock()
        sessionsHandler = handler
        lock.unlock()
    }

    public func start() throws {
        lock.lock()
        if listener != nil {
            lock.unlock()
            return
        }
        lock.unlock()

        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                self?.publishEndpoints()
            }
        }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            self?.publishEndpoints()
        }
        lock.lock()
        self.listener = listener
        self.monitor = monitor
        lock.unlock()
        listener.start(queue: queue)
        monitor.start(queue: queue)
    }

    public func stop() {
        lock.lock()
        let listener = self.listener
        let monitor = self.monitor
        let open = Array(links.values)
        self.listener = nil
        self.monitor = nil
        links = [:]
        byDevice = [:]
        lastEndpoints = nil
        lock.unlock()
        listener?.cancel()
        monitor?.cancel()
        for link in open {
            link.connection.cancel()
        }
        notifySessions()
    }

    public func hasSession(deviceID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let id = byDevice[deviceID], let link = links[id] else { return false }
        return link.phase == .open && link.cipher != nil
    }

    public func sessionDeviceIDs() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(byDevice.keys)
    }

    /// 把载荷发给已完成握手的 Linux。返回实际写入的 deviceID，调用方不要再给这些设备走中继。
    public func sendPayload(_ payload: Payload, body: Data, onlyDeviceID: String?) -> Set<String> {
        guard let plain = try? BinaryInner.encode(payload: payload, body: body) else { return [] }
        lock.lock()
        let targets = links.values.filter { link in
            link.phase == .open && link.cipher != nil && (onlyDeviceID == nil || link.deviceID == onlyDeviceID)
        }
        lock.unlock()
        var sent: Set<String> = []
        for link in targets {
            guard let cipher = link.cipher,
                  let frame = try? cipher.sealBinary(plain, to: link.deviceID, deviceID: nil),
                  let packet = try? LANFrame.encode(frame) else { continue }
            link.connection.send(content: packet, completion: .contentProcessed { [weak self] error in
                if error != nil {
                    self?.drop(link)
                }
            })
            sent.insert(link.deviceID)
        }
        return sent
    }

    private func accept(_ connection: NWConnection) {
        let link = LANLink(connection: connection)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.sendChallenge(link)
                self?.receive(link)
            case .failed, .cancelled:
                self?.drop(link)
            default:
                break
            }
        }
        lock.lock()
        links[link.id] = link
        lock.unlock()
        connection.start(queue: queue)
    }

    private func sendChallenge(_ link: LANLink) {
        let nonce = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        link.nonce = nonce
        link.phase = .waitAuth
        let env = Envelope(op: ProtocolConst.opAuthChallenge, nonce: nonce.base64EncodedString())
        sendJSON(env, on: link)
    }

    private func receive(_ link: LANLink) {
        link.connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                link.buffer.append(data)
                self.drain(link)
            }
            if isComplete || error != nil {
                self.drop(link)
                return
            }
            if self.stillTracked(link) {
                self.receive(link)
            }
        }
    }

    private func drain(_ link: LANLink) {
        while true {
            let payload: Data
            do {
                guard let next = try LANFrame.pop(&link.buffer) else { return }
                payload = next
            } catch {
                drop(link)
                return
            }
            handle(payload, link: link)
            if !stillTracked(link) { return }
        }
    }

    private func handle(_ payload: Data, link: LANLink) {
        guard let first = payload.first else { return }
        if first == UInt8(ascii: "{") {
            guard let env = try? JSONDecoder().decode(Envelope.self, from: payload) else {
                drop(link)
                return
            }
            switch env.op {
            case ProtocolConst.opAuthResponse where link.phase == .waitAuth:
                handleAuth(env, link: link)
            case ProtocolConst.opE2EEHelloAck where link.phase == .waitAck:
                handleAck(env, link: link)
            case ProtocolConst.opLANPing where link.phase == .open:
                sendJSON(Envelope(op: ProtocolConst.opLANPong), on: link)
            default:
                break
            }
            return
        }
        guard first == ProtocolConst.binaryFrameVersion, link.phase == .open, let cipher = link.cipher else {
            return
        }
        do {
            let plain = try cipher.openBinary(payload)
            let (message, body) = try BinaryInner.decode(plain)
            onPayload(message, body, link.deviceID)
        } catch {
            log("lan decrypt failed: \(error)")
        }
    }

    private func handleAuth(_ env: Envelope, link: LANLink) {
        let now = Int64(Date().timeIntervalSince1970)
        guard let deviceID = LANAuth.deviceID(from: env, pairID: pairID, keys: linuxKeys, now: now, nonce: link.nonce) else {
            drop(link)
            return
        }
        link.deviceID = deviceID
        let sessionID = UUID().uuidString.lowercased()
        let ek = Curve25519.KeyAgreement.PrivateKey()
        let ekPub = ek.publicKey.rawRepresentation
        guard let sig = try? identity.signHandshake(sessionID: sessionID, role: ProtocolConst.roleMac, ekPub: ekPub) else {
            drop(link)
            return
        }
        link.sessionID = sessionID
        link.ek = ek
        link.phase = .waitAck
        let ok = Envelope(op: ProtocolConst.opAuthOK)
        let hello = Envelope(
            op: ProtocolConst.opE2EEHello,
            role: ProtocolConst.roleMac,
            sig: sig,
            session_id: sessionID,
            ek_pub: ekPub.base64EncodedString()
        )
        sendJSON([ok, hello], on: link)
    }

    private func handleAck(_ env: Envelope, link: LANLink) {
        guard env.role == ProtocolConst.roleLinux,
              env.session_id == link.sessionID,
              let peerEKB64 = env.ek_pub,
              let peerEK = Data(base64Encoded: peerEKB64),
              let sig = env.sig,
              let ek = link.ek,
              let peerKey = linuxKeys[link.deviceID] else {
            drop(link)
            return
        }
        if let claimed = env.device_id, !claimed.isEmpty, claimed != link.deviceID {
            drop(link)
            return
        }
        do {
            try IdentityKeyPair.verifyHandshake(
                peerPub: peerKey,
                sessionID: link.sessionID,
                role: ProtocolConst.roleLinux,
                ekPub: peerEK,
                sigBase64: sig
            )
            let keys = try KeyDerivation.deriveSessionKeys(
                myPrivateKey: ek,
                peerPublicKeyBytes: peerEK,
                sessionID: link.sessionID
            )
            link.cipher = SessionCipher(
                sessionID: link.sessionID,
                localRole: ProtocolConst.roleMac,
                macToLinuxKey: keys.macToLinux,
                linuxToMacKey: keys.linuxToMac
            )
            link.phase = .open
            register(link)
        } catch {
            log("lan handshake rejected: \(error)")
            drop(link)
        }
    }

    private func register(_ link: LANLink) {
        lock.lock()
        let previous = byDevice[link.deviceID]
        byDevice[link.deviceID] = link.id
        let old = previous.flatMap { links[$0] }
        lock.unlock()
        if let old, old.id != link.id {
            drop(old)
        }
        notifySessions()
    }

    private func publishEndpoints() {
        lock.lock()
        guard let port = listener?.port?.rawValue, port > 0 else {
            lock.unlock()
            return
        }
        let next = LANEndpoints(port: port, ips: lanIPv4Addresses())
        if next == lastEndpoints {
            lock.unlock()
            return
        }
        lastEndpoints = next
        let handler = endpointsHandler
        lock.unlock()
        handler?(next)
    }

    private func notifySessions() {
        lock.lock()
        let ids = Set(byDevice.keys)
        let handler = sessionsHandler
        lock.unlock()
        handler?(ids)
    }

    private func stillTracked(_ link: LANLink) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return links[link.id] != nil
    }

    private func drop(_ link: LANLink) {
        lock.lock()
        let known = links.removeValue(forKey: link.id) != nil
        if byDevice[link.deviceID] == link.id {
            byDevice[link.deviceID] = nil
        }
        lock.unlock()
        if known {
            link.connection.cancel()
            notifySessions()
        }
    }

    private func sendJSON(_ env: Envelope, on link: LANLink) {
        sendJSON([env], on: link)
    }

    private func sendJSON(_ envs: [Envelope], on link: LANLink) {
        var packet = Data()
        for env in envs {
            guard let raw = try? JSONEncoder().encode(env),
                  let frame = try? LANFrame.encode(raw) else { return }
            packet.append(frame)
        }
        link.connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            if error != nil {
                self?.drop(link)
            }
        })
    }

    private func log(_ message: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        fputs("[\(ts)] [LANServer] \(message)\n", stderr)
    }
}

private enum LANPhase {
    case idle
    case waitAuth
    case waitAck
    case open
}

private final class LANLink: @unchecked Sendable {
    let id = UUID()
    let connection: NWConnection
    var buffer = Data()
    var phase: LANPhase = .idle
    var nonce = Data()
    var sessionID = ""
    var ek: Curve25519.KeyAgreement.PrivateKey?
    var cipher: SessionCipher?
    var deviceID = ""

    init(connection: NWConnection) {
        self.connection = connection
    }
}

enum LANAuth {
    static func deviceID(
        from env: Envelope,
        pairID: String,
        keys: [String: Curve25519.Signing.PublicKey],
        now: Int64,
        nonce: Data
    ) -> String? {
        guard env.op == ProtocolConst.opAuthResponse,
              env.pair_id == pairID,
              let deviceID = env.device_id,
              let pub = keys[deviceID],
              let ts = env.ts,
              abs(now - ts) <= 60,
              let sig = env.sig,
              let sigData = Data(base64Encoded: sig),
              sigData.count == 64 else {
            return nil
        }
        let msg = IdentityKeyPair.buildAuthSignData(nonce: nonce, pairID: pairID, deviceID: deviceID, ts: ts)
        guard pub.isValidSignature(sigData, for: msg) else { return nil }
        return deviceID
    }
}

func lanIPv4Addresses() -> [String] {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0, let first = head else { return [] }
    defer { freeifaddrs(first) }
    var ips: [String] = []
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let current = cursor {
        let flags = Int32(current.pointee.ifa_flags)
        let address = current.pointee.ifa_addr
        cursor = current.pointee.ifa_next
        if flags & IFF_UP == 0 || flags & IFF_LOOPBACK != 0 { continue }
        guard let address, address.pointee.sa_family == UInt8(AF_INET) else { continue }
        var sin = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        let converted = withUnsafePointer(to: &sin) { ptr -> Bool in
            inet_ntop(AF_INET, UnsafeRawPointer(ptr), &buffer, socklen_t(INET_ADDRSTRLEN)) != nil
        }
        guard converted else { continue }
        let ip = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if ip.hasPrefix("127.") || ip.hasPrefix("169.254.") { continue }
        if !ips.contains(ip) { ips.append(ip) }
    }
    ips.sort()
    return ips
}
