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
    private var paused = false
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

    func setPaused(_ value: Bool) {
        lock.lock()
        paused = value
        lock.unlock()
        clipboard?.setPaused(value)
    }

    func isPaused() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return paused
    }

    @discardableResult
    func applyRemoteClipboard(mime: String, text: String?, rawBytes: Data) -> Bool {
        guard config.enable_clipboard, !isPaused() else { return false }
        return clipboard?.applyRemote(mime: mime, text: text, rawBytes: rawBytes) ?? false
    }

    private func forward(_ payload: Payload) {
        if isPaused() { return }
        send(payload)
    }
}

/// 菜单栏控制器：连接中继，采集剪贴板、短信和来电，并维护状态菜单。
@MainActor
final class MenuBarController: NSObject, NSApplicationDelegate {
    private let store = IdentityStore()
    private let contacts = ContactResolver()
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
    private var clipboardStatusItem: NSMenuItem!
    private var smsStatusItem: NSMenuItem!
    private var callStatusItem: NSMenuItem!
    private var pauseMenuItem: NSMenuItem!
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
        setupMenuBar()
        startServicesIfConfigured()
    }

    func applicationWillTerminate(_ notification: Notification) {
        focusWatcher?.stop()
        modules?.stop()
        relayClient?.stop()
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            btn.image = NSImage(systemSymbolName: "laptopcomputer.and.iphone", accessibilityDescription: "MacBridge")
        }

        let menu = NSMenu()
        connStatusMenuItem = NSMenuItem(title: L10n.connectionUnconfigured(), action: nil, keyEquivalent: "")
        connStatusMenuItem.isEnabled = false
        menu.addItem(connStatusMenuItem)

        clipboardStatusItem = disabledStatusItem(L10n.moduleLine(.clipboard, enabled: false, health: nil, paused: false))
        smsStatusItem = disabledStatusItem(L10n.moduleLine(.sms, enabled: false, health: nil, paused: false))
        callStatusItem = disabledStatusItem(L10n.moduleLine(.calls, enabled: false, health: nil, paused: false))
        menu.addItem(clipboardStatusItem)
        menu.addItem(smsStatusItem)
        menu.addItem(callStatusItem)

        menu.addItem(.separator())

        pauseMenuItem = NSMenuItem(title: L10n.pauseMenuTitle(paused: false, clipboard: true, sms: true, calls: true), action: #selector(togglePause), keyEquivalent: "p")
        pauseMenuItem.target = self
        menu.addItem(pauseMenuItem)

        let contactsItem = NSMenuItem(title: L10n.requestContacts(), action: #selector(requestContacts), keyEquivalent: "")
        contactsItem.target = self
        menu.addItem(contactsItem)

        let copyPubItem = NSMenuItem(title: L10n.copyPublicKey(), action: #selector(copyPublicKey), keyEquivalent: "")
        copyPubItem.target = self
        menu.addItem(copyPubItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: L10n.settings(), action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(title: L10n.quit(), action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        refreshMenuStatus()
    }

    private func startServicesIfConfigured() {
        guard let cfg = config else {
            connectionHold = .needsPairing
            connStatusMenuItem.title = L10n.connectionNeedsPairing()
            return
        }
        let id = identity!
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
                        self.publishFocus(force: true, onlyDeviceID: deviceID)
                        self.publishSettings(onlyDeviceID: deviceID)
                        self.replayClipboard(to: deviceID)
                    }
                }
            )
            relayClient = client
            client.start()
        } catch {
            connectionHold = .configError(error.localizedDescription)
            connStatusMenuItem.title = L10n.connectionConfigError(error.localizedDescription)
        }
        reloadCapture()
        let watcher = FocusWatcher { [weak self] _ in
            Task { @MainActor in
                self?.publishFocus(force: false)
            }
        }
        focusWatcher = watcher
        watcher.start()
        refreshMenuStatus()
    }

    /// 静音变化时发给所有已建立会话的 Linux。后上线的那一台由会话就绪回调单独补发。
    /// 暂停不拦截勿扰。相同的值在同一次会话里不重复群发。单播补发不改全局上次值。
    private func publishFocus(force: Bool, onlyDeviceID: String? = nil) {
        guard focusSessionReady, let value = focusWatcher?.current() else { return }
        let plan = FocusPublish.plan(force: force, unicast: onlyDeviceID != nil, lastSent: lastSentFocus, value: value)
        guard plan.send else { return }
        lastSentFocus = plan.lastSent
        relayClient?.sendPayload(Payload(
            type: ProtocolConst.msgTypeDoNotDisturb,
            dnd: DoNotDisturbState(enabled: value)
        ), onlyDeviceID: onlyDeviceID)
    }

    private func publishSettings(onlyDeviceID: String? = nil) {
        guard focusSessionReady, let cfg = config else { return }
        relayClient?.sendPayload(Payload(
            type: ProtocolConst.msgTypeSettingsSync,
            settings: cfg.sharedSettings()
        ), onlyDeviceID: onlyDeviceID)
    }

    private func commitSettings(_ updated: AgentConfig) {
        config = updated
        try? store.saveConfig(updated)
        reloadCapture()
        publishSettings()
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
        let window = SettingsWindow(config: cfg) { [weak self] updated in
            self?.commitSettings(updated)
        }
        settingsWindow = window
        window.show()
    }

    private func applyInbound(_ payload: Payload, localDeviceID: String) {
        if payload.type == ProtocolConst.msgTypeSettingsUpdate, let settings = payload.settings, let cfg = config {
            commitSettings(cfg.applying(settings))
            return
        }
        guard payload.type == ProtocolConst.msgTypeClipboard, let clip = payload.clipboard else { return }
        guard clip.origin_device_id != localDeviceID else { return }
        guard config?.enable_clipboard == true, modules?.isPaused() != true else { return }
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
        let paused = modules?.isPaused() == true
        clipboardStatusItem.title = L10n.moduleLine(.clipboard, enabled: cfg?.enable_clipboard == true, health: .active, paused: paused)
        smsStatusItem.title = L10n.moduleLine(.sms, enabled: cfg?.enable_sms == true, health: smsHealth, paused: false)
        callStatusItem.title = L10n.moduleLine(.calls, enabled: cfg?.enable_calls == true, health: callHealth, paused: false)
        pauseMenuItem.title = L10n.pauseMenuTitle(
            paused: paused,
            clipboard: cfg?.enable_clipboard == true,
            sms: cfg?.enable_sms == true,
            calls: cfg?.enable_calls == true
        )
        switch connectionHold {
        case .needsPairing:
            connStatusMenuItem.title = L10n.connectionNeedsPairing()
            return
        case .configError(let detail):
            connStatusMenuItem.title = L10n.connectionConfigError(detail)
            return
        case .followRelay:
            break
        }
        guard cfg != nil else { return }
        if currentStatus.e2eeReady {
            connStatusMenuItem.title = L10n.connectionE2EE()
        } else if currentStatus.connected && currentStatus.peerOnline {
            connStatusMenuItem.title = L10n.connectionHandshaking()
        } else if currentStatus.connected {
            connStatusMenuItem.title = L10n.connectionWaitingPeer()
        } else {
            connStatusMenuItem.title = L10n.connectionConnecting()
        }
    }

    private func disabledStatusItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func togglePause() {
        guard let modules else { return }
        modules.setPaused(!modules.isPaused())
        refreshMenuStatus()
    }

    @objc private func requestContacts() {
        contacts.requestAccessIfNeeded()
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
            print(created ? "已生成新的 MacBook Ed25519 身份密钥（已写入本地身份文件）。" : "已加载现有 MacBook Ed25519 身份密钥。")
            print("Device ID : \(id.deviceID)")
            print("Public Key: \(id.publicBase64)")
            if let relayURL = parseArgValue("--relay", in: args) {
                let pairID = parseArgValue("--pair-id", in: args) ?? "default"
                let code = try PairBundle(
                    relay_url: relayURL,
                    pair_id: pairID,
                    peer_role: ProtocolConst.roleMac,
                    peer_pub: id.publicBase64
                ).encodePairingString()
                print("发给 Fedora 的配对串: \(code)")
            }
        } catch {
            fputs("init failed: \(error)\n", stderr)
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
                    fputs("pair failed: pairing code must come from Linux\n", stderr)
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
            print("配对配置已写入: \(store.configFileURL.path)")
            print("双端安全核对指纹: \(fingerprint)")
            print("本机 Mac Public Key (填入 Relay): \(id.publicBase64)")
        } catch {
            fputs("pair failed: \(error)\n", stderr)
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
