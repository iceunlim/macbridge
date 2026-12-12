import AppKit
import Foundation
import MacBridgeCore

/// 按配置挂载剪贴板、短信、来电、通知。各模块独立启停；某个模块待机只更新状态，不弹窗、不拖垮其他模块。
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
    private var calls: CallWatcher?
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
            calls = CallWatcher(onEvent: { [weak self] event in
                self?.forward(Payload(type: ProtocolConst.msgTypeCall, call: event))
            }, onHealthChange: { [weak self] health in
                self?.onHealth(.calls, health)
            })
        }

        if config.enable_notifications {
            notifications = NotificationsWatcher(
                onlyIPhoneNotifications: config.only_iphone_notifications,
                blockedBundleIDs: Set(config.blocked_notification_bundles),
                allowedBundleIDs: config.allowed_notification_bundles.map { Set($0) },
                appNameOverrides: config.app_name_overrides,
                onNotification: { [weak self] note in
                    self?.forward(Payload(type: ProtocolConst.msgTypeAppNotification, app_notification: note))
                },
                onCallNotification: { [weak self] bundleID, title, subtitle, body in
                    self?.calls?.ingestCallNotification(bundleID: bundleID, title: title, subtitle: subtitle, body: body)
                },
                onHealthChange: { [weak self] health in
                    self?.onHealth(.notifications, health)
                }
            )
        }

        clipboard?.start()
        messages?.start()
        calls?.start()
        notifications?.start()
    }

    func stop() {
        clipboard?.stop()
        messages?.stop()
        calls?.stop()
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

    func applyRemoteClipboard(mime: String, text: String?, rawBytes: Data) {
        guard config.enable_clipboard, !isPaused() else { return }
        clipboard?.applyRemote(mime: mime, text: text, rawBytes: rawBytes)
    }

    private func forward(_ payload: Payload) {
        if isPaused() { return }
        send(payload)
    }
}

// 轻量控制器，同时支撑 CLI 模式与菜单栏常驻 App 模式。
@MainActor
final class MenuBarController: NSObject, NSApplicationDelegate {
    private let store = IdentityStore()
    private let contacts = ContactResolver()
    private var identity: IdentityKeyPair!
    private var config: AgentConfig?
    private var relayClient: RelayClient?
    private var modules: CaptureModules?

    private var statusItem: NSStatusItem!
    private var connStatusMenuItem: NSMenuItem!
    private var clipboardStatusItem: NSMenuItem!
    private var smsStatusItem: NSMenuItem!
    private var callStatusItem: NSMenuItem!
    private var notificationStatusItem: NSMenuItem!
    private var pauseMenuItem: NSMenuItem!
    private var currentStatus = BridgeStatus()
    private var connectionHold: ConnectionHold = .followRelay
    private var smsHealth: ModuleHealth?
    private var callHealth: ModuleHealth?
    private var notificationHealth: ModuleHealth?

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
        notificationStatusItem = disabledStatusItem(L10n.moduleLine(.notifications, enabled: false, health: nil, paused: false))
        menu.addItem(clipboardStatusItem)
        menu.addItem(smsStatusItem)
        menu.addItem(callStatusItem)
        menu.addItem(notificationStatusItem)

        menu.addItem(.separator())

