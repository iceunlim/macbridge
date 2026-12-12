import Foundation
import Testing
@testable import MacBridgeCore

@Test func localizesModuleStatusAndStandbyReasons() {
    #expect(L10n.moduleLine(.sms, enabled: true, health: .active, paused: false, language: .zh) == "短信：活跃")
    #expect(L10n.moduleLine(.sms, enabled: true, health: .active, paused: false, language: .en) == "SMS: Active")
    #expect(L10n.moduleLine(.clipboard, enabled: false, health: nil, paused: false, language: .en) == "Clipboard: Disabled")
    #expect(L10n.moduleLine(.clipboard, enabled: false, health: nil, paused: false, language: .zh) == "剪贴板：已关闭")
    #expect(L10n.moduleLine(.calls, enabled: true, health: .standby("Full Disk Access is required"), paused: false, language: .en) == "Calls: Standby: Full Disk Access is required")
    #expect(L10n.moduleLine(.notifications, enabled: true, health: .standby("未授予完全磁盘访问权限"), paused: false, language: .zh) == "通知：待机：未授予完全磁盘访问权限")
    #expect(L10n.fullDiskAccessRequired(language: .zh) == "未授予完全磁盘访问权限")
    #expect(L10n.fullDiskAccessRequired(language: .en) == "Full Disk Access is required")
    #expect(L10n.quit(language: .zh) == "退出 MacBridge")
    #expect(L10n.quit(language: .en) == "Quit MacBridge")
    #expect(L10n.connectionE2EE(language: .en) == "Status: Connected to Fedora (E2EE)")
    #expect(L10n.pauseMenuTitle(paused: false, clipboard: true, sms: true, calls: false, notifications: false, language: .zh) == "一键暂停同步（剪贴板与短信转发）")
    #expect(L10n.requestContacts(language: .en) == "Request Contacts Access")
}

@Test func testingOverrideSwitchesMenuLanguage() {
    defer { L10n.setLanguageForTesting(nil) }
    L10n.setLanguageForTesting(.en)
    #expect(L10n.moduleLine(.sms, enabled: true, health: .active, paused: false) == "SMS: Active")
    #expect(L10n.healthSummary(.standby("gone")) == "Standby: gone")
    L10n.setLanguageForTesting(.zh)
    #expect(L10n.moduleLine(.sms, enabled: true, health: .active, paused: false) == "短信：活跃")
    #expect(L10n.healthSummary(.active) == "活跃")
}
