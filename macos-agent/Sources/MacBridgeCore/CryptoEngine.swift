import CryptoKit
import Foundation

public enum CryptoEngineError: Error, Sendable, Equatable {
    case invalidKeyLength
    case invalidBase64
    case invalidSignature
    case invalidPairingCode
    case sessionMismatch
    case directionInvalid
    case replayDetected
    case ciphertextTooShort
    case decryptFailed
}

public struct IdentityKeyPair: Sendable {
    public let privateKey: Curve25519.Signing.PrivateKey
    public let publicKey: Curve25519.Signing.PublicKey

    public init() {
        let priv = Curve25519.Signing.PrivateKey()
        self.privateKey = priv
        self.publicKey = priv.publicKey
    }

    public init(seed: Data) throws {
        guard seed.count == 32 else { throw CryptoEngineError.invalidKeyLength }
        let priv = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        self.privateKey = priv
        self.publicKey = priv.publicKey
    }

    public var seedBase64: String {
        privateKey.rawRepresentation.base64EncodedString()
    }

    public var publicBase64: String {
        publicKey.rawRepresentation.base64EncodedString()
    }

    public var deviceID: String {
        Self.deviceID(fromPublicKey: publicKey.rawRepresentation)
    }

    public static func deviceID(fromPublicKey pubRaw: Data) -> String {
        let digest = SHA256.hash(data: pubRaw)
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    public static func parsePublicKey(base64: String) throws -> Curve25519.Signing.PublicKey {
        guard let raw = Data(base64Encoded: base64) else {
            throw CryptoEngineError.invalidBase64
        }
        guard raw.count == 32 else {
            throw CryptoEngineError.invalidKeyLength
        }
        return try Curve25519.Signing.PublicKey(rawRepresentation: raw)
    }

    public static func pairFingerprint(pubA: Data, pubB: Data) -> String {
        let (first, second): (Data, Data)
        if pubA.lexicographicallyPrecedes(pubB) {
            (first, second) = (pubA, pubB)
        } else {
            (first, second) = (pubB, pubA)
        }
        var hasher = SHA256()
        hasher.update(data: first)
        hasher.update(data: second)
        let digest = Array(hasher.finalize())
        let val = (UInt32(digest[0]) << 24)
            | (UInt32(digest[1]) << 16)
            | (UInt32(digest[2]) << 8)
            | UInt32(digest[3])
        let code = val % 1_000_000
        return String(format: "%03u-%03u", code / 1000, code % 1000)
    }

    public static func buildAuthSignData(nonce: Data, pairID: String, deviceID: String, ts: Int64) -> Data {
        var data = Data(ProtocolConst.authDomainPrefix.utf8)
        data.append(nonce)
        data.append(Data("\(pairID)\n\(deviceID)\n\(ts)".utf8))
        return data
    }

    /// 局域网配对请求的签名原文：域前缀加挑战 nonce。时间戳另查，不写进原文。
    public static func pairRequestSignData(nonce: Data) -> Data {
        var data = Data("macbridge-pair-req-v1\n".utf8)
        data.append(nonce)
        return data
    }

    /// Mac 回复 pair_pending 时，对同一 nonce 和 Linux 设备号签名。
    public static func pairPendingSignData(nonce: Data, linuxDeviceID: String) -> Data {
        var data = Data("macbridge-pair-pending-v1\n".utf8)
        data.append(nonce)
        data.append(Data(linuxDeviceID.utf8))
        return data
    }

    public func signPairRequest(nonce: Data) throws -> String {
        let sig = try privateKey.signature(for: Self.pairRequestSignData(nonce: nonce))
        return sig.base64EncodedString()
    }

    public static func verifyPairRequest(pub: Curve25519.Signing.PublicKey, nonce: Data, sigBase64: String) throws {
        try verifyDetached(pub: pub, message: pairRequestSignData(nonce: nonce), sigBase64: sigBase64)
    }

    public func signPairPending(nonce: Data, linuxDeviceID: String) throws -> String {
        let sig = try privateKey.signature(for: Self.pairPendingSignData(nonce: nonce, linuxDeviceID: linuxDeviceID))
        return sig.base64EncodedString()
    }

    public static func verifyPairPending(pub: Curve25519.Signing.PublicKey, nonce: Data, linuxDeviceID: String, sigBase64: String) throws {
        try verifyDetached(pub: pub, message: pairPendingSignData(nonce: nonce, linuxDeviceID: linuxDeviceID), sigBase64: sigBase64)
    }

    private static func verifyDetached(pub: Curve25519.Signing.PublicKey, message: Data, sigBase64: String) throws {
        guard let sig = Data(base64Encoded: sigBase64), sig.count == 64 else {
            throw CryptoEngineError.invalidSignature
        }
        guard pub.isValidSignature(sig, for: message) else {
            throw CryptoEngineError.invalidSignature
        }
    }

    public func signAuthChallenge(nonce: Data, pairID: String, ts: Int64) throws -> String {
        let msg = Self.buildAuthSignData(nonce: nonce, pairID: pairID, deviceID: deviceID, ts: ts)
        let sig = try privateKey.signature(for: msg)
        return sig.base64EncodedString()
    }

    public static func buildHandshakeSignData(sessionID: String, role: String, ekPub: Data) -> Data {
        var data = Data(ProtocolConst.handshakeDomainPrefix.utf8)
        data.append(Data("\(sessionID)\n\(role)\n".utf8))
        data.append(ekPub)
        return data
    }

    public func signHandshake(sessionID: String, role: String, ekPub: Data) throws -> String {
        let msg = Self.buildHandshakeSignData(sessionID: sessionID, role: role, ekPub: ekPub)
        let sig = try privateKey.signature(for: msg)
        return sig.base64EncodedString()
    }

    public static func verifyHandshake(
        peerPub: Curve25519.Signing.PublicKey,
        sessionID: String,
        role: String,
        ekPub: Data,
        sigBase64: String
    ) throws {
        guard let sig = Data(base64Encoded: sigBase64), sig.count == 64 else {
            throw CryptoEngineError.invalidSignature
        }
        let msg = buildHandshakeSignData(sessionID: sessionID, role: role, ekPub: ekPub)
        guard peerPub.isValidSignature(sig, for: msg) else {
            throw CryptoEngineError.invalidSignature
        }
    }
}

public enum KeyDerivation {
    private static let infoMacToLinux = Data(ProtocolConst.hkdfInfoMacToLinux.utf8)
    private static let infoLinuxToMac = Data(ProtocolConst.hkdfInfoLinuxToMac.utf8)

