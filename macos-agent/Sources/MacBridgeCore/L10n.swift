import Foundation

/// 菜单栏、连接状态、模块状态和权限待机原因的中英文本。
/// `zh` 开头的首选语言用中文，其余用英文。单测可临时切换，不读外部字符串表。
public enum L10n {
    public enum Language: String, Sendable {
        case zh
        case en
    }

    public enum Module: String, Sendable {
        case clipboard
        case sms
        case calls
        case notifications
    }

    private final class Holder: @unchecked Sendable {
        let lock = NSLock()
        var override: Language?
    }

    private static let holder = Holder()

    public static var language: Language {
        holder.lock.lock()
        let forced = holder.override
        holder.lock.unlock()
        if let forced { return forced }
        let preferred = Locale.preferredLanguages.first ?? ""
        return preferred.hasPrefix("zh") ? .zh : .en
    }

    /// 单测临时切换语言。传入 nil 后重新跟随系统首选语言。
    public static func setLanguageForTesting(_ language: Language?) {
        holder.lock.lock()
        holder.override = language
        holder.lock.unlock()
    }

    public static func moduleName(_ module: Module, language: Language? = nil) -> String {
        switch resolve(language) {
        case .zh:
            switch module {
            case .clipboard: return "剪贴板"
            case .sms: return "短信"
            case .calls: return "来电"
            case .notifications: return "通知"
            }
        case .en:
            switch module {
            case .clipboard: return "Clipboard"
            case .sms: return "SMS"
            case .calls: return "Calls"
            case .notifications: return "Notifications"
            }
        }
    }

    public static func moduleLine(
        _ module: Module,
        enabled: Bool,
        health: ModuleHealth?,
        paused: Bool,
        language: Language? = nil
    ) -> String {
        let name = moduleName(module, language: language)
        let lang = resolve(language)
        if !enabled {
            return join(name, lang == .zh ? "已关闭" : "Disabled", language: lang)
        }
        if paused {
            return join(name, lang == .zh ? "已暂停" : "Paused", language: lang)
        }
        switch health {
        case .active:
            return join(name, lang == .zh ? "活跃" : "Active", language: lang)
        case .standby(let reason):
            let label = lang == .zh ? "待机：\(reason)" : "Standby: \(reason)"
            return join(name, label, language: lang)
        case nil:
            return join(name, lang == .zh ? "正在检查" : "Checking", language: lang)
        }
    }

    public static func healthSummary(_ health: ModuleHealth, language: Language? = nil) -> String {
        switch resolve(language) {
        case .zh:
            switch health {
            case .active: return "活跃"
            case .standby(let reason): return "待机：\(reason)"
            }
        case .en:
            switch health {
            case .active: return "Active"
            case .standby(let reason): return "Standby: \(reason)"
            }
        }
    }

    public static func connectionUnconfigured(language: Language? = nil) -> String {
        resolve(language) == .zh ? "状态：未配置配对" : "Status: Not paired"
    }

    public static func connectionNeedsPairing(language: Language? = nil) -> String {
        resolve(language) == .zh
            ? "状态：请先执行 MacBridgeAgent pair 完成配对"
            : "Status: Run MacBridgeAgent pair to finish pairing"
    }

    public static func connectionConfigError(_ detail: String, language: Language? = nil) -> String {
        resolve(language) == .zh ? "状态：配置异常（\(detail)）" : "Status: Configuration error (\(detail))"
    }

    public static func connectionE2EE(language: Language? = nil) -> String {
        resolve(language) == .zh ? "状态：已连接 Fedora (E2EE)" : "Status: Connected to Fedora (E2EE)"
    }

    public static func connectionHandshaking(language: Language? = nil) -> String {
        resolve(language) == .zh ? "状态：正在建立端到端加密会话..." : "Status: Establishing end-to-end session..."
    }

    public static func connectionWaitingPeer(language: Language? = nil) -> String {
        resolve(language) == .zh ? "状态：已连中继 · 等待 Fedora 在线" : "Status: Relay connected · waiting for Fedora"
    }

    public static func connectionConnecting(language: Language? = nil) -> String {
        resolve(language) == .zh ? "状态：正在连接中继服务器..." : "Status: Connecting to relay..."
    }

