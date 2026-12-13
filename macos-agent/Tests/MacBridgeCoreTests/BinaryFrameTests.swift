import CryptoKit
import Foundation
import Testing
@testable import MacBridgeCore

@Test func goRawDeflateVectorInflatesToTheSamePlaintext() throws {
    let plain = try RawDeflate.decompress(RawDeflate.knownVector)
    #expect(plain == RawDeflate.knownPlaintext)
    let apple = try RawDeflate.compress(RawDeflate.knownPlaintext)
    #expect(try RawDeflate.decompress(apple) == RawDeflate.knownPlaintext)
    #expect(apple == Data([
        0xf3, 0x4d, 0x4c, 0x76, 0x2a, 0xca, 0x4c, 0x49, 0x4f, 0x55, 0x28, 0x4a, 0x2c, 0xd7, 0x4d, 0x49,
        0x4d, 0xcb, 0x49, 0x2c, 0x49, 0x55, 0x28, 0x33, 0xe4, 0x4a, 0xce, 0xc9, 0x2c, 0x48, 0xca, 0x4f,
        0x2c, 0x4a, 0x51, 0x78, 0xda, 0xb9, 0xea, 0xc5, 0x96, 0x2d, 0xcf, 0xe6, 0xee, 0xe7, 0x02, 0x00,
    ]))
}

@Test func innerPlaintextOmitsClipboardTextAndCompressesRepeatedBody() throws {
    let text = Data(String(repeating: "clipboard text line\n", count: 40).utf8)
    #expect(text.count >= ProtocolConst.binaryCompressMin)
    let payload = Payload(
        type: ProtocolConst.msgTypeClipboard,
        clipboard: ClipboardSync(
            origin_device_id: "mac",
            mime: ProtocolConst.mimeClipboardPlain,
            sha256: KeyDerivation.sha256Hex(text),
            text: "drop-me",
            source_app: "TextEdit"
        )
    )
    let raw = try BinaryInner.encode(payload: payload, body: text)
    #expect(raw[raw.startIndex] & 0x01 == 0x01)
    let (decoded, body) = try BinaryInner.decode(raw)
    #expect(body == text)
    #expect(decoded.clipboard?.text == nil)
    #expect(decoded.clipboard?.data_b64 == nil)
    #expect(decoded.clipboard?.source_app == "TextEdit")

    let image = Data(repeating: 0x7f, count: 600)
    let imageRaw = try BinaryInner.encode(payload: Payload(
        type: ProtocolConst.msgTypeClipboard,
        clipboard: ClipboardSync(origin_device_id: "mac", mime: "image/png", sha256: KeyDerivation.sha256Hex(image))
    ), body: image)
    #expect(imageRaw[imageRaw.startIndex] == 0)
    let (_, imageBody) = try BinaryInner.decode(imageRaw)
    #expect(imageBody == image)
}

@Test func sealBinaryRoundTripsAndRejectsReplay() throws {
    let macKey = SymmetricKey(data: Data(repeating: 0x11, count: 32))
    let linuxKey = SymmetricKey(data: Data(repeating: 0x22, count: 32))
    let mac = SessionCipher(sessionID: "sess-bin", localRole: ProtocolConst.roleMac, macToLinuxKey: macKey, linuxToMacKey: linuxKey)
    let linux = SessionCipher(sessionID: "sess-bin", localRole: ProtocolConst.roleLinux, macToLinuxKey: macKey, linuxToMacKey: linuxKey)
    let body = Data(String(repeating: "abc", count: 200).utf8)
    let inner = try BinaryInner.encode(payload: Payload(
        type: ProtocolConst.msgTypeClipboard,
        clipboard: ClipboardSync(
            origin_device_id: "linux-1",
            mime: ProtocolConst.mimeClipboardHTML,
            sha256: KeyDerivation.sha256Hex(body),
            text_fallback: "plain"
        )
    ), body: body)
    let frame = try linux.sealBinary(inner, to: nil, deviceID: "spoofed")
    let plain = try mac.openBinary(frame)
    let (decoded, got) = try BinaryInner.decode(plain)
    #expect(got == body)
    #expect(decoded.clipboard?.text_fallback == "plain")
    #expect(throws: CryptoEngineError.replayDetected) {
        try mac.openBinary(frame)
    }
}

@Test func omittedClipboardKindsDefaultOn() throws {
    let legacy = """
    {"relay_url":"wss://relay.example","pair_id":"default","peer_pub":"abc"}
    """
    let decoded = try JSONDecoder().decode(AgentConfig.self, from: Data(legacy.utf8))
    #expect(decoded.clip_text && !decoded.clip_rtf && decoded.clip_image && decoded.clip_files)
    let settings = try JSONDecoder().decode(SharedSettings.self, from: Data(#"{"enable_clipboard":true,"clip_files":false}"#.utf8))
    #expect(settings.clip_files == false)
    #expect(settings.clip_text && settings.clip_image && !settings.clip_rtf)
    #expect(decoded.lan_direct_enabled)
    #expect(decoded.mark_transient)
    #expect(decoded.lan_max_clip_bytes == ProtocolConst.defaultLANMaxClipBytes)
    #expect(settings.lan_direct_enabled && settings.mark_transient)
    #expect(settings.lan_max_clip_bytes == ProtocolConst.defaultLANMaxClipBytes)
}

@Test func clipChunkBodyRoundTripsInsideInnerFrame() throws {
    let chunk = Data(repeating: 0xab, count: 1000)
    let payload = Payload(
        type: ProtocolConst.msgTypeClipChunk,
        clip_chunk: ClipChunk(offer_id: "off-1", seq: 0, total_size: Int64(chunk.count), eof: true)
    )
    let raw = try BinaryInner.encode(payload: payload, body: chunk)
    let (decoded, body) = try BinaryInner.decode(raw)
    #expect(body == chunk)
    #expect(decoded.clip_chunk?.offer_id == "off-1")
    #expect(decoded.clip_chunk?.eof == true)
}
