import CryptoKit
import Foundation
import Network
import Testing
@testable import MacBridgeCore

@Test func lanFrameRoundTripsAndRejectsIllegalLengths() throws {
    let json = Data(#"{"v":1,"op":"lan_ping"}"#.utf8)
    let binary = Data([ProtocolConst.binaryFrameVersion]) + Data(repeating: 0x11, count: 20)
    var buffer = Data()
    buffer.append(try LANFrame.encode(json))
    buffer.append(try LANFrame.encode(binary))
    let first = try #require(try LANFrame.pop(&buffer))
    let second = try #require(try LANFrame.pop(&buffer))
    #expect(first == json)
    #expect(first.first == UInt8(ascii: "{"))
    #expect(second == binary)
    #expect(second.first == ProtocolConst.binaryFrameVersion)
    #expect(try LANFrame.pop(&buffer) == nil)

    var huge = Data([0x04, 0x00, 0x00, 0x01])
    #expect(throws: BinaryFrameError.invalidFrame) {
        _ = try LANFrame.pop(&huge)
    }
    var zero = Data([0, 0, 0, 0])
    #expect(throws: BinaryFrameError.invalidFrame) {
        _ = try LANFrame.pop(&zero)
    }
}

@Test func clipPlanFollowsThresholdAndCap() {
    let relay = ProtocolConst.maxClipboardBytes
    let lan = ProtocolConst.defaultLANMaxClipBytes
    #expect(ClipPlan.decide(size: relay, onLAN: false, relayCap: relay, lanCap: lan) == .eager)
    #expect(ClipPlan.decide(size: relay + 1, onLAN: false, relayCap: relay, lanCap: lan) == .drop)
    #expect(ClipPlan.decide(size: lan, onLAN: true, relayCap: relay, lanCap: lan) == .eager)
    #expect(ClipPlan.decide(size: lan + 1, onLAN: true, relayCap: relay, lanCap: lan) == .drop)
    let frame = ProtocolConst.maxLANFrameBytes - 1024 * 1024
    #expect(ClipPlan.decide(size: frame, onLAN: true, relayCap: relay, lanCap: 80 * 1024 * 1024) == .eager)
    #expect(ClipPlan.decide(size: frame + 1, onLAN: true, relayCap: relay, lanCap: 80 * 1024 * 1024) == .drop)
    #expect(ClipPlan.decide(size: 0, onLAN: true, relayCap: relay, lanCap: lan) == .drop)
    #expect(ClipPlan.extractCap(onLAN: false, relayCap: 1024, lanCap: 4096) == 1024)
    #expect(ClipPlan.extractCap(onLAN: true, relayCap: 1024, lanCap: 4096) == 4096)
}

@Test func routerSendsEachDeviceOnce() {
    let router = SessionRouter()
    let recorder = DeliveryRecorder()
    router.bind(
        lanDevices: { ["a"] },
        relayDevices: { ["a", "b"] },
        sendLAN: { _, _, id in
            recorder.addLAN(id)
            return id == "a"
        },
        sendRelay: { _, _, id in
            recorder.addRelay(id)
            return true
        }
    )
    let payload = Payload(type: ProtocolConst.msgTypeClipboard)
    let sent = router.deliver(payload: payload, body: Data([1]))
    #expect(sent.lan == ["a"])
    #expect(sent.relay == ["b"])
    #expect(recorder.lan == ["a"])
    #expect(recorder.relay == ["b"])
}

private final class DeliveryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var lanIDs: [String] = []
    private var relayIDs: [String] = []
    func addLAN(_ id: String) {
        lock.lock()
        lanIDs.append(id)
        lock.unlock()
    }
    func addRelay(_ id: String) {
        lock.lock()
        relayIDs.append(id)
        lock.unlock()
    }
    var lan: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lanIDs
    }
    var relay: [String] {
        lock.lock()
        defer { lock.unlock() }
        return relayIDs
    }
}

