import Foundation

/// 菜单和命令行文案。key 在代码里，模板在 `en.lproj` 与 `zh-Hans.lproj` 的 `Localizable.strings`。
/// 首选语言含 zh 时用简体中文，否则用英文。缺 key 时返回 key。
public enum L10n {
    public enum Language: String, Sendable {
        case zh
        case en
    }

    public enum Module: String, Sendable {
        case clipboard
        case sms
        case calls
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

    public static func text(_ key: String, language: Language? = nil) -> String {
        lookup(key, language: resolve(language))
    }

    public static func format(_ key: String, _ args: [String], language: Language? = nil) -> String {
        let lang = resolve(language)
        let template = text(key, language: lang)
        let locale = Locale(identifier: lang == .zh ? "zh-Hans" : "en")
        return String(format: template, locale: locale, arguments: args)
    }

    public static func moduleName(_ module: Module, language: Language? = nil) -> String {
        text("module.\(module.rawValue)", language: language)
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
        let detail: String
        if !enabled {
            detail = text("module.disabled", language: lang)
        } else if paused {
            detail = text("module.paused", language: lang)
        } else {
            switch health {
            case .active:
                detail = text("module.active", language: lang)
            case .standby(let reason):
                detail = format("module.standby", [reason], language: lang)
            case nil:
                detail = text("module.checking", language: lang)
            }
        }
        return format("module.line", [name, detail], language: lang)
    }

    private static func resolve(_ language: Language?) -> Language {
        language ?? self.language
    }

    private static func lookup(_ key: String, language: Language) -> String {
        let code = language == .zh ? "zh-Hans" : "en"
        guard let bundle = stringsBundle(code) ?? moduleLproj(code) else { return key }
        let value = String(
            localized: String.LocalizationValue(stringLiteral: key),
            bundle: bundle,
            locale: Locale(identifier: code)
        )
        if value != key {
            return value
        }
        return bundle.localizedString(forKey: key, value: key, table: "Localizable")
    }

    /// `swift test` 通过 SwiftPM 的资源包取词条。安装后的应用不会走到这里。
    private static func moduleLproj(_ code: String) -> Bundle? {
        guard let path = Bundle.module.path(forResource: code, ofType: "lproj") else {
            return nil
        }
        return Bundle(path: path)
    }

    /// 应用里 lproj 在 Contents/Resources。`swift test` 则在构建目录的资源包里。
    private static func stringsBundle(_ code: String) -> Bundle? {
        if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        guard let resources = developmentResourceBundle(),
              let path = resources.path(forResource: code, ofType: "lproj") else {
            return nil
        }
        return Bundle(path: path)
    }

    private static func developmentResourceBundle() -> Bundle? {
        let name = "MacBridgeMac_MacBridgeCore.bundle"
        var starts: [URL] = [Bundle.main.bundleURL, Bundle.main.bundleURL.deletingLastPathComponent()]
        if let exe = Bundle.main.executableURL {
            starts.append(exe.deletingLastPathComponent())
        }
        for start in starts {
            var dir = start
            for _ in 0..<8 {
                let candidate = dir.appendingPathComponent(name)
                if let bundle = Bundle(url: candidate),
                   bundle.path(forResource: "en", ofType: "lproj") != nil {
                    return bundle
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path {
                    break
                }
                dir = parent
            }
        }
        return nil
    }
}
