import CryptoKit
import Foundation
import Testing
@testable import MacBridgeCore

struct CrossLangVector: Decodable {
    let session_id: String
    let pair_id: String
    let auth_nonce_b64: String
    let auth_ts: Int64
    let mac_ik_seed_b64: String
    let mac_ik_pub_b64: String
    let mac_device_id: String
    let mac_auth_sig_b64: String
    let linux_ik_seed_b64: String
    let linux_ik_pub_b64: String
    let linux_device_id: String
    let pair_fingerprint: String
    let mac_ek_priv_b64: String
    let mac_ek_pub_b64: String
    let mac_hs_sig_b64: String
    let linux_ek_priv_b64: String
    let linux_ek_pub_b64: String
    let linux_hs_sig_b64: String
    let shared_secret_b64: String
    let key_mac_to_linux_b64: String
    let key_linux_to_mac_b64: String
    let plaintext_utf8: String
    let seq: UInt64
    let mac_to_linux_ct_b64: String
    let linux_to_mac_ct_b64: String
    let encoded_pair_bundle: String
}

@Test func swiftAndGoCryptoVectorsAreByteForByteIdentical() throws {
    let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let vectorURL = testsDir
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // macos-agent
        .deletingLastPathComponent() // repo root
        .appendingPathComponent("proto/crypto_vectors.json")

    let raw = try Data(contentsOf: vectorURL)
    let vec = try JSONDecoder().decode(CrossLangVector.self, from: raw)

    // 1. Identity keys & device IDs
    let macSeed = try #require(Data(base64Encoded: vec.mac_ik_seed_b64))
    let linuxSeed = try #require(Data(base64Encoded: vec.linux_ik_seed_b64))
    let macID = try IdentityKeyPair(seed: macSeed)
    let linuxID = try IdentityKeyPair(seed: linuxSeed)

    #expect(macID.publicBase64 == vec.mac_ik_pub_b64)
    #expect(macID.deviceID == vec.mac_device_id)
    #expect(linuxID.publicBase64 == vec.linux_ik_pub_b64)
    #expect(linuxID.deviceID == vec.linux_device_id)

    // 2. Symmetric pair fingerprint
    let fp1 = IdentityKeyPair.pairFingerprint(pubA: macID.publicKey.rawRepresentation, pubB: linuxID.publicKey.rawRepresentation)
    let fp2 = IdentityKeyPair.pairFingerprint(pubA: linuxID.publicKey.rawRepresentation, pubB: macID.publicKey.rawRepresentation)
    #expect(fp1 == vec.pair_fingerprint)
    #expect(fp2 == vec.pair_fingerprint)

    // 3. Relay challenge signature (verify Go's signature AND self-verify Swift's hedged Ed25519 signature)
    let nonce = try #require(Data(base64Encoded: vec.auth_nonce_b64))
    let goAuthSig = try #require(Data(base64Encoded: vec.mac_auth_sig_b64))
    let authMsg = IdentityKeyPair.buildAuthSignData(nonce: nonce, pairID: vec.pair_id, deviceID: vec.mac_device_id, ts: vec.auth_ts)
    #expect(macID.publicKey.isValidSignature(goAuthSig, for: authMsg))

    let swiftAuthSig = try macID.signAuthChallenge(nonce: nonce, pairID: vec.pair_id, ts: vec.auth_ts)
    let swiftAuthSigRaw = try #require(Data(base64Encoded: swiftAuthSig))
    #expect(macID.publicKey.isValidSignature(swiftAuthSigRaw, for: authMsg))

    // 4. X25519 Ephemeral keys & handshake signatures
    let macEKPrivRaw = try #require(Data(base64Encoded: vec.mac_ek_priv_b64))
    let linuxEKPrivRaw = try #require(Data(base64Encoded: vec.linux_ek_priv_b64))
    let macEK = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: macEKPrivRaw)
    let linuxEK = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: linuxEKPrivRaw)

    #expect(macEK.publicKey.rawRepresentation.base64EncodedString() == vec.mac_ek_pub_b64)
    #expect(linuxEK.publicKey.rawRepresentation.base64EncodedString() == vec.linux_ek_pub_b64)

    try IdentityKeyPair.verifyHandshake(
        peerPub: macID.publicKey,
        sessionID: vec.session_id,
        role: ProtocolConst.roleMac,
        ekPub: macEK.publicKey.rawRepresentation,
        sigBase64: vec.mac_hs_sig_b64
    )
    let swiftMacHSSig = try macID.signHandshake(sessionID: vec.session_id, role: ProtocolConst.roleMac, ekPub: macEK.publicKey.rawRepresentation)
    try IdentityKeyPair.verifyHandshake(
        peerPub: macID.publicKey,
        sessionID: vec.session_id,
        role: ProtocolConst.roleMac,
        ekPub: macEK.publicKey.rawRepresentation,
        sigBase64: swiftMacHSSig
    )
    try IdentityKeyPair.verifyHandshake(
        peerPub: linuxID.publicKey,
        sessionID: vec.session_id,
        role: ProtocolConst.roleLinux,
        ekPub: linuxEK.publicKey.rawRepresentation,
        sigBase64: vec.linux_hs_sig_b64
    )

    // 5. HKDF-SHA256 derived directional session keys
    let keys = try KeyDerivation.deriveSessionKeys(
        myPrivateKey: macEK,
        peerPublicKeyBytes: linuxEK.publicKey.rawRepresentation,
        sessionID: vec.session_id
    )
    let kM2LBytes = keys.macToLinux.withUnsafeBytes { Data($0) }
    let kL2MBytes = keys.linuxToMac.withUnsafeBytes { Data($0) }
    #expect(kM2LBytes.base64EncodedString() == vec.key_mac_to_linux_b64)
    #expect(kL2MBytes.base64EncodedString() == vec.key_linux_to_mac_b64)

    // 6. ChaCha20-Poly1305 encryption & cross-decryption with Go ciphertext
    let macCipher = SessionCipher(
        sessionID: vec.session_id,
        localRole: ProtocolConst.roleMac,
        macToLinuxKey: keys.macToLinux,
        linuxToMacKey: keys.linuxToMac
    )
    let plainData = Data(vec.plaintext_utf8.utf8)
    let sealedM2L = try macCipher.seal(plainData)
    #expect(sealedM2L.ciphertext == vec.mac_to_linux_ct_b64)

    let fromLinuxEnv = Envelope(
        op: ProtocolConst.opRelayData,
        session_id: vec.session_id,
        dir: ProtocolConst.dirLinuxToMac,
        seq: vec.seq,
        ciphertext: vec.linux_to_mac_ct_b64
    )
    let decrypted = try macCipher.open(fromLinuxEnv)
    #expect(String(data: decrypted, encoding: .utf8) == vec.plaintext_utf8)

    // 7. Replay rejection
    #expect(throws: CryptoEngineError.replayDetected) {
        _ = try macCipher.open(fromLinuxEnv)
    }

    // 8. PairBundle interop
    let decodedPair = try PairBundle.decodePairingString(vec.encoded_pair_bundle)
    #expect(decodedPair.pair_id == vec.pair_id)
    #expect(decodedPair.peer_pub == vec.mac_ik_pub_b64)
}
