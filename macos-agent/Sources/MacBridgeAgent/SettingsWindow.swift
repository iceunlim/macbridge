import AppKit
import Contacts
import MacBridgeCore
import ServiceManagement
import SwiftUI

enum DiskAccessState {
    case unused
    case checking
    case missing
    case granted
}

/// 菜单栏「设置…」。浮动窗口，不改变菜单栏应用的激活策略。
/// 改中继地址后用原密钥重连。验证码规则经端到端通道同步，不写进中继。
@MainActor
final class SettingsWindow: NSWindowController, NSWindowDelegate {
    private let model: SettingsFormModel

    init(
        config: AgentConfig,
        updater: UpdateController,
        diskAccess: @escaping () -> DiskAccessState,
        onClearHistory: @escaping () -> Bool,
        onSave: @escaping (AgentConfig) -> Void
    ) {
        let model = SettingsFormModel(config: config, diskAccess: diskAccess, onClearHistory: onClearHistory, onSave: onSave)
        self.model = model
        let hosting = NSHostingController(rootView: SettingsRoot(model: model, updater: updater))
        let window = KeyableWindow(contentViewController: hosting)
        window.title = L10n.text("settings.title")
        window.styleMask = [.titled, .closable, .resizable]
        window.level = .floating
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 560, height: 520))
        window.minSize = NSSize(width: 520, height: 440)
        super.init(window: window)
        window.delegate = self
        model.closeWindow = { [weak window] in window?.close() }
        model.reload(config)
        model.refreshPermissions()
        model.refreshLaunchAtLogin()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        model.refreshPermissions()
        model.refreshLaunchAtLogin()
    }

    func refreshPermissions() {
        model.refreshPermissions()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    func show() {
        guard let window else { return }
        window.level = .floating
        DispatchQueue.main.async {
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

private enum RelayTone {
    case idle
    case pending
    case ok
    case bad
}

@MainActor
private final class SettingsFormModel: ObservableObject {
    @Published var launchOn = false
    @Published var relay = ""
    @Published var result = ""
    @Published var tone = RelayTone.idle
    @Published var maxMiB = 10
    @Published var patterns = ""
    @Published var keywords = ""
    @Published var excluded = ""
    @Published var ignored = ""
    @Published var clipText = true
    @Published var clipRTF = true
    @Published var clipImage = true
    @Published var clipFiles = true
    @Published var lanDirect = true
    @Published var lanMaxMiB = 200
    @Published var markTransient = true
    @Published var historyEnabled = false
    @Published var historyMaxItems = HistoryLimits.defaultItems
    @Published var historyMaxMB = HistoryLimits.defaultMegabytes
    @Published var historyNote = ""
    @Published var disk = DiskAccessState.checking
    @Published var contacts = ContactsAccess.notDetermined

    fileprivate var closeWindow: () -> Void = {}
    private var config: AgentConfig
    private let diskAccess: () -> DiskAccessState
    private let onClearHistory: () -> Bool
    private let onSave: (AgentConfig) -> Void
    private var applyingLaunch = false
    private var historyNoteTask: Task<Void, Never>?

    init(
        config: AgentConfig,
        diskAccess: @escaping () -> DiskAccessState,
        onClearHistory: @escaping () -> Bool,
        onSave: @escaping (AgentConfig) -> Void
    ) {
        self.config = config
        self.diskAccess = diskAccess
        self.onClearHistory = onClearHistory
        self.onSave = onSave
    }

    func reload(_ config: AgentConfig) {
        self.config = config
        let shared = config.sharedSettings()
        relay = config.relay_url
        let mib = max(1, shared.max_clip_bytes / (1024 * 1024))
        maxMiB = min(1024, mib)
        patterns = SettingsText.render(lines: shared.otp_patterns)
        keywords = SettingsText.render(lines: shared.otp_keywords ?? [])
        excluded = SettingsText.render(lines: shared.otp_excluded_numbers)
        ignored = SettingsText.render(lines: config.ignored_apps)
        clipText = shared.clip_text
        clipRTF = shared.clip_rtf
        clipImage = shared.clip_image
        clipFiles = shared.clip_files
        lanDirect = shared.lan_direct_enabled
        let lanMiB = max(1, shared.lan_max_clip_bytes / (1024 * 1024))
        lanMaxMiB = min(1024, lanMiB)
        markTransient = shared.mark_transient
        historyEnabled = shared.history_enabled
        historyMaxItems = shared.history_max_items
        historyMaxMB = shared.history_max_mb
    }

    func refreshPermissions() {
        disk = diskAccess()
        contacts = ContactsAccess.current()
    }

    func refreshLaunchAtLogin() {
        applyingLaunch = true
        launchOn = SMAppService.mainApp.status == .enabled
        applyingLaunch = false
    }

    func setLaunch(_ on: Bool) {
        guard !applyingLaunch else { return }
        launchOn = on
        do {
            if on {
                try SMAppService.mainApp.register()
                if SMAppService.mainApp.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("登录项切换失败: \(error)")
        }
        refreshLaunchAtLogin()
    }

    func openDisk() {
        openPrivacy("Privacy_AllFiles")
    }

    func requestContacts() {
        switch ContactsAccess.current() {
        case .notDetermined:
            Task { @MainActor in
                _ = try? await CNContactStore().requestAccess(for: .contacts)
                self.refreshPermissions()
            }
        case .authorized:
            break
        case .limited, .denied, .restricted:
            openPrivacy("Privacy_Contacts")
        }
    }

    func testRelay() {
        let relay = relay.trimmingCharacters(in: .whitespacesAndNewlines)
        result = L10n.text("menu.testing")
        tone = .pending
        Task { @MainActor in
            let report = await RelayEndpoint.checkHealth(relayURL: relay)
            if report.ok {
                self.result = L10n.text("menu.relay_ok")
                self.tone = .ok
            } else if report.detail.isEmpty {
                self.result = L10n.text("settings.relay_invalid")
                self.tone = .bad
            } else {
                self.result = L10n.format("menu.relay_bad", [report.detail])
                self.tone = .bad
            }
        }
    }

    func save() {
        let relay = relay.trimmingCharacters(in: .whitespacesAndNewlines)
        guard RelayEndpoint.healthURL(from: relay) != nil else {
            result = L10n.text("settings.relay_invalid")
            tone = .bad
            return
        }
        let keywordLines = SettingsText.lines(keywords)
        let shared = SharedSettings(
            enable_clipboard: config.enable_clipboard,
            enable_sms: config.enable_sms,
            enable_calls: config.enable_calls,
            enable_focus: config.enable_focus,
            max_clip_bytes: max(1, maxMiB) * 1024 * 1024,
            otp_keywords: keywordLines.isEmpty ? nil : keywordLines,
            otp_patterns: SettingsText.lines(patterns),
            otp_excluded_numbers: SettingsText.lines(excluded),
            clip_text: clipText,
            clip_rtf: clipRTF,
            clip_image: clipImage,
            clip_files: clipFiles,
            lan_direct_enabled: lanDirect,
            lan_max_clip_bytes: max(1, lanMaxMiB) * 1024 * 1024,
            mark_transient: markTransient,
            history_enabled: historyEnabled,
            history_max_items: historyMaxItems,
            history_max_mb: historyMaxMB
        )
        var next = config.applying(shared)
        next.relay_url = relay
        let ignoredLines = SettingsText.lines(ignored)
        next.ignored_apps = ignoredLines.isEmpty ? AgentConfig.defaultIgnoredApps : ignoredLines
        config = next
        onSave(next)
        closeWindow()
    }

    func clearHistory() {
        guard onClearHistory() else { return }
        historyNote = L10n.text("settings.history_cleared")
        historyNoteTask?.cancel()
        historyNoteTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self.historyNote = ""
        }
    }

    private func openPrivacy(_ anchor: String) {
        let candidates = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)",
            "x-apple.systempreferences:com.apple.preference.security?\(anchor)",
        ]
        for raw in candidates {
            guard let url = URL(string: raw) else { continue }
            if NSWorkspace.shared.open(url) { return }
        }
    }
}

private struct SettingsRoot: View {
    @ObservedObject var model: SettingsFormModel
    @ObservedObject var updater: UpdateController

    var body: some View {
        VStack(spacing: 0) {
            TabView {
                GeneralSettings(model: model)
                    .tabItem { Label(L10n.text("settings.group_general"), systemImage: "gearshape") }
                OTPSettings(model: model)
                    .tabItem { Label(L10n.text("settings.group_otp"), systemImage: "number") }
                ClipboardSettings(model: model)
                    .tabItem { Label(L10n.text("settings.group_clipboard"), systemImage: "doc.on.clipboard") }
                UpdateSettings(updater: updater)
                    .tabItem { Label(L10n.text("settings.group_updates"), systemImage: "arrow.triangle.2.circlepath") }
            }
            Divider()
            HStack {
                Spacer()
                Button(L10n.text("settings.save"), action: model.save)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }
}

private struct GeneralSettings: View {
    @ObservedObject var model: SettingsFormModel

    var body: some View {
        Form {
            Section(L10n.text("settings.group_general")) {
                Toggle(L10n.text("settings.launch"), isOn: Binding(
                    get: { model.launchOn },
                    set: { model.setLaunch($0) }
                ))
            }
            Section(L10n.text("settings.perm")) {
                permissionRow(
                    title: L10n.text("settings.disk"),
                    tip: L10n.text("settings.disk_tip"),
                    status: diskStatus,
                    color: diskColor,
                    button: diskButton,
                    action: model.openDisk
                )
                permissionRow(
                    title: L10n.text("settings.contacts"),
                    tip: L10n.text("settings.contacts_tip"),
                    status: contactsStatus,
                    color: contactsColor,
                    button: contactsButton,
                    action: model.requestContacts
                )
            }
            Section(L10n.text("settings.relay")) {
                TextField("", text: $model.relay, prompt: Text("wss://host:9999/ws"))
                    .labelsHidden()
                HStack {
                    Button(L10n.text("settings.test"), action: model.testRelay)
                    Text(model.result)
                        .foregroundStyle(resultColor)
                        .lineLimit(1)
                        .help(model.result)
                    Spacer(minLength: 0)
                }
            }
        }
        .formStyle(.grouped)
        .padding(20)
    }

    private var diskStatus: String {
        switch model.disk {
        case .unused: return L10n.text("settings.perm_unused")
        case .checking: return L10n.text("settings.perm_checking")
        case .missing: return L10n.text("settings.perm_missing")
        case .granted: return L10n.text("settings.perm_granted")
        }
    }

    private var diskColor: Color {
        switch model.disk {
        case .missing: return .orange
        case .granted: return .green
        case .unused, .checking: return .secondary
        }
    }

    private var diskButton: String? {
        model.disk == .missing ? L10n.text("settings.perm_open") : nil
    }

    private var contactsStatus: String {
        switch model.contacts {
        case .notDetermined: return L10n.text("settings.perm_not_asked")
        case .authorized: return L10n.text("settings.perm_granted")
        case .limited: return L10n.text("settings.perm_limited")
        case .denied, .restricted: return L10n.text("settings.perm_denied")
        }
    }

    private var contactsColor: Color {
        switch model.contacts {
        case .authorized: return .green
        case .limited, .denied, .restricted: return .orange
        case .notDetermined: return .secondary
        }
    }

    private var contactsButton: String? {
        switch model.contacts {
        case .notDetermined: return L10n.text("settings.perm_ask")
        case .authorized: return nil
        case .limited, .denied, .restricted: return L10n.text("settings.perm_open")
        }
    }

    private var resultColor: Color {
        switch model.tone {
        case .ok: return .green
        case .bad: return .red
        case .idle, .pending: return .secondary
        }
    }
}

private struct OTPSettings: View {
    @ObservedObject var model: SettingsFormModel

    var body: some View {
        Form {
            Section(L10n.text("settings.otp_patterns")) {
                LinedEditor(text: $model.patterns, placeholder: L10n.text("settings.placeholder_patterns"), height: 88)
            }
            Section(L10n.text("settings.otp_keywords")) {
                LinedEditor(text: $model.keywords, placeholder: L10n.text("settings.placeholder_keywords"), height: 72)
            }
            Section(L10n.text("settings.otp_excluded")) {
                LinedEditor(text: $model.excluded, placeholder: L10n.text("settings.placeholder_excluded"), height: 72)
            }
        }
        .formStyle(.grouped)
        .padding(20)
    }
}

private struct ClipboardSettings: View {
    @ObservedObject var model: SettingsFormModel

    var body: some View {
        Form {
            Section(L10n.text("settings.clip_kinds")) {
                Toggle(L10n.text("settings.clip_text"), isOn: $model.clipText)
                Toggle(L10n.text("settings.clip_rtf"), isOn: $model.clipRTF)
                    .help(L10n.text("settings.clip_rtf_help"))
                Toggle(L10n.text("settings.clip_image"), isOn: $model.clipImage)
                Toggle(L10n.text("settings.clip_files"), isOn: $model.clipFiles)
            }
            Section(L10n.text("settings.group_clipboard")) {
                LabeledContent(L10n.text("settings.clip_limit")) {
                    HStack(spacing: 8) {
                        Text("\(model.maxMiB)")
                            .monospacedDigit()
                            .frame(minWidth: 32, alignment: .trailing)
                        Stepper("", value: $model.maxMiB, in: 1...1024)
                            .labelsHidden()
                    }
                }
                Toggle(L10n.text("settings.lan_direct"), isOn: $model.lanDirect)
                    LabeledContent(L10n.text("settings.lan_clip_limit")) {
                        HStack(spacing: 8) {
                            Text("\(model.lanMaxMiB)")
                                .monospacedDigit()
                                .frame(minWidth: 32, alignment: .trailing)
                            Stepper("", value: $model.lanMaxMiB, in: 1...1024)
                                .labelsHidden()
                        }
                    }
                    .help(L10n.text("settings.lan_clip_limit_help"))
                Toggle(L10n.text("settings.mark_transient"), isOn: $model.markTransient)
                    .help(L10n.text("settings.mark_transient_help"))
            }
            Section(L10n.text("settings.history_section")) {
                Toggle(L10n.text("settings.history_enabled"), isOn: $model.historyEnabled)
                    .help(L10n.text("settings.history_help"))
                if model.historyEnabled {
                    LabeledContent(L10n.text("settings.history_max_items")) {
                        HStack(spacing: 8) {
                            Text("\(model.historyMaxItems)")
                                .monospacedDigit()
                                .frame(minWidth: 40, alignment: .trailing)
                            Stepper("", value: $model.historyMaxItems, in: 10...1000, step: 10)
                                .labelsHidden()
                        }
                    }
                    LabeledContent(L10n.text("settings.history_max_mb")) {
                        HStack(spacing: 8) {
                            Text("\(model.historyMaxMB)")
                                .monospacedDigit()
                                .frame(minWidth: 40, alignment: .trailing)
                            Stepper("", value: $model.historyMaxMB, in: 20...2048, step: 20)
                                .labelsHidden()
                        }
                    }
                    Button(L10n.text("settings.history_clear"), action: model.clearHistory)
                    if !model.historyNote.isEmpty {
                        Text(model.historyNote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Section(L10n.text("settings.ignored_apps")) {
                LinedEditor(text: $model.ignored, placeholder: L10n.text("settings.placeholder_ignored"), height: 120)
            }
        }
        .formStyle(.grouped)
        .padding(20)
    }
}

private struct UpdateSettings: View {
    @ObservedObject var updater: UpdateController

    private var lastCheckText: String {
        guard let last = updater.lastCheck else { return L10n.text("update.never") }
        return L10n.format("update.last_check", [last.formatted(date: .abbreviated, time: .shortened)])
    }

    var body: some View {
        Form {
            Section(L10n.text("settings.group_updates")) {
                LabeledContent(L10n.text("update.current_version")) {
                    Text("v\(updater.currentVersion)")
                        .foregroundStyle(.secondary)
                }
                Toggle(L10n.text("update.auto_check"), isOn: $updater.autoCheckUpdates)
                HStack {
                    Button(L10n.text("update.check")) {
                        Task { await updater.check() }
                    }
                    .disabled(updater.isBusy)
                    Spacer()
                    Text(lastCheckText)
                        .foregroundStyle(.secondary)
                }
                statusView
                Text(L10n.text("update.fda_note"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding(20)
    }

    @ViewBuilder
    private var statusView: some View {
        switch updater.state {
        case .idle:
            EmptyView()
        case .checking:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.text("update.checking")).foregroundStyle(.secondary)
            }
        case .upToDate:
            Text(L10n.text("update.up_to_date")).foregroundStyle(.green)
        case .available(let info):
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.format("update.available", [info.version]))
                HStack {
                    Button(L10n.text("update.install")) {
                        Task { await updater.installAvailable() }
                    }
                    Button(L10n.text("update.open_page")) {
                        NSWorkspace.shared.open(info.pageURL)
                    }
                }
            }
        case .downloading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.text("update.downloading")).foregroundStyle(.secondary)
            }
        case .installing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.text("update.installing")).foregroundStyle(.secondary)
            }
        case .failed(let message):
            Text(message)
                .foregroundStyle(.red)
                .textSelection(.enabled)
        }
    }
}

private struct LinedEditor: View {
    @Binding var text: String
    let placeholder: String
    let height: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(.system(size: 13))
                .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
                .scrollContentBackground(.hidden)
            if text.isEmpty {
                Text(placeholder)
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: height, alignment: .topLeading)
                    .padding(.top, 8)
                    .padding(.leading, 5)
                    .padding(.trailing, 8)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .topLeading)
    }
}

private func permissionRow(
    title: String,
    tip: String,
    status: String,
    color: Color,
    button: String?,
    action: @escaping () -> Void
) -> some View {
    LabeledContent(title) {
        HStack(spacing: 8) {
            Text(status).foregroundStyle(color)
            if let button {
                Button(button, action: action)
            }
        }
    }
    .help(tip)
}

final class KeyableWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
