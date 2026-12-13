import AppKit
import Foundation
import MacBridgeCore

/// 按配置挂载剪贴板、短信和来电。各模块独立启停；某个模块待机只更新状态，不弹窗、不拖垮其他模块。
final class CaptureModules: @unchecked Sendable {
    let contacts: ContactResolver
    private let config: AgentConfig
    private let deviceID: String
    private let send: @Sendable (Payload) -> Void
    private let onHealth: @Sendable (_ module: L10n.Module, _ health: ModuleHealth) -> Void

    private let lock = NSLock()
    private var started = false
    private var clipboard: ClipboardWatcher?
    private var messages: MessagesWatcher?
    private var notifications: NotificationsWatcher?

    init(
        config: AgentConfig,
        deviceID: String,
        contacts: ContactResolver,
        send: @escaping @Sendable (Payload) -> Void,
        onHealth: @escaping @Sendable (_ module: L10n.Module, _ health: ModuleHealth) -> Void
    ) {
        self.config = config
        self.deviceID = deviceID
        self.contacts = contacts
        self.send = send
        self.onHealth = onHealth
    }

    func start() {
        lock.lock()
        if started {
            lock.unlock()
            return
        }
        started = true
        lock.unlock()

        if config.enable_clipboard {
            let origin = deviceID
            clipboard = ClipboardWatcher(ignoredBundleIDs: config.ignored_apps, maxBytes: config.max_clip_bytes) { [weak self] content in
                guard let self else { return }
                let sync = ClipboardSync(
                    origin_device_id: origin,
                    mime: content.mime,
                    sha256: content.sha256,
                    text: content.text,
                    data_b64: content.text == nil ? content.rawBytes.base64EncodedString() : nil,
                    source_app: content.sourceApp
                )
                self.forward(Payload(type: ProtocolConst.msgTypeClipboard, clipboard: sync))
            }
        }

        if config.enable_sms {
            messages = MessagesWatcher(
                contactResolver: contacts,
                otpKeywords: config.otp_keywords,
                otpPatterns: config.otp_patterns,
                otpExcludedNumbers: config.otp_excluded_numbers,
                onSMS: { [weak self] sms in
                    self?.forward(Payload(type: ProtocolConst.msgTypeSMS, sms: sms))
                },
                onHealthChange: { [weak self] health in
                    self?.onHealth(.sms, health)
                }
            )
        }

        if config.enable_calls {
            notifications = NotificationsWatcher(
                onCall: { [weak self] event in
                    self?.forward(Payload(type: ProtocolConst.msgTypeCall, call: event))
                },
                onHealthChange: { [weak self] health in
                    self?.onHealth(.calls, health)
                }
            )
        }

        clipboard?.start()
        messages?.start()
        notifications?.start()
    }

    func stop() {
        clipboard?.stop()
        messages?.stop()
        notifications?.stop()
        lock.lock()
        started = false
        lock.unlock()
    }

    @discardableResult
    func applyRemoteClipboard(mime: String, text: String?, rawBytes: Data) -> Bool {
        guard config.enable_clipboard else { return false }
        return clipboard?.applyRemote(mime: mime, text: text, rawBytes: rawBytes) ?? false
    }

    private func forward(_ payload: Payload) {
        send(payload)
    }
}

