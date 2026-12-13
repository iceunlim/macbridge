import Compression
import Foundation

public enum BinaryFrameError: Error, Equatable, Sendable {
    case invalidFrame
    case tooLarge
    case failed
}

/// RFC 1951 raw DEFLATE。Apple 的 COMPRESSION_ZLIB 不带 zlib 头，和 Go compress/flate 对齐。
public enum RawDeflate {
    public static let knownPlaintext = Data("MacBridge raw-deflate v1\nclipboard 剪贴板\n".utf8)
    public static let knownVector = Data([
        0xf2, 0x4d, 0x4c, 0x76, 0x2a, 0xca, 0x4c, 0x49, 0x4f, 0x55, 0x28, 0x4a, 0x2c, 0xd7, 0x4d, 0x49,
        0x4d, 0xcb, 0x49, 0x2c, 0x49, 0x55, 0x28, 0x33, 0xe4, 0x4a, 0xce, 0xc9, 0x2c, 0x48, 0xca, 0x4f,
        0x2c, 0x4a, 0x51, 0x78, 0xda, 0xb9, 0xea, 0xc5, 0x96, 0x2d, 0xcf, 0xe6, 0xee, 0xe7, 0x02, 0x04,
        0x00, 0x00, 0xff, 0xff,
    ])

    public static func compress(_ source: Data) throws -> Data {
        if source.isEmpty { return Data() }
        return try transcode(source, operation: COMPRESSION_STREAM_ENCODE, limit: source.count + 1024 + source.count)
    }

    public static func decompress(_ source: Data, maxOut: Int = ProtocolConst.maxDecompressedBytes) throws -> Data {
        if source.isEmpty { return Data() }
        return try transcode(source, operation: COMPRESSION_STREAM_DECODE, limit: maxOut)
    }

    /// compression_decode_buffer 在缓冲不够时会截断并仍返回成功，所以用流式接口读到 END。
    private static func transcode(_ source: Data, operation: compression_stream_operation, limit: Int) throws -> Data {
        let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummy.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummy,
            dst_size: 0,
            src_ptr: UnsafePointer(dummy),
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, operation, COMPRESSION_ZLIB) != COMPRESSION_STATUS_ERROR else {
            throw BinaryFrameError.failed
        }
        defer { compression_stream_destroy(&stream) }

        var output = Data()
        let chunk = 16 * 1024
        var dst = [UInt8](repeating: 0, count: chunk)
        var stalls = 0

        try source.withUnsafeBytes { (srcRaw: UnsafeRawBufferPointer) throws in
            guard let srcBase = srcRaw.bindMemory(to: UInt8.self).baseAddress else {
                throw BinaryFrameError.failed
            }
            stream.src_ptr = srcBase
            stream.src_size = source.count
            while true {
                let flags = stream.src_size == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                let before = stream.src_size
                let status: compression_status = dst.withUnsafeMutableBytes { dstRaw in
                    guard let dstBase = dstRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return COMPRESSION_STATUS_ERROR
                    }
                    stream.dst_ptr = dstBase
                    stream.dst_size = chunk
                    return compression_stream_process(&stream, flags)
                }
                let wrote = chunk - stream.dst_size
                if wrote > 0 {
                    stalls = 0
                    output.append(contentsOf: dst.prefix(wrote))
                    if output.count > limit {
                        throw BinaryFrameError.tooLarge
                    }
                }
                if status == COMPRESSION_STATUS_END {
                    break
                }
                if status == COMPRESSION_STATUS_ERROR {
                    throw BinaryFrameError.failed
                }
                if wrote == 0 && stream.src_size == before {
                    stalls += 1
                    if stalls > 2 {
                        throw BinaryFrameError.failed
                    }
                }
            }
        }
        return output
    }
}

public enum BinaryFrame {
    public struct RouteHeader: Codable, Equatable, Sendable {
        public var to: String?
        public var device_id: String?
        public var session_id: String
        public var dir: String
        public var seq: UInt64

        public init(to: String? = nil, device_id: String? = nil, session_id: String, dir: String, seq: UInt64) {
            self.to = to
            self.device_id = device_id
            self.session_id = session_id
            self.dir = dir
            self.seq = seq
        }
    }