        pauseMenuItem = NSMenuItem(title: L10n.pauseMenuTitle(paused: false, clipboard: true, sms: true, calls: true, notifications: true), action: #selector(togglePause), keyEquivalent: "p")
        pauseMenuItem.target = self
        menu.addItem(pauseMenuItem)

        let contactsItem = NSMenuItem(title: L10n.requestContacts(), action: #selector(requestContacts), keyEquivalent: "")
        contactsItem.target = self
        menu.addItem(contactsItem)

        let copyPubItem = NSMenuItem(title: L10n.copyPublicKey(), action: #selector(copyPublicKey), keyEquivalent: "")
        copyPubItem.target = self
        menu.addItem(copyPubItem)

        menu.addItem(.separator())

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
        let capture = CaptureModules(
            config: cfg,
            deviceID: id.deviceID,
            contacts: contacts,
            send: { [weak self] payload in
                Task { @MainActor in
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
                        self?.currentStatus = st
                        self?.refreshMenuStatus()
                    }
                }
            )
            relayClient = client
            client.start()
        } catch {
            connectionHold = .configError(error.localizedDescription)
            connStatusMenuItem.title = L10n.connectionConfigError(error.localizedDescription)
        }
        capture.start()
        refreshMenuStatus()
    }

    private func applyInbound(_ payload: Payload, localDeviceID: String) {
        guard payload.type == ProtocolConst.msgTypeClipboard, let clip = payload.clipboard else { return }
        guard clip.origin_device_id != localDeviceID else { return }
        guard config?.enable_clipboard == true, modules?.isPaused() != true else { return }
        if clip.mime.hasPrefix("text/"), let txt = clip.text {
            modules?.applyRemoteClipboard(mime: clip.mime, text: txt, rawBytes: Data(txt.utf8))
        } else if let b64 = clip.data_b64, let raw = Data(base64Encoded: b64) {
            modules?.applyRemoteClipboard(mime: clip.mime, text: nil, rawBytes: raw)
        }
    }

    private func applyModuleHealth(_ module: L10n.Module, _ health: ModuleHealth) {
        switch module {
        case .sms: smsHealth = health
        case .calls: callHealth = health
        case .notifications: notificationHealth = health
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
        notificationStatusItem.title = L10n.moduleLine(.notifications, enabled: cfg?.enable_notifications == true, health: notificationHealth, paused: false)
        pauseMenuItem.title = L10n.pauseMenuTitle(
            paused: paused,
            clipboard: cfg?.enable_clipboard == true,
            sms: cfg?.enable_sms == true,
            calls: cfg?.enable_calls == true,
            notifications: cfg?.enable_notifications == true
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

final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T?
    var value: T? {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); defer { lock.unlock() }; _value = newValue }
    }
}

private func healthText(_ health: ModuleHealth) -> String {
    L10n.healthSummary(health)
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
            let cfg: AgentConfig
            if let code = parseArgValue("--code", in: args) {
                let bundle = try PairBundle.decodePairingString(code)
                cfg = AgentConfig(relay_url: bundle.relay_url, pair_id: bundle.pair_id, peer_pub: bundle.peer_pub)
            } else {
                guard let relayURL = parseArgValue("--relay", in: args),
                      let peerPub = parseArgValue("--peer-pub", in: args) else {
                    fputs("Usage: MacBridgeAgent pair --code <macbridge1:...> OR --relay <wss://...> --peer-pub <b64> [--pair-id default]\n", stderr)
                    exit(1)
                }
                let pairID = parseArgValue("--pair-id", in: args) ?? "default"
                cfg = AgentConfig(relay_url: relayURL, pair_id: pairID, peer_pub: peerPub)
            }
            let linuxPub = try IdentityKeyPair.parsePublicKey(base64: cfg.peer_pub)
            try store.saveConfig(cfg)
            let fp = IdentityKeyPair.pairFingerprint(pubA: id.publicKey.rawRepresentation, pubB: linuxPub.rawRepresentation)
            print("配对配置已写入: \(store.configFileURL.path)")
            print("双端安全核对指纹: \(fp)")
            print("本机 Mac Public Key (填入 Relay): \(id.publicBase64)")
        } catch {
            fputs("pair failed: \(error)\n", stderr)
            exit(1)
        }

    case "run-headless":
        do {
            let (id, _) = try store.loadOrCreateIdentity()
            let cfg: AgentConfig
            if let customCfg = parseArgValue("--config", in: args) {
                let raw = try Data(contentsOf: URL(fileURLWithPath: customCfg))
                cfg = try JSONDecoder().decode(AgentConfig.self, from: raw)
            } else {
                cfg = try store.loadConfig()
            }

            let clientBox = LockedBox<RelayClient>()
            let contacts = ContactResolver()
            let modules = CaptureModules(
                config: cfg,
                deviceID: id.deviceID,
                contacts: contacts,
                send: { payload in
                    clientBox.value?.sendPayload(payload)
                    switch payload.type {
                    case ProtocolConst.msgTypeClipboard:
                        fputs("[MacBridge] sent clipboard\n", stderr)
                    case ProtocolConst.msgTypeSMS:
                        fputs("[MacBridge] sent sms\n", stderr)
                    case ProtocolConst.msgTypeCall:
                        fputs("[MacBridge] sent call\n", stderr)
                    case ProtocolConst.msgTypeAppNotification:
                        fputs("[MacBridge] sent notification\n", stderr)
                    default:
                        break
                    }
                },
                onHealth: { module, health in
                    fputs("[MacBridge] \(L10n.moduleName(module)): \(healthText(health))\n", stderr)
                }
            )

            let client = try RelayClient(
                config: cfg,
                identity: id,
                onPayload: { payload in
                    if payload.type == ProtocolConst.msgTypeClipboard, let clip = payload.clipboard {
                        guard clip.origin_device_id != id.deviceID else { return }
                        if clip.mime.hasPrefix("text/"), let txt = clip.text {
                            modules.applyRemoteClipboard(mime: clip.mime, text: txt, rawBytes: Data(txt.utf8))
                            fputs("[MacBridge] applied text clipboard from Fedora (\(txt.utf8.count) bytes)\n", stderr)
                        } else if let b64 = clip.data_b64, let raw = Data(base64Encoded: b64) {
                            modules.applyRemoteClipboard(mime: clip.mime, text: nil, rawBytes: raw)
                            fputs("[MacBridge] applied binary clipboard from Fedora (\(raw.count) bytes)\n", stderr)
                        }
                    }
                },
                onStatusChange: { st in
                    fputs("[MacBridge] status connected=\(st.connected) peerOnline=\(st.peerOnline) e2eeReady=\(st.e2eeReady)\n", stderr)
                }
            )
            clientBox.value = client
            modules.start()
            client.start()
            fputs("[MacBridge] headless agent running (device_id=\(id.deviceID), relay=\(cfg.relay_url))\n", stderr)
            RunLoop.main.run()
        } catch {
            fputs("run-headless failed: \(error)\n", stderr)
            exit(1)
        }

    default:
        print("""
        Usage: MacBridgeAgent [command]
          (no args)     Start macOS Menu Bar app
          init          Generate/show Ed25519 identity key (add --relay wss://... to print pairing string)
          pair          Bind Fedora peer public key (--code <macbridge1:...> or --relay & --peer-pub)
          run-headless  Run without GUI menu bar (useful for CLI testing)
        """)
    }
}

runCLIOrMenuBar()
