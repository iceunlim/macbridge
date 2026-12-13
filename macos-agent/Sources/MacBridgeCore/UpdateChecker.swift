import Foundation

/// GitHub Releases 版本比较与产物校验工具。
public enum ReleaseVersion {
    /// 语义化版本比较。lhs > rhs 返回 1，小于返回 -1，相等返回 0。
    /// 同一基础版本下，正式版大于预发布版（如 0.2.0 > 0.2.0-rc.1）。
    public static func compare(_ lhs: String, _ rhs: String) -> Int {
        let (lBase, lPre) = split(lhs)
        let (rBase, rPre) = split(rhs)
        let count = max(lBase.count, rBase.count)
        for idx in 0..<count {
            let a = idx < lBase.count ? lBase[idx] : 0
            let b = idx < rBase.count ? rBase[idx] : 0
            if a != b { return a > b ? 1 : -1 }
        }
        if lPre == rPre { return 0 }
        if lPre.isEmpty { return 1 }
        if rPre.isEmpty { return -1 }
        return lPre > rPre ? 1 : -1
    }

    /// 从 Release 标签提取目标组件的版本号。支持组件前缀（如 "mac-v0.5.2"）和历史统一前缀（如 "v0.5.1"），拒绝其他组件前缀。
    public static func parseTag(_ tag: String, prefix: String) -> String? {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(prefix) {
            let v = String(trimmed.dropFirst(prefix.count))
            guard let first = v.first, first.isNumber else { return nil }
            return v
        }
        if (trimmed.hasPrefix("v") || trimmed.hasPrefix("V")), trimmed.count > 1 {
            let v = String(trimmed.dropFirst())
            guard let first = v.first, first.isNumber else { return nil }
            return v
        }
        return nil
    }

    private static func split(_ raw: String) -> ([Int], String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        let parts = s.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let base = parts.first.map(String.init) ?? ""
        let pre = parts.count > 1 ? String(parts[1]) : ""
        let nums = base.split(separator: ".").map { Int($0) ?? 0 }
        return (nums, pre)
    }
}

public enum ReleaseChecksum {
    /// 与 .github/workflows/release.yml 一致的 macOS 产物文件名。
    public static func expectedMacAssetName(version: String, arch: String) -> String {
        let mapped = arch == "x86_64" ? "amd64" : arch
        return "MacBridge_\(version)_macos_\(mapped).zip"
    }

    /// 从 GitHub API 的 asset.digest（格式 "sha256:<hex>"）提取 64 位十六进制摘要。
    public static func extractDigest(_ digest: String?) -> String? {
        guard let digest else { return nil }
        let lower = digest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lower.hasPrefix("sha256:") else { return nil }
        let hex = String(lower.dropFirst(7))
        return isValidHex64(hex) ? hex : nil
    }

    /// 从 sha256sum 输出文本中提取指定文件名的 64 位十六进制摘要。
    public static func parseSHA256Sums(_ text: String, filename: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let fields = rawLine.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2 else { continue }
            let sum = fields[0].lowercased()
            var name = String(fields[1])
            if name.hasPrefix("*") {
                name.removeFirst()
            }
            if name == filename && isValidHex64(sum) {
                return sum
            }
        }
        return nil
    }

    public static func isValidHex64(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) ||
            (scalar.value >= 97 && scalar.value <= 102)
        }
    }
}
