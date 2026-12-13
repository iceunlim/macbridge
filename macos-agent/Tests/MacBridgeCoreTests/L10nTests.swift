import Foundation
import Testing
@testable import MacBridgeCore

@Test func localizesModuleStatusAndStandbyReasons() {
    #expect(L10n.moduleLine(.sms, enabled: true, health: .active, paused: false, language: .zh) == "短信：活跃")
    #expect(L10n.moduleLine(.sms, enabled: true, health: .active, paused: false, language: .en) == "SMS: Active")
    #expect(L10n.moduleLine(.clipboard, enabled: false, health: nil, paused: false, language: .en) == "Clipboard: Disabled")
    #expect(L10n.moduleLine(.clipboard, enabled: false, health: nil, paused: false, language: .zh) == "剪贴板：已关闭")
    #expect(L10n.moduleLine(.calls, enabled: true, health: .standby("Full Disk Access is required"), paused: false, language: .en) == "Calls: Standby: Full Disk Access is required")
    #expect(L10n.moduleLine(.calls, enabled: true, health: .standby("未授予完全磁盘访问权限"), paused: false, language: .zh) == "来电：待机：未授予完全磁盘访问权限")
    #expect(L10n.text("error.fda", language: .zh) == "未授予完全磁盘访问权限")
    #expect(L10n.text("error.fda", language: .en) == "Full Disk Access is required")
    #expect(L10n.text("menu.quit", language: .zh) == "退出 MacBridge")
    #expect(L10n.text("menu.quit", language: .en) == "Quit MacBridge")
    #expect(L10n.text("status.waiting_short", language: .zh) == "等待 Linux")
    #expect(L10n.text("status.waiting_short", language: .en) == "Waiting for Linux")
    #expect(L10n.text("menu.sync_focus", language: .zh) == "同步勿扰")
    #expect(L10n.text("menu.sync_focus", language: .en) == "Sync Do Not Disturb")
    #expect(L10n.text("menu.sync_clipboard", language: .en) == "Sync Clipboard")
    #expect(RelayEndpoint.healthURL(from: "wss://macbridge.example:9999/ws")?.absoluteString == "https://macbridge.example:9999/healthz")
}

@Test func testingOverrideSwitchesMenuLanguage() {
    defer { L10n.setLanguageForTesting(nil) }
    L10n.setLanguageForTesting(.en)
    #expect(L10n.moduleLine(.sms, enabled: true, health: .active, paused: false) == "SMS: Active")
    #expect(L10n.text("status.connected") == "Connected")
    L10n.setLanguageForTesting(.zh)
    #expect(L10n.moduleLine(.sms, enabled: true, health: .active, paused: false) == "短信：活跃")
    #expect(L10n.text("status.connected") == "已连接")
}