    public static func encode(header: RouteHeader, ciphertext: Data) throws -> Data {
        guard !header.session_id.isEmpty, !header.dir.isEmpty, header.seq > 0, ciphertext.count >= 16 else {
            throw BinaryFrameError.invalidFrame
        }
        let raw = try JSONEncoder().encode(header)
        guard raw.count <= 0xffff else { throw BinaryFrameError.invalidFrame }
        var frame = Data(capacity: 3 + raw.count + ciphertext.count)
        frame.append(ProtocolConst.binaryFrameVersion)
        frame.append(UInt8((raw.count >> 8) & 0xff))
        frame.append(UInt8(raw.count & 0xff))
        frame.append(raw)
        frame.append(ciphertext)
        return frame
    }

    public static func decode(_ frame: Data) throws -> (RouteHeader, Data) {
        guard frame.count >= 3, frame[frame.startIndex] == ProtocolConst.binaryFrameVersion else {
            throw BinaryFrameError.invalidFrame
        }
        let n = Int(frame[frame.startIndex + 1]) << 8 | Int(frame[frame.startIndex + 2])
        guard n > 0, frame.count >= 3 + n else { throw BinaryFrameError.invalidFrame }
        let headerBytes = frame.subdata(in: (frame.startIndex + 3)..<(frame.startIndex + 3 + n))
        let header = try JSONDecoder().decode(RouteHeader.self, from: headerBytes)
        guard !header.session_id.isEmpty, !header.dir.isEmpty, header.seq > 0 else {
            throw BinaryFrameError.invalidFrame
        }
        let ciphertext = frame.subdata(in: (frame.startIndex + 3 + n)..<frame.endIndex)
        guard ciphertext.count >= 16 else { throw BinaryFrameError.invalidFrame }
        return (header, ciphertext)
    }
}

public enum BinaryInner {
    private static let compressedFlag: UInt8 = 0x01

    public static func mimeCompressible(_ mime: String) -> Bool {
        var m = mime.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if let semi = m.firstIndex(of: ";") {
            m = String(m[..<semi]).trimmingCharacters(in: .whitespaces)
        }
        if m.hasPrefix("text/") { return true }
        return m == "application/json" || m == ProtocolConst.mimeClipboardFiles
    }

    /// clipboard_sync 和 clip_chunk 的原文都放在 body。其它类型忽略 body。
    /// 剪贴板带 body 时去掉 JSON 里的 text 和 data_b64，避免和正文重复。
    public static func encode(payload: Payload, body: Data) throws -> Data {
        var meta = payload
        var content = body
        let carriesBody = payload.type == ProtocolConst.msgTypeClipboard || payload.type == ProtocolConst.msgTypeClipChunk
        if !carriesBody {
            content = Data()
        } else if payload.type == ProtocolConst.msgTypeClipboard, payload.clipboard != nil, !body.isEmpty {
            meta.clipboard?.text = nil
            meta.clipboard?.data_b64 = nil
        }
        let rawMeta = try JSONEncoder().encode(meta)
        guard rawMeta.count <= Int(UInt32.max) else { throw BinaryFrameError.tooLarge }
        var flags: UInt8 = 0
        var stored = content
        let mime = meta.clipboard?.mime ?? ""
        if content.count >= ProtocolConst.binaryCompressMin, mimeCompressible(mime) {
            if let compressed = try? RawDeflate.compress(content), !compressed.isEmpty, compressed.count < content.count {
                stored = compressed
                flags = compressedFlag
            }
        }
        var out = Data(capacity: 5 + rawMeta.count + stored.count)
        out.append(flags)
        var len = UInt32(rawMeta.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(rawMeta)
        out.append(stored)
        return out
    }

    public static func decode(_ raw: Data) throws -> (Payload, Data) {
        guard raw.count >= 5 else { throw BinaryFrameError.invalidFrame }
        let flags = raw[raw.startIndex]
        guard flags & ~compressedFlag == 0 else { throw BinaryFrameError.invalidFrame }
        let metaLen = raw.subdata(in: (raw.startIndex + 1)..<(raw.startIndex + 5)).withUnsafeBytes {
            $0.load(as: UInt32.self).bigEndian
        }
        guard metaLen <= UInt32(raw.count - 5) else { throw BinaryFrameError.invalidFrame }
        let metaStart = raw.startIndex + 5
        let metaEnd = metaStart + Int(metaLen)
        let payload = try JSONDecoder().decode(Payload.self, from: raw.subdata(in: metaStart..<metaEnd))
        var body = raw.subdata(in: metaEnd..<raw.endIndex)
        if flags & compressedFlag != 0 {
            body = try RawDeflate.decompress(body)
        }
        return (payload, body)
    }
}