@Test func lanAuthRejectsWrongPairAndStaleTimestamp() throws {
    let linux = IdentityKeyPair()
    let nonce = Data(repeating: 7, count: 32)
    let now = Int64(Date().timeIntervalSince1970)
    let deviceID = linux.deviceID
    let sig = try linux.signAuthChallenge(nonce: nonce, pairID: "pair", ts: now)
    let keys = [deviceID: linux.publicKey]
    let ok = Envelope(
        op: ProtocolConst.opAuthResponse,
        pair_id: "pair",
        device_id: deviceID,
        ts: now,
        sig: sig
    )
    #expect(LANAuth.deviceID(from: ok, pairID: "pair", keys: keys, now: now, nonce: nonce) == deviceID)
    #expect(LANAuth.deviceID(from: ok, pairID: "other", keys: keys, now: now, nonce: nonce) == nil)
    let stale = Envelope(
        op: ProtocolConst.opAuthResponse,
        pair_id: "pair",
        device_id: deviceID,
        ts: now - 120,
        sig: sig
    )
    #expect(LANAuth.deviceID(from: stale, pairID: "pair", keys: keys, now: now, nonce: nonce) == nil)
}

@Test func lanServerCompletesHandshakeAndCarriesOnePayload() throws {
    let mac = IdentityKeyPair()
    let linux = IdentityKeyPair()
    let received = LockedData()
    let endpoints = LockedBox<LANEndpoints?>(nil)
    let readyDevice = LockedBox("")
    let server = try LANServer(
        pairID: "pair-lan",
        identity: mac,
        pinnedLinuxKeys: [linux.publicBase64],
        onPayload: { payload, body, _ in
            if payload.type == ProtocolConst.msgTypeClipboard {
                received.set(body)
            }
        }
    )
    server.setEndpointsHandler { endpoints.set($0) }
    server.setSessionReadyHandler { readyDevice.set($0) }
    try server.start()
    defer { server.stop() }
    let port = try waitForPort(endpoints)
    let client = NWTestClient(host: "127.0.0.1", port: port)
    try client.connect()
    let challenge = try client.readJSON()
    #expect(challenge.op == ProtocolConst.opAuthChallenge)
    let nonce = try #require(Data(base64Encoded: challenge.nonce ?? ""))
    let ts = Int64(Date().timeIntervalSince1970)
    try client.writeJSON(Envelope(
        op: ProtocolConst.opAuthResponse,
        pair_id: "pair-lan",
        device_id: linux.deviceID,
        ts: ts,
        sig: try linux.signAuthChallenge(nonce: nonce, pairID: "pair-lan", ts: ts)
    ))
    let ok = try client.readJSON()
    let hello = try client.readJSON()
    #expect(ok.op == ProtocolConst.opAuthOK)
    #expect(hello.op == ProtocolConst.opE2EEHello)
    let sessionID = try #require(hello.session_id)
    let macEK = try #require(Data(base64Encoded: hello.ek_pub ?? ""))
    try IdentityKeyPair.verifyHandshake(
        peerPub: mac.publicKey,
        sessionID: sessionID,
        role: ProtocolConst.roleMac,
        ekPub: macEK,
        sigBase64: try #require(hello.sig)
    )
    let ek = Curve25519.KeyAgreement.PrivateKey()
    let keys = try KeyDerivation.deriveSessionKeys(myPrivateKey: ek, peerPublicKeyBytes: macEK, sessionID: sessionID)
    let cipher = SessionCipher(
        sessionID: sessionID,
        localRole: ProtocolConst.roleLinux,
        macToLinuxKey: keys.macToLinux,
        linuxToMacKey: keys.linuxToMac
    )
    try client.writeJSON(Envelope(
        op: ProtocolConst.opE2EEHelloAck,
        device_id: linux.deviceID,
        role: ProtocolConst.roleLinux,
        sig: try linux.signHandshake(sessionID: sessionID, role: ProtocolConst.roleLinux, ekPub: ek.publicKey.rawRepresentation),
        session_id: sessionID,
        ek_pub: ek.publicKey.rawRepresentation.base64EncodedString()
    ))
    let deadline = Date().addingTimeInterval(2)
    while !server.hasSession(deviceID: linux.deviceID), Date() < deadline {
        Thread.sleep(forTimeInterval: 0.02)
    }
    #expect(server.hasSession(deviceID: linux.deviceID))
    #expect(readyDevice.get() == linux.deviceID)
    #expect(server.listeningPort() == port)

    try client.writeJSON(Envelope(op: ProtocolConst.opLANPing))
    let pong = try client.readJSON()
    #expect(pong.op == ProtocolConst.opLANPong)

    let body = Data("lan-clipboard".utf8)
    let inner = try BinaryInner.encode(payload: Payload(
        type: ProtocolConst.msgTypeClipboard,
        clipboard: ClipboardSync(origin_device_id: linux.deviceID, mime: ProtocolConst.mimeClipboardPlain, sha256: KeyDerivation.sha256Hex(body))
    ), body: body)
    try client.writeFrame(try cipher.sealBinary(inner, to: nil, deviceID: linux.deviceID))
    let got = try received.wait(timeout: 2)
    #expect(got == body)

    let sent = server.sendPayload(Payload(
        type: ProtocolConst.msgTypeClipboard,
        clipboard: ClipboardSync(origin_device_id: mac.deviceID, mime: ProtocolConst.mimeClipboardPlain, sha256: KeyDerivation.sha256Hex(Data("m".utf8)))
    ), body: Data("m".utf8), onlyDeviceID: linux.deviceID)
    #expect(sent == [linux.deviceID])
    let frame = try client.readFrame()
    #expect(frame.first == ProtocolConst.binaryFrameVersion)
    let plain = try cipher.openBinary(frame)
    let (_, reply) = try BinaryInner.decode(plain)
    #expect(reply == Data("m".utf8))
}

