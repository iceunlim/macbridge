import Foundation
import Testing
@testable import MacBridgeCore

private func sampleConfig(peer: String) -> AgentConfig {
    var config = AgentConfig(
        relay_url: "wss://sync.example/ws",
        pair_id: "default",
        peer_pub: peer
    )
    config.enable_clipboard = false
    config.enable_sms = false
    config.max_clip_bytes = 1234
    config.ignored_apps = ["com.example.keep"]
    config.otp_patterns = ["token: ([A-Z0-9]{6})"]
    return config
}

@Test func firstLinuxPeerCreatesAConfig() throws {
    let local = IdentityKeyPair()
    let peer = IdentityKeyPair()
    let (config, fingerprint) = try AgentConfig.mergingLinuxPeer(
        existing: nil,
        relayURL: "wss://sync.example/ws",
        pairID: "home",
        peerPub: peer.publicBase64,
        localPublicKey: local.publicKey.rawRepresentation
    )
    #expect(config.relay_url == "wss://sync.example/ws")
    #expect(config.pair_id == "home")
    #expect(config.peer_pub == peer.publicBase64)
    #expect(config.linux_pubs.isEmpty)
    #expect(fingerprint == IdentityKeyPair.pairFingerprint(
        pubA: local.publicKey.rawRepresentation,
        pubB: peer.publicKey.rawRepresentation
    ))
}

@Test func secondLinuxPeerIsAppendedWithoutReplacingSettings() throws {
    let local = IdentityKeyPair()
    let first = IdentityKeyPair()
    let second = IdentityKeyPair()
    let existing = sampleConfig(peer: first.publicBase64)
    let (config, fingerprint) = try AgentConfig.mergingLinuxPeer(
        existing: existing,
        relayURL: existing.relay_url,
        pairID: existing.pair_id,
        peerPub: second.publicBase64,
        localPublicKey: local.publicKey.rawRepresentation
    )
    #expect(config.peer_pub == first.publicBase64)
    #expect(config.linux_pubs == [second.publicBase64])
    #expect(config.enable_clipboard == false)
    #expect(config.enable_sms == false)
    #expect(config.max_clip_bytes == 1234)
    #expect(config.ignored_apps == ["com.example.keep"])
    #expect(config.otp_patterns == ["token: ([A-Z0-9]{6})"])
    #expect(fingerprint == IdentityKeyPair.pairFingerprint(
        pubA: local.publicKey.rawRepresentation,
        pubB: second.publicKey.rawRepresentation
    ))
    #expect(config.peer_pub != second.publicBase64)
}

@Test func repeatedLinuxPublicKeyIsNotStoredTwice() throws {
    let local = IdentityKeyPair()
    let first = IdentityKeyPair()
    let second = IdentityKeyPair()
    let existing = sampleConfig(peer: first.publicBase64)
    let (once, _) = try AgentConfig.mergingLinuxPeer(
        existing: existing,
        relayURL: existing.relay_url,
        pairID: existing.pair_id,
        peerPub: second.publicBase64,
        localPublicKey: local.publicKey.rawRepresentation
    )
    let (again, _) = try AgentConfig.mergingLinuxPeer(
        existing: once,
        relayURL: once.relay_url,
        pairID: once.pair_id,
        peerPub: second.publicBase64,
        localPublicKey: local.publicKey.rawRepresentation
    )
    let (sameAsFirst, _) = try AgentConfig.mergingLinuxPeer(
        existing: again,
        relayURL: again.relay_url,
        pairID: again.pair_id,
        peerPub: first.publicBase64,
        localPublicKey: local.publicKey.rawRepresentation
    )
    #expect(again.linux_pubs == [second.publicBase64])
    #expect(sameAsFirst.peer_pub == first.publicBase64)
    #expect(sameAsFirst.linux_pubs == [second.publicBase64])
    #expect(sameAsFirst.max_clip_bytes == 1234)
}

@Test func differentRelayReplacesTheSavedPairing() throws {
    let local = IdentityKeyPair()
    let first = IdentityKeyPair()
    let second = IdentityKeyPair()
    let existing = sampleConfig(peer: first.publicBase64)
    let (byRelay, _) = try AgentConfig.mergingLinuxPeer(
        existing: existing,
        relayURL: "wss://other.example/ws",
        pairID: existing.pair_id,
        peerPub: second.publicBase64,
        localPublicKey: local.publicKey.rawRepresentation
    )
    #expect(byRelay.relay_url == "wss://other.example/ws")
    #expect(byRelay.peer_pub == second.publicBase64)
    #expect(byRelay.linux_pubs.isEmpty)
    #expect(byRelay.enable_sms == true)
    #expect(byRelay.max_clip_bytes == ProtocolConst.maxClipboardBytes)

    let (byPair, _) = try AgentConfig.mergingLinuxPeer(
        existing: existing,
        relayURL: existing.relay_url,
        pairID: "other",
        peerPub: second.publicBase64,
        localPublicKey: local.publicKey.rawRepresentation
    )
    #expect(byPair.pair_id == "other")
    #expect(byPair.peer_pub == second.publicBase64)
    #expect(byPair.linux_pubs.isEmpty)
    #expect(byPair.ignored_apps == AgentConfig.defaultIgnoredApps)
}

@Test func newLinuxKeyIsValidatedBeforeItCanBeSaved() {
    let local = Data(repeating: 7, count: 32)
    #expect(throws: CryptoEngineError.invalidBase64) {
        try AgentConfig.mergingLinuxPeer(
            existing: nil,
            relayURL: "wss://sync.example/ws",
            pairID: "default",
            peerPub: "%%%",
            localPublicKey: local
        )
    }
    let short = Data(repeating: 1, count: 16).base64EncodedString()
    #expect(throws: CryptoEngineError.invalidKeyLength) {
        try AgentConfig.mergingLinuxPeer(
            existing: nil,
            relayURL: "wss://sync.example/ws",
            pairID: "default",
            peerPub: short,
            localPublicKey: local
        )
    }
}

@Test func pairingCodeRoleMustBeLinux() {
    #expect(AgentConfig.isLinuxPairingRole(ProtocolConst.roleLinux))
    #expect(!AgentConfig.isLinuxPairingRole(ProtocolConst.roleMac))
    #expect(!AgentConfig.isLinuxPairingRole(""))
}