/// 菜单栏符号。形状和应用图标的无限循环一致，单色模板，随菜单栏深浅变色。
enum MenuSymbol {
    static let image: NSImage = {
        let side: CGFloat = 18
        let scale = side / 16
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { _ in
            let path = NSBezierPath()
            func curve(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat, _ x: CGFloat, _ y: CGFloat) {
                path.curve(
                    to: NSPoint(x: x * scale, y: y * scale),
                    controlPoint1: NSPoint(x: x1 * scale, y: y1 * scale),
                    controlPoint2: NSPoint(x: x2 * scale, y: y2 * scale)
                )
            }
            path.move(to: NSPoint(x: 8 * scale, y: 6.6 * scale))
            curve(9.05, 5.25, 10.1, 4, 11.6, 4)
            curve(13.75, 4, 15.25, 5.65, 15.25, 8)
            curve(15.25, 10.35, 13.75, 12, 11.6, 12)
            curve(10.1, 12, 9.05, 10.75, 8, 9.4)
            curve(6.95, 10.75, 5.9, 12, 4.4, 12)
            curve(2.25, 12, 0.75, 10.35, 0.75, 8)
            curve(0.75, 5.65, 2.25, 4, 4.4, 4)
            curve(5.9, 4, 6.95, 5.25, 8, 6.6)
            path.close()
            path.move(to: NSPoint(x: 4.4 * scale, y: 5.8 * scale))
            curve(3.25, 5.8, 2.55, 6.7, 2.55, 8)
            curve(2.55, 9.3, 3.25, 10.2, 4.4, 10.2)
            curve(5.3, 10.2, 6, 9.2, 6.8, 8)
            curve(6, 6.8, 5.3, 5.8, 4.4, 5.8)
            path.close()
            path.move(to: NSPoint(x: 11.6 * scale, y: 5.8 * scale))
            curve(10.7, 5.8, 10, 6.8, 9.2, 8)
            curve(10, 9.2, 10.7, 10.2, 11.6, 10.2)
            curve(12.75, 10.2, 13.45, 9.3, 13.45, 8)
            curve(13.45, 6.7, 12.75, 5.8, 11.6, 5.8)
            path.close()
            path.windingRule = .evenOdd
            NSColor.black.setFill()
            path.fill()
            return true
        }
        image.isTemplate = true
        return image
    }()
}