@Test func lanAdvertisedNameKeepsWholeCharactersWithin48Bytes() {
    #expect(LANAdvertisedName(from: "  ") == "Mac")
    #expect(LANAdvertisedName(from: String(repeating: "a", count: 60)).utf8.count == 48)
    let han = String(repeating: "你", count: 17)
    let clipped = LANAdvertisedName(from: han)
    #expect(clipped.utf8.count == 48)
    #expect(clipped == String(repeating: "你", count: 16))
}

@Test func lanServerPairsAfterTheUserAllowsAndThenAcceptsTheSession() throws {
    let mac = IdentityKeyPair()
    let linux = IdentityKeyPair()
    let seen = LockedBox(LANPairRequest(deviceID: "", pairID: "", peerPub: "", peerName: "", fingerprint: ""))
    let server = try LANServer(pairID: "default", identity: mac, pinnedLinuxKeys: [], onPayload: { _, _, _ in })
    server.setPairRequestHandler { request, respond in
        seen.set(request)
        try? server.updatePinnedKeys([linux.publicBase64])
        respond(true)
    }
    try server.start()
    defer { server.stop() }
    let port = try waitForListeningPort(server)
    let client = NWTestClient(host: "127.0.0.1", port: port)
    try client.connect()
    let challenge = try client.readJSON()
    let nonce = try #require(Data(base64Encoded: challenge.nonce ?? ""))
    let ts = Int64(Date().timeIntervalSince1970)
    try client.writeJSON(Envelope(
        op: ProtocolConst.opPairRequest,
        pair_id: "default",
        device_id: linux.deviceID,
        ts: ts,
        sig: try linux.signPairRequest(nonce: nonce),
        peer_pub: linux.publicBase64,
        peer_name: "fedora-thinkpad"
    ))
    let pending = try client.readJSON()
    #expect(pending.op == ProtocolConst.opPairPending)
    #expect(pending.device_id == mac.deviceID)
    #expect(pending.peer_pub == mac.publicBase64)
    try IdentityKeyPair.verifyPairPending(
        pub: mac.publicKey,
        nonce: nonce,
        linuxDeviceID: linux.deviceID,
        sigBase64: try #require(pending.sig)
    )
    let response = try client.readJSON()
    #expect(response.approved == true)
    let request = seen.get()
    #expect(request.peerName == "fedora-thinkpad")
    #expect(request.fingerprint == IdentityKeyPair.pairFingerprint(
        pubA: mac.publicKey.rawRepresentation,
        pubB: linux.publicKey.rawRepresentation
    ))

    let again = NWTestClient(host: "127.0.0.1", port: port)
    try again.connect()
    let nextChallenge = try again.readJSON()
    let nextNonce = try #require(Data(base64Encoded: nextChallenge.nonce ?? ""))
    let authTS = Int64(Date().timeIntervalSince1970)
    try again.writeJSON(Envelope(
        op: ProtocolConst.opAuthResponse,
        pair_id: "default",
        device_id: linux.deviceID,
        ts: authTS,
        sig: try linux.signAuthChallenge(nonce: nextNonce, pairID: "default", ts: authTS)
    ))
    let ok = try again.readJSON()
    #expect(ok.op == ProtocolConst.opAuthOK)
}

