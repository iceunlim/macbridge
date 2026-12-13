import Foundation

public enum LANFrame {
    /// 4 字节大端长度加 payload。第一字节 `{` 是 JSON 控制帧，`0x02` 是已有的二进制加密帧。
    public static func encode(_ payload: Data) throws -> Data {
        guard !payload.isEmpty, payload.count <= ProtocolConst.maxLANFrameBytes else {
            throw BinaryFrameError.invalidFrame
        }
        var out = Data(capacity: 4 + payload.count)
        var n = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &n) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    /// 从流缓冲里取出一帧。字节不够时返回 nil 且不消耗。长度非法时抛错。
    public static func pop(_ buffer: inout Data) throws -> Data? {
        guard buffer.count >= 4 else { return nil }
        let start = buffer.startIndex
        let n = (UInt32(buffer[start]) << 24)
            | (UInt32(buffer[start + 1]) << 16)
            | (UInt32(buffer[start + 2]) << 8)
            | UInt32(buffer[start + 3])
        if n == 0 || n > UInt32(ProtocolConst.maxLANFrameBytes) {
            throw BinaryFrameError.invalidFrame
        }
        let total = 4 + Int(n)
        guard buffer.count >= total else { return nil }
        let payload = buffer.subdata(in: (start + 4)..<(start + total))
        buffer.removeFirst(total)
        return payload
    }
}

public enum ClipPlan: Equatable, Sendable {
    case eager
    case drop

    private static let maxSingleFrameBody = ProtocolConst.maxLANFrameBytes - 1024 * 1024

    /// 正文大于 0 且不超过当前通道与单帧上限中的较小值时直接同步，否则丢弃。
    public static func decide(size: Int, onLAN: Bool, relayCap: Int, lanCap: Int) -> ClipPlan {
        if size <= 0 { return .drop }
        return size <= extractCap(onLAN: onLAN, relayCap: relayCap, lanCap: lanCap) ? .eager : .drop
    }

    /// 读取和发送时的实际上限，不超过单帧正文。
    public static func extractCap(onLAN: Bool, relayCap: Int, lanCap: Int) -> Int {
        let route = onLAN
            ? (lanCap > 0 ? lanCap : ProtocolConst.defaultLANMaxClipBytes)
            : (relayCap > 0 ? relayCap : ProtocolConst.maxClipboardBytes)
        return min(route, maxSingleFrameBody)
    }
}

/// 按设备把同一份载荷送到局域网或中继，已经由直连送达的设备不再走中继。
public final class SessionRouter: @unchecked Sendable {
    public struct Delivery: Equatable, Sendable {
        public var lan: Set<String>
        public var relay: Set<String>
    }

    private let lock = NSLock()
    private var lanDevices: @Sendable () -> Set<String> = { [] }
    private var relayDevices: @Sendable () -> Set<String> = { [] }
    private var sendLAN: @Sendable (Payload, Data, String) -> Bool = { _, _, _ in false }
    private var sendRelay: @Sendable (Payload, Data, String) -> Bool = { _, _, _ in false }

    public init() {}

    public func bind(
        lanDevices: @escaping @Sendable () -> Set<String>,
        relayDevices: @escaping @Sendable () -> Set<String>,
        sendLAN: @escaping @Sendable (Payload, Data, String) -> Bool,
        sendRelay: @escaping @Sendable (Payload, Data, String) -> Bool
    ) {
        lock.lock()
        self.lanDevices = lanDevices
        self.relayDevices = relayDevices
        self.sendLAN = sendLAN
        self.sendRelay = sendRelay
        lock.unlock()
    }

    public func peers() -> [(deviceID: String, onLAN: Bool)] {
        lock.lock()
        let lan = lanDevices()
        let relay = relayDevices()
        lock.unlock()
        return lan.union(relay).sorted().map { ($0, lan.contains($0)) }
    }

    @discardableResult
    public func deliver(
        payload: Payload,
        body: Data = Data(),
        onlyDeviceID: String? = nil,
        exceptDeviceIDs: Set<String> = []
    ) -> Delivery {
        lock.lock()
        let lanIDs = lanDevices()
        let relayIDs = relayDevices()
        let sendLAN = self.sendLAN
        let sendRelay = self.sendRelay
        lock.unlock()

        var targets: Set<String>
        if let onlyDeviceID {
            targets = [onlyDeviceID]
        } else {
            targets = lanIDs.union(relayIDs)
        }
        targets.subtract(exceptDeviceIDs)

        var lanSent: Set<String> = []
        var relaySent: Set<String> = []
        for id in targets {
            if lanIDs.contains(id), sendLAN(payload, body, id) {
                lanSent.insert(id)
                continue
            }
            if relayIDs.contains(id) || onlyDeviceID != nil {
                if sendRelay(payload, body, id) {
                    relaySent.insert(id)
                }
            }
        }
        return Delivery(lan: lanSent, relay: relaySent)
    }
}