/// 菜单栏控制器：连接中继，采集剪贴板、短信和来电，并维护状态菜单。
@MainActor
final class MenuBarController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let store = IdentityStore()
    private let contacts = ContactResolver()
    private let updater = UpdateController()
    private var identity: IdentityKeyPair!
    private var config: AgentConfig?
    private var relayClient: RelayClient?
    private var modules: CaptureModules?
    private var focusWatcher: FocusWatcher?
    private var focusSessionReady = false
    private var lastSentFocus: Bool?
    private var lastClipboard: Payload?
    private var settingsWindow: SettingsWindow?

    private var statusItem: NSStatusItem!
    private var connStatusMenuItem: NSMenuItem!
    private var clipboardItem: NSMenuItem!
    private var smsItem: NSMenuItem!
    private var callsItem: NSMenuItem!
    private var focusMenuItem: NSMenuItem!
    private var currentStatus = BridgeStatus()
    private var connectionHold: ConnectionHold = .followRelay
    private var smsHealth: ModuleHealth?
    private var callHealth: ModuleHealth?

    private enum ConnectionHold {
        case followRelay
        case needsPairing
        case configError(String)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        do {
            identity = try store.loadOrCreateIdentity().identity
        } catch {
            fputs("Fatal: failed to load identity: \(error)\n", stderr)
            NSApp.terminate(nil)
            return
        }

        config = try? store.loadConfig()
        installEditMenu()
        setupMenuBar()
        startServicesIfConfigured()
        updater.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        focusWatcher?.stop()
        modules?.stop()
        relayClient?.stop()
    }

    /// 菜单栏程序没有系统编辑菜单。没有这项时，文本框收得到按键，但拷贝、粘贴、全选这些快捷键不会送到输入框。
    private func installEditMenu() {
        let edit = NSMenu()
        func item(_ title: String, _ action: Selector, _ key: String, shift: Bool = false) -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
            entry.keyEquivalentModifierMask = shift ? [.command, .shift] : .command
            return entry
        }
        edit.addItem(item(L10n.text("edit.undo"), Selector(("undo:")), "z"))
        edit.addItem(item(L10n.text("edit.redo"), Selector(("redo:")), "z", shift: true))
        edit.addItem(.separator())
        edit.addItem(item(L10n.text("edit.cut"), #selector(NSText.cut(_:)), "x"))
        edit.addItem(item(L10n.text("edit.copy"), #selector(NSText.copy(_:)), "c"))
        edit.addItem(item(L10n.text("edit.paste"), #selector(NSText.paste(_:)), "v"))
        edit.addItem(item(L10n.text("edit.select_all"), #selector(NSText.selectAll(_:)), "a"))
        let editItem = NSMenuItem()
        editItem.submenu = edit
        let main = NSMenu()
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            btn.image = MenuSymbol.image
            btn.image?.isTemplate = true
        }

        let menu = NSMenu()
        menu.delegate = self
        connStatusMenuItem = disabledStatusItem(L10n.text("status.unpaired_short"))
        menu.addItem(connStatusMenuItem)

        menu.addItem(.separator())
        clipboardItem = actionItem(L10n.text("menu.sync_clipboard"), #selector(toggleClipboardEnabled))
        smsItem = actionItem(L10n.text("menu.sync_sms"), #selector(toggleSMSEnabled))
        callsItem = actionItem(L10n.text("menu.sync_calls"), #selector(toggleCallsEnabled))
        menu.addItem(clipboardItem)
        menu.addItem(smsItem)
        menu.addItem(callsItem)
        focusMenuItem = actionItem(L10n.text("menu.sync_focus"), #selector(toggleFocusEnabled))
        focusMenuItem.toolTip = L10n.text("tip.focus")
        menu.addItem(focusMenuItem)

        menu.addItem(.separator())
        menu.addItem(actionItem(L10n.text("menu.rules"), #selector(openSettings)))
        menu.addItem(actionItem(L10n.text("menu.quit"), #selector(quitApp), key: "q"))

        statusItem.menu = menu
        refreshMenuStatus()
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshMenuStatus()
    }

    private func startServicesIfConfigured() {
        guard config != nil else {
            connectionHold = .needsPairing
            connStatusMenuItem.title = L10n.text("status.unpaired_short")
            return
        }
        startRelay()
        reloadCapture()
        if focusWatcher == nil {
            let watcher = FocusWatcher { [weak self] _ in
                Task { @MainActor in
                    self?.publishFocus(force: false)
                    self?.refreshMenuStatus()
                }
            }
            focusWatcher = watcher
            watcher.start()
        }
        refreshMenuStatus()
    }

    /// 用当前配置和同一把身份密钥连接中继。改地址时先停掉旧连接。
    private func startRelay() {
        guard let cfg = config, let id = identity else { return }
        relayClient?.stop()
        relayClient = nil
        do {
            let client = try RelayClient(
                config: cfg,
                identity: id,
                onPayload: { [weak self] payload in
                    Task { @MainActor in
                        self?.applyInbound(payload, localDeviceID: id.deviceID)
                    }
                },
                onStatusChange: { [weak self] st in
                    Task { @MainActor in
                        guard let self else { return }
                        self.currentStatus = st
                        if !st.e2eeReady {
                            self.focusSessionReady = false
                            self.lastSentFocus = nil
                        }
                        self.refreshMenuStatus()
                    }
                },
                onSessionReady: { [weak self] deviceID in
                    Task { @MainActor in
                        guard let self else { return }
                        self.focusSessionReady = true
                        if self.config?.enable_focus == true {
                            self.publishFocus(force: true, onlyDeviceID: deviceID)
                        } else {
                            // 主开关已关闭时补发 false，释放该 Linux 可能残留的勿扰锁存。
                            self.relayClient?.sendPayload(Payload(
                                type: ProtocolConst.msgTypeDoNotDisturb,
                                dnd: DoNotDisturbState(enabled: false)
                            ), onlyDeviceID: deviceID)
                        }
                        self.publishRules(onlyDeviceID: deviceID)
                        if self.config?.enable_clipboard == true {
                            self.replayClipboard(to: deviceID)
                        }
                    }
                }
            )
            relayClient = client
            connectionHold = .followRelay
            client.start()
        } catch {
            connectionHold = .configError(error.localizedDescription)
        }
    }

    private func restartRelay() {
        focusSessionReady = false
        lastSentFocus = nil
        currentStatus = BridgeStatus()
        startRelay()
    }

    /// 静音变化时发给所有已建立会话的 Linux。后上线的那一台由会话就绪回调单独补发。
    /// 暂停不拦截勿扰。相同的值在同一次会话里不重复群发。单播补发不改全局上次值。
    private func publishFocus(force: Bool, onlyDeviceID: String? = nil) {
        guard config?.enable_focus == true else { return }
        guard focusSessionReady, let value = focusWatcher?.current() else { return }
        let plan = FocusPublish.plan(force: force, unicast: onlyDeviceID != nil, lastSent: lastSentFocus, value: value)
        guard plan.send else { return }
        lastSentFocus = plan.lastSent
        relayClient?.sendPayload(Payload(
            type: ProtocolConst.msgTypeDoNotDisturb,
            dnd: DoNotDisturbState(enabled: value)
        ), onlyDeviceID: onlyDeviceID)
    }

    /// 把 Mac 上保存的规则发给 Linux。Linux 不能把这份记录再写回来。
    private func publishRules(onlyDeviceID: String? = nil) {
        guard focusSessionReady, let cfg = config else { return }
        relayClient?.sendPayload(Payload(
            type: ProtocolConst.msgTypeRulesState,
            settings: cfg.sharedSettings()
        ), onlyDeviceID: onlyDeviceID)
    }

    private func commitSettings(_ updated: AgentConfig, pushRules: Bool = false) {
        let previousURL = config?.relay_url
        config = updated
        try? store.saveConfig(updated)
        if previousURL != updated.relay_url {
            restartRelay()
            reloadCapture()
            refreshMenuStatus()
            return
        }
        reloadCapture()
        if pushRules {
            publishRules()
        }
    }

    private func reloadCapture() {
        guard let cfg = config, let id = identity else { return }
        modules?.stop()
        let capture = CaptureModules(
            config: cfg,
            deviceID: id.deviceID,
            contacts: contacts,
            send: { [weak self] payload in
                Task { @MainActor in
                    self?.rememberClipboard(payload)
                    self?.relayClient?.sendPayload(payload)
                }
            },
            onHealth: { [weak self] module, health in
                Task { @MainActor in
                    self?.applyModuleHealth(module, health)
                }
            }
        )
        modules = capture
        capture.start()
        refreshMenuStatus()
    }

    @objc private func openSettings() {
        guard let cfg = config else { return }
        settingsWindow?.window?.close()
        let window = SettingsWindow(config: cfg, updater: updater, diskAccess: { [weak self] in
            self?.currentDiskAccess() ?? .checking
        }) { [weak self] updated in
            self?.commitSettings(updated, pushRules: true)
        }
        settingsWindow = window
        window.show()
    }

    private func applyInbound(_ payload: Payload, localDeviceID: String) {
        if payload.type == ProtocolConst.msgTypeRulesGet {
            publishRules()
            return
        }
        if payload.type == ProtocolConst.msgTypeRulesPut, let settings = payload.settings, var cfg = config {
            let keywords = settings.otp_keywords ?? []
            cfg.max_clip_bytes = settings.max_clip_bytes > 0 ? settings.max_clip_bytes : cfg.max_clip_bytes
            cfg.otp_keywords = keywords.isEmpty ? nil : keywords
            cfg.otp_patterns = settings.otp_patterns
            cfg.otp_excluded_numbers = settings.otp_excluded_numbers
            commitSettings(cfg, pushRules: true)
            return
        }
        guard payload.type == ProtocolConst.msgTypeClipboard, let clip = payload.clipboard else { return }
        guard clip.origin_device_id != localDeviceID else { return }
        guard config?.enable_clipboard == true else { return }
        let wrote: Bool
        if clip.mime.hasPrefix("text/"), let txt = clip.text {
            wrote = modules?.applyRemoteClipboard(mime: clip.mime, text: txt, rawBytes: Data(txt.utf8)) ?? false
        } else if let b64 = clip.data_b64, let raw = Data(base64Encoded: b64) {
            wrote = modules?.applyRemoteClipboard(mime: clip.mime, text: nil, rawBytes: raw) ?? false
        } else {
            wrote = false
        }
        // 写进本机剪贴板后，把同一份转给其他 Linux。来源设备不收回，避免自己的复制再触发一次。
        if wrote {
            rememberClipboard(payload)
            relayClient?.sendPayload(payload, exceptDeviceID: clip.origin_device_id)
        }
    }

    private func rememberClipboard(_ payload: Payload) {
        guard payload.type == ProtocolConst.msgTypeClipboard, payload.clipboard != nil else { return }
        lastClipboard = payload
    }

    /// 后连上的 Linux 立刻拿到当前剪贴板、设置和勿扰，不必等下一次变化。
    private func replayClipboard(to deviceID: String) {
        guard let localID = identity?.deviceID else { return }
        guard let payload = ClipboardReplay.forDevice(lastClipboard, deviceID: deviceID, localDeviceID: localID) else { return }
        relayClient?.sendPayload(payload, onlyDeviceID: deviceID)
    }

    private func applyModuleHealth(_ module: L10n.Module, _ health: ModuleHealth) {
        switch module {
        case .sms: smsHealth = health
        case .calls: callHealth = health
        case .clipboard: break
        }
        refreshMenuStatus()
    }

    private func refreshMenuStatus() {
        let cfg = config
        let hasConfig = cfg != nil
        clipboardItem.isEnabled = hasConfig
        smsItem.isEnabled = hasConfig
        callsItem.isEnabled = hasConfig
        focusMenuItem.isEnabled = hasConfig
        clipboardItem.state = cfg?.enable_clipboard == true ? .on : .off
        smsItem.state = cfg?.enable_sms == true ? .on : .off
        callsItem.state = cfg?.enable_calls == true ? .on : .off
        focusMenuItem.state = cfg?.enable_focus == true ? .on : .off
        clipboardItem.toolTip = L10n.text("tip.clipboard")
        smsItem.toolTip = switchTip("tip.sms", health: smsHealth, enabled: cfg?.enable_sms == true)
        callsItem.toolTip = switchTip("tip.calls", health: callHealth, enabled: cfg?.enable_calls == true)
        focusMenuItem.toolTip = L10n.text("tip.focus")
        settingsWindow?.refreshPermissions()
        switch connectionHold {
        case .needsPairing:
            connStatusMenuItem.title = L10n.text("status.unpaired_short")
            return
        case .configError:
            connStatusMenuItem.title = L10n.text("status.error_short")
            return
        case .followRelay:
            break
        }
        guard cfg != nil else { return }
        if currentStatus.e2eeReady {
            connStatusMenuItem.title = L10n.text("status.connected")
        } else if currentStatus.connected && currentStatus.peerOnline {
            connStatusMenuItem.title = L10n.text("status.handshake_short")
        } else if currentStatus.connected {
            connStatusMenuItem.title = L10n.text("status.waiting_short")
        } else {
            connStatusMenuItem.title = L10n.text("status.connecting_short")
        }
    }

    private func switchTip(_ key: String, health: ModuleHealth?, enabled: Bool) -> String {
        let base = L10n.text(key)
        guard enabled, case .standby(let reason) = health else { return base }
        return base + "\n" + reason
    }

    private func currentDiskAccess() -> DiskAccessState {
        let smsOn = config?.enable_sms == true
        let callsOn = config?.enable_calls == true
        if !smsOn && !callsOn { return .unused }
        if isDiskAccessFailure(smsOn ? smsHealth : nil) || isDiskAccessFailure(callsOn ? callHealth : nil) {
            return .missing
        }
        if (smsOn && smsHealth == nil) || (callsOn && callHealth == nil) { return .checking }
        return .granted
    }

    private func disabledStatusItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func actionItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func isDiskAccessFailure(_ health: ModuleHealth?) -> Bool {
        guard case .standby(let reason) = health else { return false }
        return reason == L10n.text("error.fda") || reason == L10n.text("error.notifications_unauthorized")
    }

    @objc private func toggleClipboardEnabled() {
        toggleModule { $0.enable_clipboard.toggle() }
    }

    @objc private func toggleSMSEnabled() {
        toggleModule { $0.enable_sms.toggle() }
    }

    @objc private func toggleCallsEnabled() {
        toggleModule { $0.enable_calls.toggle() }
    }

    @objc private func toggleFocusEnabled() {
        guard var cfg = config else { return }
        cfg.enable_focus.toggle()
        config = cfg
        try? store.saveConfig(cfg)
        lastSentFocus = nil
        if cfg.enable_focus {
            publishFocus(force: true)
        } else if focusSessionReady {
            relayClient?.sendPayload(Payload(
                type: ProtocolConst.msgTypeDoNotDisturb,
                dnd: DoNotDisturbState(enabled: false)
            ))
            lastSentFocus = false
        }
        publishRules()
        refreshMenuStatus()
    }

    private func toggleModule(_ change: (inout AgentConfig) -> Void) {
        guard var cfg = config else { return }
        change(&cfg)
        commitSettings(cfg, pushRules: true)
    }

    @objc private func copyPublicKey() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(identity.publicBase64, forType: .string)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - CLI 入口

func parseArgValue(_ flag: String, in args: [String]) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

@MainActor
func runCLIOrMenuBar() {
    let args = Array(CommandLine.arguments.dropFirst())
    let store = IdentityStore()

    guard let cmd = args.first else {
        let app = NSApplication.shared
        let delegate = MenuBarController()
        app.delegate = delegate
        app.run()
        return
    }

    switch cmd {
    case "init":
        do {
            let (id, created) = try store.loadOrCreateIdentity()
            print(L10n.text(created ? "mac.cli.init_created" : "mac.cli.init_loaded"))
            print(L10n.format("mac.cli.device_id", [id.deviceID]))
            print(L10n.format("mac.cli.public_key", [id.publicBase64]))
            if let relayURL = parseArgValue("--relay", in: args) {
                let pairID = parseArgValue("--pair-id", in: args) ?? "default"
                let code = try PairBundle(
                    relay_url: relayURL,
                    pair_id: pairID,
                    peer_role: ProtocolConst.roleMac,
                    peer_pub: id.publicBase64
                ).encodePairingString()
                print(L10n.format("mac.cli.pair_for_linux", [code]))
            }
        } catch {
            fputs(L10n.format("mac.cli.init_failed", ["\(error)"]) + "\n", stderr)
            exit(1)
        }

    case "pair":
        do {
            let (id, _) = try store.loadOrCreateIdentity()
            let existing = try? store.loadConfig()
            let relayURL: String
            let pairID: String
            let peerPub: String
            if let code = parseArgValue("--code", in: args) {
                let bundle = try PairBundle.decodePairingString(code)
                guard AgentConfig.isLinuxPairingRole(bundle.peer_role) else {
                    fputs(L10n.text("mac.cli.pair_role") + "\n", stderr)
                    exit(1)
                }
                relayURL = bundle.relay_url
                pairID = bundle.pair_id
                peerPub = bundle.peer_pub
            } else {
                guard let relay = parseArgValue("--relay", in: args),
                      let pub = parseArgValue("--peer-pub", in: args) else {
                    fputs("Usage: MacBridgeAgent pair --code <macbridge1:...> OR --relay <wss://...> --peer-pub <b64> [--pair-id default]\n", stderr)
                    exit(1)
                }
                relayURL = relay
                pairID = parseArgValue("--pair-id", in: args) ?? "default"
                peerPub = pub
            }
            let (cfg, fingerprint) = try AgentConfig.mergingLinuxPeer(
                existing: existing,
                relayURL: relayURL,
                pairID: pairID,
                peerPub: peerPub,
                localPublicKey: id.publicKey.rawRepresentation
            )
            try store.saveConfig(cfg)
            print(L10n.format("mac.cli.pair_written", [store.configFileURL.path]))
            print(L10n.format("mac.cli.fingerprint", [fingerprint]))
            print(L10n.format("mac.cli.public_key_for_relay", [id.publicBase64]))
        } catch {
            fputs(L10n.format("mac.cli.pair_failed", ["\(error)"]) + "\n", stderr)
            exit(1)
        }

    default:
        print("""
        Usage: MacBridgeAgent [command]
          (no args)     Start macOS Menu Bar app
          init          Generate/show Ed25519 identity key (add --relay wss://... to print pairing string)
          pair          Bind Fedora peer public key (--code <macbridge1:...> or --relay & --peer-pub)
        """)
    }
}

runCLIOrMenuBar()