    public static func pauseMenuTitle(
        paused: Bool,
        clipboard: Bool,
        sms: Bool,
        calls: Bool,
        notifications: Bool,
        language: Language? = nil
    ) -> String {
        let scope = forwardingScope(
            clipboard: clipboard,
            sms: sms,
            calls: calls,
            notifications: notifications,
            language: language
        )
        switch resolve(language) {
        case .zh:
            return paused ? "恢复同步（已暂停\(scope)）" : "一键暂停同步（\(scope)）"
        case .en:
            return paused ? "Resume sync (paused: \(scope))" : "Pause sync (\(scope))"
        }
    }

    public static func requestContacts(language: Language? = nil) -> String {
        resolve(language) == .zh ? "请求通讯录权限" : "Request Contacts Access"
    }

    public static func copyPublicKey(language: Language? = nil) -> String {
        resolve(language) == .zh ? "复制本机 Public Key" : "Copy Public Key"
    }

    public static func quit(language: Language? = nil) -> String {
        resolve(language) == .zh ? "退出 MacBridge" : "Quit MacBridge"
    }

    public static func messagesDatabaseMissing(language: Language? = nil) -> String {
        resolve(language) == .zh ? "短信数据库不存在" : "Messages database is missing"
    }

    public static func messagesDatabaseSchema(language: Language? = nil) -> String {
        resolve(language) == .zh ? "短信数据库结构异常" : "Messages database schema is unsupported"
    }

    public static func messagesDatabaseUnavailable(language: Language? = nil) -> String {
        resolve(language) == .zh ? "短信数据库不可用" : "Messages database is unavailable"
    }

    public static func fullDiskAccessRequired(language: Language? = nil) -> String {
        resolve(language) == .zh ? "未授予完全磁盘访问权限" : "Full Disk Access is required"
    }

    public static func notificationsDatabaseMissing(language: Language? = nil) -> String {
        resolve(language) == .zh ? "通知数据库不存在" : "Notification database is missing"
    }

    public static func notificationsDatabaseUnauthorized(language: Language? = nil) -> String {
        resolve(language) == .zh
            ? "无法读取通知数据库（可能未授予完全磁盘访问权限）"
            : "Cannot read the notification database (Full Disk Access may be required)"
    }

    public static func notificationsDatabaseLocked(language: Language? = nil) -> String {
        resolve(language) == .zh ? "通知数据库暂时被锁定" : "Notification database is temporarily locked"
    }

    public static func notificationsDatabaseUnreadable(language: Language? = nil) -> String {
        resolve(language) == .zh ? "通知数据库无法读取" : "Notification database is unreadable"
    }

    public static func callLogStartFailed(language: Language? = nil) -> String {
        resolve(language) == .zh ? "无法启动通话日志监听" : "Unable to start call log monitoring"
    }

    public static func callLogExited(language: Language? = nil) -> String {
        resolve(language) == .zh ? "通话日志监听已退出，正在重连" : "Call log monitor exited and is reconnecting"
    }

    private static func resolve(_ language: Language?) -> Language {
        language ?? self.language
    }

    private static func join(_ name: String, _ detail: String, language: Language) -> String {
        language == .zh ? "\(name)：\(detail)" : "\(name): \(detail)"
    }

    private static func forwardingScope(
        clipboard: Bool,
        sms: Bool,
        calls: Bool,
        notifications: Bool,
        language: Language?
    ) -> String {
        let lang = resolve(language)
        var parts: [String] = []
        if clipboard {
            parts.append(moduleName(.clipboard, language: lang))
        }
        let forwarded = [
            sms ? moduleName(.sms, language: lang) : nil,
            calls ? moduleName(.calls, language: lang) : nil,
            notifications ? moduleName(.notifications, language: lang) : nil
        ].compactMap { $0 }
        if !forwarded.isEmpty {
            let body = forwarded.joined(separator: " / ")
            parts.append(lang == .zh ? body + "转发" : body + " forwarding")
        }
        if parts.isEmpty {
            return lang == .zh ? "同步" : "sync"
        }
        return parts.joined(separator: lang == .zh ? "与" : " and ")
    }
}