    public static func deriveSessionKeys(
        myPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        peerPublicKeyBytes: Data,
        sessionID: String
    ) throws -> (macToLinux: SymmetricKey, linuxToMac: SymmetricKey) {
        let peerPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicKeyBytes)
        let shared = try myPrivateKey.sharedSecretFromKeyAgreement(with: peerPub)
        let salt = Data(sessionID.utf8)

        let kM2L = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: infoMacToLinux,
            outputByteCount: 32
        )
        let kL2M = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: infoLinuxToMac,
            outputByteCount: 32
        )
        return (kM2L, kL2M)
    }

    public static func buildNonce(seq: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = Data(repeating: 0, count: 12)
        var be = seq.bigEndian
        withUnsafeBytes(of: &be) { ptr in
            bytes.replaceSubrange(4..<12, with: ptr)
        }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    public static func buildAAD(sessionID: String, dir: String, seq: UInt64) -> Data {
        Data("\(ProtocolConst.aadPrefix)|\(sessionID)|\(dir)|\(seq)".utf8)
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// 线程安全的 E2EE 会话加解密器（ChaCha20-Poly1305 + 严格递增序号防重放）。
public final class SessionCipher: @unchecked Sendable {
    public let sessionID: String
    private let sendDir: String
    private let recvDir: String
    private let sendKey: SymmetricKey
    private let recvKey: SymmetricKey

    private let lock = NSLock()
    private var sendSeq: UInt64 = 0
    private var lastRecvSeq: UInt64 = 0

    public init(
        sessionID: String,
        localRole: String,
        macToLinuxKey: SymmetricKey,
        linuxToMacKey: SymmetricKey
    ) {
        self.sessionID = sessionID
        if localRole == ProtocolConst.roleMac {
            self.sendDir = ProtocolConst.dirMacToLinux
            self.recvDir = ProtocolConst.dirLinuxToMac
            self.sendKey = macToLinuxKey
            self.recvKey = linuxToMacKey
        } else {
            self.sendDir = ProtocolConst.dirLinuxToMac
            self.recvDir = ProtocolConst.dirMacToLinux
            self.sendKey = linuxToMacKey
            self.recvKey = macToLinuxKey
        }
    }

    public func seal(_ plaintext: Data) throws -> Envelope {
        lock.lock()
        sendSeq += 1
        let seq = sendSeq
        lock.unlock()

        let nonce = try KeyDerivation.buildNonce(seq: seq)
        let aad = KeyDerivation.buildAAD(sessionID: sessionID, dir: sendDir, seq: seq)
        let box = try ChaChaPoly.seal(plaintext, using: sendKey, nonce: nonce, authenticating: aad)
        var combined = Data(capacity: box.ciphertext.count + box.tag.count)
        combined.append(box.ciphertext)
        combined.append(box.tag)

        return Envelope(
            v: ProtocolConst.version,
            op: ProtocolConst.opRelayData,
            session_id: sessionID,
            dir: sendDir,
            seq: seq,
            ciphertext: combined.base64EncodedString()
        )
    }

    public func open(_ env: Envelope) throws -> Data {
        guard env.session_id == sessionID else {
            throw CryptoEngineError.sessionMismatch
        }
        guard env.dir == recvDir else {
            throw CryptoEngineError.directionInvalid
        }
        guard let seq = env.seq, seq > 0 else {
            throw CryptoEngineError.replayDetected
        }
        guard let ctB64 = env.ciphertext, let combined = Data(base64Encoded: ctB64) else {
            throw CryptoEngineError.invalidBase64
        }
        guard combined.count >= 16 else {
            throw CryptoEngineError.ciphertextTooShort
        }

        lock.lock()
        defer { lock.unlock() }

        guard seq > lastRecvSeq else {
            throw CryptoEngineError.replayDetected
        }

        let ct = combined.prefix(combined.count - 16)
        let tag = combined.suffix(16)
        let nonce = try KeyDerivation.buildNonce(seq: seq)
        let aad = KeyDerivation.buildAAD(sessionID: sessionID, dir: recvDir, seq: seq)
        let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
        let plaintext: Data
        do {
            plaintext = try ChaChaPoly.open(box, using: recvKey, authenticating: aad)
        } catch {
            throw CryptoEngineError.decryptFailed
        }
        lastRecvSeq = seq
        return plaintext
    }

    /// 与 seal 使用同一套 nonce 和 AAD，但密文放进二进制帧，不再做 Base64。
    public func sealBinary(_ plaintext: Data, to: String?, deviceID: String?) throws -> Data {
        lock.lock()
        sendSeq += 1
        let seq = sendSeq
        let dir = sendDir
        lock.unlock()

        let nonce = try KeyDerivation.buildNonce(seq: seq)
        let aad = KeyDerivation.buildAAD(sessionID: sessionID, dir: dir, seq: seq)
        let box = try ChaChaPoly.seal(plaintext, using: sendKey, nonce: nonce, authenticating: aad)
        var combined = Data(capacity: box.ciphertext.count + box.tag.count)
        combined.append(box.ciphertext)
        combined.append(box.tag)
        let header = BinaryFrame.RouteHeader(
            to: (to?.isEmpty == false) ? to : nil,
            device_id: (deviceID?.isEmpty == false) ? deviceID : nil,
            session_id: sessionID,
            dir: dir,
            seq: seq
        )
        return try BinaryFrame.encode(header: header, ciphertext: combined)
    }

    public func openBinary(_ frame: Data) throws -> Data {
        let (header, combined) = try BinaryFrame.decode(frame)
        guard header.session_id == sessionID else { throw CryptoEngineError.sessionMismatch }
        guard header.dir == recvDir else { throw CryptoEngineError.directionInvalid }
        guard header.seq > 0, combined.count >= 16 else { throw CryptoEngineError.replayDetected }

        lock.lock()
        defer { lock.unlock() }
        guard header.seq > lastRecvSeq else { throw CryptoEngineError.replayDetected }

        let ct = combined.prefix(combined.count - 16)
        let tag = combined.suffix(16)
        let nonce = try KeyDerivation.buildNonce(seq: header.seq)
        let aad = KeyDerivation.buildAAD(sessionID: sessionID, dir: recvDir, seq: header.seq)
        let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
        let plaintext: Data
        do {
            plaintext = try ChaChaPoly.open(box, using: recvKey, authenticating: aad)
        } catch {
            throw CryptoEngineError.decryptFailed
        }
        lastRecvSeq = header.seq
        return plaintext
    }
}