@Test func lanServerRejectsPairingAndTimesOut() throws {
    let mac = IdentityKeyPair()
    let linux = IdentityKeyPair()
    let server = try LANServer(pairID: "default", identity: mac, pinnedLinuxKeys: [], onPayload: { _, _, _ in })
    server.setPairRequestHandler { _, respond in
        respond(false)
    }
    try server.start()
    defer { server.stop() }
    let port = try waitForListeningPort(server)
    let client = NWTestClient(host: "127.0.0.1", port: port)
    try client.connect()
    let challenge = try client.readJSON()
    let nonce = try #require(Data(base64Encoded: challenge.nonce ?? ""))
    try client.writeJSON(Envelope(
        op: ProtocolConst.opPairRequest,
        device_id: linux.deviceID,
        ts: Int64(Date().timeIntervalSince1970),
        sig: try linux.signPairRequest(nonce: nonce),
        peer_pub: linux.publicBase64,
        peer_name: "laptop"
    ))
    _ = try client.readJSON()
    let response = try client.readJSON()
    #expect(response.approved == false)
    #expect(response.error_msg == "rejected")

    server.pairTimeout = 0.3
    server.setPairRequestHandler { _, _ in }
    let slow = NWTestClient(host: "127.0.0.1", port: port)
    try slow.connect()
    let slowChallenge = try slow.readJSON()
    let slowNonce = try #require(Data(base64Encoded: slowChallenge.nonce ?? ""))
    try slow.writeJSON(Envelope(
        op: ProtocolConst.opPairRequest,
        device_id: linux.deviceID,
        ts: Int64(Date().timeIntervalSince1970),
        sig: try linux.signPairRequest(nonce: slowNonce),
        peer_pub: linux.publicBase64,
        peer_name: "laptop"
    ))
    _ = try slow.readJSON()
    let timed = try slow.readJSON()
    #expect(timed.approved == false)
    #expect(timed.error_msg == "rejected")
}

@Test func updatingPinnedKeysDropsOnlyTheRemovedSession() throws {
    let mac = IdentityKeyPair()
    let linux = IdentityKeyPair()
    let other = IdentityKeyPair()
    let server = try LANServer(pairID: "pair-lan", identity: mac, pinnedLinuxKeys: [linux.publicBase64], onPayload: { _, _, _ in })
    try server.start()
    defer { server.stop() }
    let port = try waitForListeningPort(server)
    let client = NWTestClient(host: "127.0.0.1", port: port)
    try client.connect()
    let challenge = try client.readJSON()
    let nonce = try #require(Data(base64Encoded: challenge.nonce ?? ""))
    let ts = Int64(Date().timeIntervalSince1970)
    try client.writeJSON(Envelope(
        op: ProtocolConst.opAuthResponse,
        pair_id: "pair-lan",
        device_id: linux.deviceID,
        ts: ts,
        sig: try linux.signAuthChallenge(nonce: nonce, pairID: "pair-lan", ts: ts)
    ))
    let ok = try client.readJSON()
    let hello = try client.readJSON()
    #expect(ok.op == ProtocolConst.opAuthOK)
    #expect(hello.op == ProtocolConst.opE2EEHello)
    let sessionID = try #require(hello.session_id)
    let ek = Curve25519.KeyAgreement.PrivateKey()
    try client.writeJSON(Envelope(
        op: ProtocolConst.opE2EEHelloAck,
        device_id: linux.deviceID,
        role: ProtocolConst.roleLinux,
        sig: try linux.signHandshake(sessionID: sessionID, role: ProtocolConst.roleLinux, ekPub: ek.publicKey.rawRepresentation),
        session_id: sessionID,
        ek_pub: ek.publicKey.rawRepresentation.base64EncodedString()
    ))
    let deadline = Date().addingTimeInterval(2)
    while !server.hasSession(deviceID: linux.deviceID), Date() < deadline {
        Thread.sleep(forTimeInterval: 0.02)
    }
    #expect(server.hasSession(deviceID: linux.deviceID))
    try server.updatePinnedKeys([linux.publicBase64, other.publicBase64])
    #expect(server.hasSession(deviceID: linux.deviceID))
    try server.updatePinnedKeys([other.publicBase64])
    #expect(!server.hasSession(deviceID: linux.deviceID))
}

