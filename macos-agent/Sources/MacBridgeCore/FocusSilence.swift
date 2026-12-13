import Foundation

/// 从专注断言里判断 Mac 是否处于会映射到 Linux 勿扰的静音。
/// 只认勿扰和睡眠专注。工作、个人和其他模式不算。
public enum FocusSilence {
    public static let doNotDisturbMode = "com.apple.donotdisturb.mode.default"
    public static let sleepMode = "com.apple.sleep.sleep-mode"

    public static func isSilenced(modeIdentifiers: [String]) -> Bool {
        modeIdentifiers.contains { $0 == doNotDisturbMode || $0 == sleepMode }
    }

    /// 解析断言文件。JSON 不完整时返回 nil，调用方应保持上一次的值。
    /// 没有有效断言时返回 false。
    public static func silenced(from data: Data) -> Bool? {
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data)
        } catch {
            return nil
        }
        guard let object = root as? [String: Any], let stores = object["data"] as? [Any] else {
            return nil
        }
        var modes: [String] = []
        for store in stores {
            guard let dict = store as? [String: Any] else { continue }
            let records = dict["storeAssertionRecords"] as? [Any] ?? []
            for record in records {
                guard let rec = record as? [String: Any],
                      let details = rec["assertionDetails"] as? [String: Any],
                      let mode = details["assertionDetailsModeIdentifier"] as? String,
                      !mode.isEmpty else {
                    continue
                }
                modes.append(mode)
            }
        }
        return isSilenced(modeIdentifiers: modes)
    }
}

/// 决定这次勿扰要不要发出，以及群发之后该记住的值。
/// 单播补发不改全局上次值，否则紧接着的广播会以为所有设备都已经收到。
public struct FocusPublish: Equatable, Sendable {
    public var send: Bool
    public var lastSent: Bool?

    public init(send: Bool, lastSent: Bool?) {
        self.send = send
        self.lastSent = lastSent
    }

    public static func plan(force: Bool, unicast: Bool, lastSent: Bool?, value: Bool) -> FocusPublish {
        if unicast {
            return FocusPublish(send: true, lastSent: lastSent)
        }
        if !force, lastSent == value {
            return FocusPublish(send: false, lastSent: lastSent)
        }
        return FocusPublish(send: true, lastSent: value)
    }
}
