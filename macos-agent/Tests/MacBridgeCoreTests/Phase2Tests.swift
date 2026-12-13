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
    #expect(ClipPlan.decide(size: lan + 1, onLAN: true, relayCap: relay, lanCap: lan) == .offer)
    #expect(ClipPlan.decide(size: 512 * 1024 * 1024, onLAN: true, relayCap: relay, lanCap: lan) == .offer)
    #expect(ClipPlan.decide(size: 0, onLAN: true, relayCap: relay, lanCap: lan) == .drop)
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

@Test func offerStoreKeepsThreeAndDropsExpired() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let clock = LockedDate(start)
    let store = OfferStore(directory: dir, now: { clock.get() }, ttl: 60, keep: 3)
    func put(_ id: String) throws {
        try store.put(offer: ClipOffer(
            offer_id: id,
            origin_device_id: "mac",
            kind: ProtocolConst.clipKindText,
            mime: ProtocolConst.mimeClipboardPlain,
            size: 4,
            sha256: "x",
            transient: false,
            expires_at: Int64(clock.get().addingTimeInterval(60).timeIntervalSince1970)
        ), body: Data(id.utf8))
    }
    try put("a")
    try put("b")
    try put("c")
    try put("d")
    #expect(throws: OfferStoreError.missing) {
        try store.stream(id: "a") { _, _, _, _ in }
    }
    var got = Data()
    try store.stream(id: "d") { _, chunk, _, _ in got.append(chunk) }
    #expect(got == Data("d".utf8))
    clock.set(start.addingTimeInterval(120))
    #expect(throws: OfferStoreError.missing) {
        try store.stream(id: "d") { _, _, _, _ in }
    }
}

@Test func offerStoreStreamsDiskBackedBodyInOrder() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = OfferStore(directory: dir)
    let size = ProtocolConst.lazyPullThreshold + 30
    let body = Data(repeating: 0x3c, count: size)
    try store.put(offer: ClipOffer(
        offer_id: "big",
        origin_device_id: "mac",
        kind: ProtocolConst.clipKindImage,
        mime: "image/png",
        size: Int64(size),
        sha256: "abc",
        transient: true,
        expires_at: Int64(Date().addingTimeInterval(60).timeIntervalSince1970)
    ), body: body)
    let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
    #expect(files.count == 1)
    var got = Data()
    var seqs: [UInt32] = []
    var sawEOF = false
    try store.stream(id: "big") { seq, chunk, eof, total in
        #expect(total == Int64(size))
        if !eof {
            #expect(chunk.count == ProtocolConst.clipChunkSize)
        }
        seqs.append(seq)
        got.append(chunk)
        sawEOF = eof
    }
    #expect(got == body)
    #expect(sawEOF)
    #expect(seqs.first == 0)
    #expect(seqs.count > 1)
}

@Test func offerPullerCompletesOnMainWhileChunksArriveInBackground() {
    let puller = OfferPuller(maxBytes: { 8 * 1024 * 1024 }, timeout: 3)
    let payload = Data(repeating: 0x5a, count: 150_000)
    let offer = ClipOffer(
        offer_id: "main-pull",
        origin_device_id: "linux",
        kind: ProtocolConst.clipKindText,
        mime: ProtocolConst.mimeClipboardPlain,
        size: Int64(payload.count),
        sha256: KeyDerivation.sha256Hex(payload),
        transient: false,
        expires_at: Int64(Date().addingTimeInterval(60).timeIntervalSince1970)
    )
    let started = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        started.wait()
        Thread.sleep(forTimeInterval: 0.05)
        var seq: UInt32 = 0
        var offset = 0
        while offset < payload.count {
            let end = min(offset + ProtocolConst.clipChunkSize, payload.count)
            let chunk = payload.subdata(in: offset..<end)
            offset = end
            puller.acceptChunk(
                offerID: offer.offer_id,
                seq: seq,
                totalSize: Int64(payload.count),
                eof: offset == payload.count,
                body: chunk
            )
            seq += 1
        }
    }
    let result = runOnMain {
        puller.wait(for: offer) { started.signal() }
    }
    guard case .success(let data) = result else {
        Issue.record("main-thread pull failed: \(result)")
        return
    }
    #expect(data == payload)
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

@Test func knownClipboardManagersAreMatchedByBundleID() {
    let hits = ClipboardConflictDetector.matching(bundleIDs: ["com.apple.finder", "org.p0deje.Maccy"])
    #expect(hits == ["org.p0deje.Maccy"])
    #expect(ClipboardConflictDetector.matching(bundleIDs: ["com.apple.Safari"]).isEmpty)
}

private func runOnMain<T>(_ body: () -> T) -> T {
    if Thread.isMainThread {
        return body()
    }
    return DispatchQueue.main.sync(execute: body)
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

private final class LockedDate: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    func get() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func set(_ value: Date) {
        lock.lock()
        self.value = value
        lock.unlock()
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
