import Foundation

/// 电话 / FaceTime 通知的 Bundle ID。这些记录走来电，不再当作普通 App 通知。
enum CallBundles {
    static let ids = ["com.apple.FaceTime", "com.apple.mobilephone", "com.apple.Phone"]

    static func matches(_ bundleID: String) -> Bool {
        ids.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    static func service(for bundleID: String) -> String {
        bundleID.range(of: "facetime", options: .caseInsensitive) != nil ? "facetime" : "cellular"
    }
}

/// 把一条 iPhone 电话或 FaceTime 通知变成一次来电事件。
/// 来电只看通知库：本机 `callservicesd` 日志会把号码和状态打成 `<private>`，不能再当第二套来源。
enum CallNotice {
    static func event(
        callID: String,
        bundleID: String,
        title: String?,
        subtitle: String?,
        body: String?
    ) -> CallEvent? {
        guard CallBundles.matches(bundleID) else { return nil }
        let caller = parseCaller(title: title, subtitle: subtitle, body: body)
        let state = isMissed(title: title, subtitle: subtitle, body: body) ? "missed" : "ringing"
        return CallEvent(
            call_id: callID,
            state: state,
            caller_name: caller.name,
            caller_handle: caller.handle,
            service: CallBundles.service(for: bundleID)
        )
    }

    private static func isMissed(title: String?, subtitle: String?, body: String?) -> Bool {
        for raw in [title, subtitle, body] {
            guard let raw else { continue }
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if token.isEmpty { continue }
            if token.contains("未接来电") || token == "未接" || containsPhrase(token, "missed") {
                return true
            }
        }
        return false
    }

    private static func parseCaller(title: String?, subtitle: String?, body: String?) -> (name: String?, handle: String?) {
        var name: String?
        var handle: String?
        for raw in [title, subtitle, body] {
            guard let text = usableCallerText(raw) else { continue }
            if isHandle(text) {
                if handle == nil { handle = text }
            } else if name == nil {
                name = text
            }
        }
        return (name, handle)
    }

    private static func usableCallerText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || isGenericCallerText(text) || text.count > 80 {
            return nil
        }
        return text
    }

    private static func isGenericCallerText(_ raw: String) -> Bool {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if genericCallerTexts.contains(token) { return true }
        return token.hasPrefix("facetime") && token.count < 24
    }

    private static func isHandle(_ text: String) -> Bool {
        if text.contains("@"), text.contains("."), !text.contains(" ") {
            return true
        }
        let digits = text.filter(\.isNumber).count
        guard digits >= 5 else { return false }
        return text.allSatisfy { ch in
            ch.isNumber || "+-() .".contains(ch)
        }
    }

    private static let genericCallerTexts: Set<String> = [
        "来电", "未接来电", "未接", "incoming call", "incoming", "call", "phone",
        "facetime", "facetime audio", "facetime video", "facetime 音频", "facetime 视频",
        "facetime 语音", "蜂窝网络", "cellular", "mobile", "iphone", "电话", "手机",
        "audio", "video", "通话", "已接听", "拒接", "已挂断", "语音通话", "视频通话",
    ]

    private static func containsPhrase(_ lower: String, _ phrase: String) -> Bool {
        guard !phrase.isEmpty else { return false }
        var search = lower.startIndex
        while search < lower.endIndex, let range = lower.range(of: phrase, range: search..<lower.endIndex) {
            let beforeOK = range.lowerBound == lower.startIndex
                || !lower[lower.index(before: range.lowerBound)].isLetter
            let afterOK = range.upperBound == lower.endIndex
                || !lower[range.upperBound].isLetter
            if beforeOK && afterOK { return true }
            search = lower.index(after: range.lowerBound)
        }
        return false
    }
}