@Test func lanServerUsesFixedPort() throws {
    let mac = IdentityKeyPair()
    let linux = IdentityKeyPair()
    let scout = try LANServer(
        pairID: "pair-lan",
        identity: mac,
        pinnedLinuxKeys: [linux.publicBase64],
        onPayload: { _, _, _ in }
    )
    try scout.start()
    let reserved = try waitForListeningPort(scout)
    scout.stop()
    let server = try LANServer(
        pairID: "pair-lan",
        identity: mac,
        pinnedLinuxKeys: [linux.publicBase64],
        fixedPort: reserved,
        onPayload: { _, _, _ in }
    )
    try server.start()
    defer { server.stop() }
    let bound = try waitForListeningPort(server)
    #expect(bound == reserved)
}

private func waitForPort(_ box: LockedBox<LANEndpoints?>) throws -> UInt16 {
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        if let port = box.get()?.port, port > 0 {
            return port
        }
        Thread.sleep(forTimeInterval: 0.02)
    }
    Issue.record("lan listener did not publish a port")
    throw BinaryFrameError.failed
}

private func waitForListeningPort(_ server: LANServer) throws -> UInt16 {
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        let port = server.listeningPort()
        if port > 0 { return port }
        Thread.sleep(forTimeInterval: 0.02)
    }
    Issue.record("lan listener did not report a port")
    throw BinaryFrameError.failed
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ value: Bool) {
        lock.lock()
        self.value = value
        lock.unlock()
    }
    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Data()
    private var ready = false
    func set(_ data: Data) {
        lock.lock()
        value = data
        ready = true
        lock.unlock()
    }
    func wait(timeout: TimeInterval) throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            if ready {
                let data = value
                lock.unlock()
                return data
            }
            lock.unlock()
            Thread.sleep(forTimeInterval: 0.02)
        }
        throw BinaryFrameError.failed
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func set(_ value: T) {
        lock.lock()
        self.value = value
        lock.unlock()
    }
}

private final class NWTestClient: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "macbridge.lan.test")
    private var buffer = Data()
    private let lock = NSLock()

    init(host: String, port: UInt16) {
        let nwPort = NWEndpoint.Port(rawValue: port)!
        connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
    }

    func connect() throws {
        let ready = DispatchSemaphore(value: 0)
        connection.stateUpdateHandler = { state in
            if case .ready = state {
                ready.signal()
            }
        }
        connection.start(queue: queue)
        guard ready.wait(timeout: .now() + 2) == .success else {
            throw BinaryFrameError.failed
        }
        receive()
    }

    func writeJSON(_ env: Envelope) throws {
        try writeFrame(try JSONEncoder().encode(env))
    }

    func writeFrame(_ payload: Data) throws {
        let frame = try LANFrame.encode(payload)
        let done = DispatchSemaphore(value: 0)
        let failed = LockedFlag()
        connection.send(content: frame, completion: .contentProcessed { error in
            if error != nil { failed.set(true) }
            done.signal()
        })
        guard done.wait(timeout: .now() + 2) == .success, !failed.get() else {
            throw BinaryFrameError.failed
        }
    }

    func readJSON() throws -> Envelope {
        let frame = try readFrame()
        return try JSONDecoder().decode(Envelope.self, from: frame)
    }

    func readFrame() throws -> Data {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            lock.lock()
            if let frame = try? LANFrame.pop(&buffer) {
                lock.unlock()
                return frame
            }
            lock.unlock()
            Thread.sleep(forTimeInterval: 0.01)
        }
        throw BinaryFrameError.failed
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, _ in
            guard let self else { return }
            if let data {
                self.lock.lock()
                self.buffer.append(data)
                self.lock.unlock()
            }
            if !isComplete {
                self.receive()
            }
        }
    }
}
