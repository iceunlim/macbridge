import AppKit

/// 已知会在剪贴板变化后立刻读取内容的管理器。懒加载若在 500ms 内被读走，多半是它们。
public enum ClipboardConflictDetector {
    public static let knownBundleIDs = [
        "com.raycast.macos",
        "org.p0deje.Maccy",
        "com.wiheads.paste",
        "com.naarak.CopyClip",
        "com.runningwithcrayons.Alfred",
        "com.clipy-app.Clipy",
        "com.tapbots.Pastebot2Mac",
    ]

    public static func matching(bundleIDs: [String]) -> [String] {
        let running = Set(bundleIDs)
        return knownBundleIDs.filter { running.contains($0) }
    }

    public static func scanRunningApplications() -> [String] {
        let ids = NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
        return matching(bundleIDs: ids)
    }
}
