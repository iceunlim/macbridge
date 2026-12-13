import AppKit
import Foundation
import MacBridgeCore

/// 按配置挂载剪贴板、短信和来电。各模块独立启停；某个模块待机只更新状态，不弹窗、不拖垮其他模块。
final class CaptureModules: @unchecked Sendable {
    let contacts: ContactResolver
    private let config: AgentConfig
    private let deviceID: String
    private let send: @Sendable (Payload, Data) -> Void
    private let hasOnlinePeer: @Sendable () -> Bool
    private let byteLimit: @Sendable () -> Int
    private let onLocalClipboard: @Sendable (ClipboardContent) -> Void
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
        send: @escaping @Sendable (Payload, Data) -> Void,
        hasOnlinePeer: @escaping @Sendable () -> Bool = { true },
        byteLimit: @escaping @Sendable () -> Int = { ProtocolConst.maxClipboardBytes },
        onLocalClipboard: @escaping @Sendable (ClipboardContent) -> Void = { _ in },
        onHealth: @escaping @Sendable (_ module: L10n.Module, _ health: ModuleHealth) -> Void
    ) {
        self.config = config
        self.deviceID = deviceID
        self.contacts = contacts
        self.send = send
        self.hasOnlinePeer = hasOnlinePeer
        self.byteLimit = byteLimit
        self.onLocalClipboard = onLocalClipboard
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
            clipboard = ClipboardWatcher(
                ignoredBundleIDs: config.ignored_apps,
                maxBytes: config.max_clip_bytes,
                byteLimit: byteLimit,
                clipText: config.clip_text,
                clipRTF: config.clip_rtf,
                clipImage: config.clip_image,
                clipFiles: config.clip_files,
                hasOnlinePeer: hasOnlinePeer,
                onLocalChange: onLocalClipboard
            )
        }

        if config.enable_sms {
            messages = MessagesWatcher(
                contactResolver: contacts,
                otpKeywords: config.otp_keywords,
                otpPatterns: config.otp_patterns,
                otpExcludedNumbers: config.otp_excluded_numbers,
                onSMS: { [weak self] sms in
                    self?.forward(Payload(type: ProtocolConst.msgTypeSMS, sms: sms), body: Data())
                },
                onHealthChange: { [weak self] health in
                    self?.onHealth(.sms, health)
                }
            )
        }

        if config.enable_calls {
            notifications = NotificationsWatcher(
                onCall: { [weak self] event in
                    self?.forward(Payload(type: ProtocolConst.msgTypeCall, call: event), body: Data())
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
    func applyRemoteClipboard(
        mime: String,
        text: String?,
        textFallback: String?,
        rawBytes: Data,
        sha256: String
    ) -> Bool {
        guard config.enable_clipboard else { return false }
        return clipboard?.applyRemote(
            mime: mime,
            text: text,
            textFallback: textFallback,
            rawBytes: rawBytes,
            sha256: sha256
        ) ?? false
    }

    var hasClipboard: Bool { clipboard != nil }

    @discardableResult
    func installHistory(mime: String, text: String?, textFallback: String?, rawBytes: Data, sha256: String) -> Bool {
        clipboard?.installLocal(mime: mime, text: text, textFallback: textFallback, rawBytes: rawBytes, sha256: sha256) ?? false
    }

    @discardableResult
    func applyRemoteOffer(
        _ offer: ClipOffer,
        markTransient: Bool,
        pull: @escaping @Sendable (String) -> Result<Data, Error>,
        onPulled: (@Sendable (ClipOffer, Data) -> Void)? = nil
    ) -> Bool {
        guard config.enable_clipboard else { return false }
        return clipboard?.applyRemoteOffer(offer, markTransient: markTransient, pull: pull, onPulled: onPulled) ?? false
    }

    func clearSentClipboardHash() {
        clipboard?.clearLastSentHash()
    }

    private func forward(_ payload: Payload, body: Data) {
        send(payload, body)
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
    private var lanServer: LANServer?
    private let router = SessionRouter()
    private var clipExchange: ClipExchange?
    private let lanPeerIDs = IDSet()
    private let relayPeerIDs = IDSet()
    private let pullLimit = IntBox(ProtocolConst.defaultLANMaxClipBytes)
    private var latestEndpoints: LANEndpoints?
    private var localOffer: ClipOffer?
    private var remoteOffer: ClipOffer?
    private var modules: CaptureModules?
    private var focusWatcher: FocusWatcher?
    private var focusSessionReady = false
    private var lastSentFocus: Bool?
    private var lastClipboard: Payload?
    private var lastClipboardBody = Data()
    private let peerOnline = OnlineFlag()
    private var settingsWindow: SettingsWindow?
    private var historyWindow: HistoryWindow?
    private var historyStore: ClipboardHistoryStore?

    private var statusItem: NSStatusItem!
    private var connStatusMenuItem: NSMenuItem!
    private var clipboardItem: NSMenuItem!
    private var historyItem: NSMenuItem!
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
        lanServer?.stop()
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
        historyItem = actionItem(L10n.text("menu.history"), #selector(openHistory))
        historyItem.isHidden = true
        menu.addItem(historyItem)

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
        ensureClipExchange()
        do {
            let exchange = clipExchange
            let client = try RelayClient(
                config: cfg,
                identity: id,
                onPayload: { [weak self] payload, body, deviceID in
                    if payload.type == ProtocolConst.msgTypeClipOffer, let offer = payload.clip_offer {
                        exchange?.rememberRemote(offer, from: deviceID)
                    }
                    if exchange?.ingest(payload: payload, body: body, from: deviceID) == true {
                        return
                    }
                    Task { @MainActor in
                        self?.applyInbound(payload, body: body, from: deviceID, localDeviceID: id.deviceID)
                    }
                },
                onStatusChange: { [weak self] st in
                    Task { @MainActor in
                        guard let self else { return }
                        self.peerOnline.set(st.peerOnline)
                        self.currentStatus = st
                        self.relayPeerIDs.set(self.relayClient?.sessionDeviceIDs() ?? [])
                        self.refreshPullLimit()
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
                        self.relayPeerIDs.set(self.relayClient?.sessionDeviceIDs() ?? [])
                        self.bindRouter()
                        if self.config?.enable_focus == true {
                            self.publishFocus(force: true, onlyDeviceID: deviceID)
                        } else {
                            // 主开关已关闭时补发 false，释放该 Linux 可能残留的勿扰锁存。
                            self.router.deliver(payload: Payload(
                                type: ProtocolConst.msgTypeDoNotDisturb,
                                dnd: DoNotDisturbState(enabled: false)
                            ), onlyDeviceID: deviceID)
                        }
                        self.publishRules(onlyDeviceID: deviceID)
                        self.sendEndpoints(to: deviceID)
                        self.modules?.clearSentClipboardHash()
                        if self.config?.enable_clipboard == true {
                            self.replayClipboard(to: deviceID)
                        }
                    }
                }
            )
            relayClient = client
            bindRouter()
            connectionHold = .followRelay
            client.start()
            startLAN()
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
        router.deliver(payload: Payload(
            type: ProtocolConst.msgTypeDoNotDisturb,
            dnd: DoNotDisturbState(enabled: value)
        ), onlyDeviceID: onlyDeviceID)
    }

    /// 把 Mac 上保存的规则发给 Linux。Linux 不能把这份记录再写回来。
    private func publishRules(onlyDeviceID: String? = nil) {
        guard focusSessionReady, let cfg = config else { return }
        router.deliver(payload: Payload(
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
        refreshPullLimit()
        syncLANServer()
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
            send: { [weak self] payload, body in
                Task { @MainActor in
                    self?.router.deliver(payload: payload, body: body)
                }
            },
            hasOnlinePeer: { [flag = peerOnline] in
                flag.get()
            },
            byteLimit: { [lanPeerIDs, relayCap = cfg.max_clip_bytes, lanCap = cfg.lanClipLimit()] in
                if lanPeerIDs.get().isEmpty { return relayCap }
                return max(relayCap, lanCap)
            },
            onLocalClipboard: { [weak self] content in
                Task { @MainActor in
                    self?.publishLocalClipboard(content)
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
        }, onClearHistory: { [weak self] in
            self?.clearHistoryNow() ?? false
        }) { [weak self] updated in
            self?.commitSettings(updated, pushRules: true)
        }
        settingsWindow = window
        window.show()
    }

    private func applyInbound(_ payload: Payload, body: Data, from deviceID: String, localDeviceID: String) {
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
            cfg.clip_text = settings.clip_text
            cfg.clip_rtf = settings.clip_rtf
            cfg.clip_image = settings.clip_image
            cfg.clip_files = settings.clip_files
            cfg.lan_direct_enabled = settings.lan_direct_enabled
            cfg.lan_max_clip_bytes = settings.lan_max_clip_bytes > 0 ? settings.lan_max_clip_bytes : cfg.lan_max_clip_bytes
            cfg.mark_transient = settings.mark_transient
            cfg.history_enabled = settings.history_enabled
            cfg.history_max_items = HistoryLimits.items(settings.history_max_items)
            cfg.history_max_mb = HistoryLimits.megabytes(settings.history_max_mb)
            commitSettings(cfg, pushRules: true)
            return
        }
        if payload.type == ProtocolConst.msgTypeHistoryList, let req = payload.history_list {
            replyHistoryList(req, to: deviceID)
            return
        }
        if payload.type == ProtocolConst.msgTypeHistoryAction, let action = payload.history_action {
            performHistoryAction(action, requester: deviceID, localDeviceID: localDeviceID)
            return
        }
        if payload.type == ProtocolConst.msgTypeClipOffer, let offer = payload.clip_offer {
            guard offer.origin_device_id != localDeviceID, config?.enable_clipboard == true else { return }
            remoteOffer = offer
            localOffer = nil
            lastClipboard = nil
            lastClipboardBody = Data()
            let mark = config?.mark_transient == true
            let exchange = clipExchange
            _ = modules?.applyRemoteOffer(offer, markTransient: mark, pull: { offerID in
                exchange?.pull(offerID) ?? .failure(OfferPullError.failed("missing"))
            }, onPulled: { [weak self] pulled, data in
                Task { @MainActor in
                    self?.recordPulledOffer(pulled, data: data)
                }
            })
            router.deliver(payload: payload, body: Data(), exceptDeviceIDs: [deviceID])
            return
        }
        guard payload.type == ProtocolConst.msgTypeClipboard, let clip = payload.clipboard else { return }
        guard clip.origin_device_id != localDeviceID else { return }
        guard config?.enable_clipboard == true else { return }
        let raw = clipboardBytes(clip, body: body)
        guard !raw.isEmpty else { return }
        let text: String?
        if clip.mime == ProtocolConst.mimeClipboardHTML || clip.mime.hasPrefix("text/") {
            text = clip.text ?? String(data: raw, encoding: .utf8)
        } else {
            text = nil
        }
        let wrote = modules?.applyRemoteClipboard(
            mime: clip.mime,
            text: text,
            textFallback: clip.text_fallback,
            rawBytes: raw,
            sha256: clip.sha256
        ) ?? false
        // 写进本机剪贴板后，把同一份转给其他 Linux。来源设备不收回，避免自己的复制再触发一次。
        if wrote {
            rememberClipboard(payload, body: raw)
            remoteOffer = nil
            localOffer = nil
            recordHistory(
                kind: clipKind(clip.mime),
                mime: clip.mime,
                sha256: clip.sha256,
                body: raw,
                textFallback: clip.text_fallback,
                fileNames: clip.file_names,
                origin: clip.origin_device_id
            )
            router.deliver(payload: payload, body: raw, exceptDeviceIDs: [clip.origin_device_id])
        }
    }

    private func clipboardBytes(_ clip: ClipboardSync, body: Data) -> Data {
        if !body.isEmpty { return body }
        if let text = clip.text, clip.mime.hasPrefix("text/") { return Data(text.utf8) }
        if let b64 = clip.data_b64, let raw = Data(base64Encoded: b64) { return raw }
        return Data()
    }

    private func rememberClipboard(_ payload: Payload, body: Data) {
        guard payload.type == ProtocolConst.msgTypeClipboard, payload.clipboard != nil else { return }
        lastClipboard = payload
        lastClipboardBody = body
    }

    /// 后连上的 Linux 立刻拿到当前剪贴板、设置和勿扰，不必等下一次变化。
    private func replayClipboard(to deviceID: String) {
        guard let localID = identity?.deviceID, let cfg = config else { return }
        let onLAN = lanServer?.hasSession(deviceID: deviceID) == true
        let cap = onLAN ? cfg.lanClipLimit() : cfg.max_clip_bytes
        if !lastClipboardBody.isEmpty, lastClipboard != nil {
            switch ClipPlan.decide(size: lastClipboardBody.count, cap: cap) {
            case .eager:
                guard let payload = ClipboardReplay.forDevice(lastClipboard, deviceID: deviceID, localDeviceID: localID) else { return }
                router.deliver(payload: payload, body: lastClipboardBody, onlyDeviceID: deviceID)
            case .offer:
                let offer = offerForReplay(to: deviceID, cap: cap, localID: localID)
                if let offer {
                    router.deliver(payload: Payload(type: ProtocolConst.msgTypeClipOffer, clip_offer: offer), onlyDeviceID: deviceID)
                }
            case .drop:
                break
            }
            return
        }
        if let offer = remoteOffer, offer.expires_at > Int64(Date().timeIntervalSince1970), offer.size <= Int64(cap) {
            router.deliver(payload: Payload(type: ProtocolConst.msgTypeClipOffer, clip_offer: offer), onlyDeviceID: deviceID)
        }
    }

    private func ensureClipExchange() {
        if clipExchange != nil { return }
        let delivery = router
        let limit = pullLimit
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macbridge-offers", isDirectory: true)
        clipExchange = ClipExchange(directory: dir, maxBytes: { limit.get() }) { payload, body, only in
            delivery.deliver(payload: payload, body: body, onlyDeviceID: only)
        }
    }

    private func bindRouter() {
        let lan = lanServer
        let relay = relayClient
        router.bind(
            lanDevices: { lan?.sessionDeviceIDs() ?? [] },
            relayDevices: { relay?.sessionDeviceIDs() ?? [] },
            sendLAN: { payload, body, id in
                guard let lan else { return false }
                return lan.sendPayload(payload, body: body, onlyDeviceID: id).contains(id)
            },
            sendRelay: { payload, body, id in
                relay?.sendPayload(payload, body: body, onlyDeviceID: id) ?? false
            }
        )
    }

    private func refreshPullLimit() {
        guard let cfg = config else { return }
        let cap = lanPeerIDs.get().isEmpty ? cfg.max_clip_bytes : max(cfg.max_clip_bytes, cfg.lanClipLimit())
        pullLimit.set(cap)
    }

    private func startLAN() {
        guard let cfg = config, cfg.lan_direct_enabled, let id = identity else {
            syncLANServer()
            return
        }
        lanServer?.stop()
        ensureClipExchange()
        let exchange = clipExchange
        do {
            let server = try LANServer(
                pairID: cfg.pair_id,
                identity: id,
                pinnedLinuxKeys: cfg.pinnedLinuxKeys(),
                onPayload: { [weak self] payload, body, deviceID in
                    if payload.type == ProtocolConst.msgTypeClipOffer, let offer = payload.clip_offer {
                        exchange?.rememberRemote(offer, from: deviceID)
                    }
                    if exchange?.ingest(payload: payload, body: body, from: deviceID) == true {
                        return
                    }
                    Task { @MainActor in
                        self?.applyInbound(payload, body: body, from: deviceID, localDeviceID: id.deviceID)
                    }
                }
            )
            server.setEndpointsHandler { [weak self] endpoints in
                Task { @MainActor in
                    self?.latestEndpoints = endpoints
                    self?.relayClient?.sendPayload(Payload(
                        type: ProtocolConst.msgTypeLANEndpoints,
                        lan_endpoints: endpoints
                    ))
                }
            }
            server.setSessionsHandler { [weak self] ids in
                Task { @MainActor in
                    self?.lanPeerIDs.set(ids)
                    self?.refreshPullLimit()
                    self?.refreshMenuStatus()
                }
            }
            try server.start()
            lanServer = server
        } catch {
            fputs("局域网监听失败: \(error)\n", stderr)
        }
        bindRouter()
    }

    private func syncLANServer() {
        guard let cfg = config, cfg.lan_direct_enabled else {
            lanServer?.stop()
            lanServer = nil
            lanPeerIDs.set([])
            latestEndpoints = nil
            bindRouter()
            relayClient?.sendPayload(Payload(
                type: ProtocolConst.msgTypeLANEndpoints,
                lan_endpoints: LANEndpoints(port: 0, ips: [])
            ))
            refreshPullLimit()
            return
        }
        if lanServer == nil {
            startLAN()
        }
    }

    private func sendEndpoints(to deviceID: String) {
        guard config?.lan_direct_enabled == true, let endpoints = latestEndpoints, endpoints.port > 0 else { return }
        relayClient?.sendPayload(Payload(
            type: ProtocolConst.msgTypeLANEndpoints,
            lan_endpoints: endpoints
        ), onlyDeviceID: deviceID)
    }

    private func publishLocalClipboard(_ content: ClipboardContent) {
        guard let cfg = config, let origin = identity?.deviceID else { return }
        refreshPullLimit()
        let sync = ClipboardSync(
            origin_device_id: origin,
            mime: content.mime,
            sha256: content.sha256,
            source_app: content.sourceApp,
            text_fallback: content.textFallback,
            file_names: content.fileNames
        )
        let payload = Payload(type: ProtocolConst.msgTypeClipboard, clipboard: sync)
        rememberClipboard(payload, body: content.rawBytes)
        recordHistory(
            kind: clipKind(content.mime),
            mime: content.mime,
            sha256: content.sha256,
            body: content.rawBytes,
            textFallback: content.textFallback,
            fileNames: content.fileNames,
            origin: origin
        )
        remoteOffer = nil
        var offerIDs: [String] = []
        var eagerIDs: [String] = []
        for peer in router.peers() {
            let cap = peer.onLAN ? cfg.lanClipLimit() : cfg.max_clip_bytes
            switch ClipPlan.decide(size: content.rawBytes.count, cap: cap) {
            case .eager:
                eagerIDs.append(peer.deviceID)
            case .offer:
                offerIDs.append(peer.deviceID)
            case .drop:
                break
            }
        }
        for id in eagerIDs {
            router.deliver(payload: payload, body: content.rawBytes, onlyDeviceID: id)
        }
        guard !offerIDs.isEmpty else {
            localOffer = nil
            return
        }
        let offer = makeOffer(content: content, origin: origin, transient: cfg.mark_transient)
        try? clipExchange?.store.put(offer: offer, body: content.rawBytes)
        localOffer = offer
        let offerPayload = Payload(type: ProtocolConst.msgTypeClipOffer, clip_offer: offer)
        for id in offerIDs {
            router.deliver(payload: offerPayload, onlyDeviceID: id)
        }
    }

    private func offerForReplay(to deviceID: String, cap: Int, localID: String) -> ClipOffer? {
        if var offer = localOffer, offer.size <= Int64(cap), offer.expires_at > Int64(Date().timeIntervalSince1970) {
            if offer.origin_device_id == deviceID {
                offer.origin_device_id = localID
            }
            return offer
        }
        guard lastClipboard?.clipboard != nil else { return nil }
        let offer = makeOffer(
            content: ClipboardContent(
                mime: lastClipboard?.clipboard?.mime ?? ProtocolConst.mimeClipboardPlain,
                rawBytes: lastClipboardBody,
                text: nil,
                textFallback: lastClipboard?.clipboard?.text_fallback,
                fileNames: lastClipboard?.clipboard?.file_names,
                sha256: lastClipboard?.clipboard?.sha256 ?? "",
                sourceApp: lastClipboard?.clipboard?.source_app
            ),
            origin: localID,
            transient: config?.mark_transient == true
        )
        try? clipExchange?.store.put(offer: offer, body: lastClipboardBody)
        localOffer = offer
        return offer.size <= Int64(cap) ? offer : nil
    }

    private func makeOffer(content: ClipboardContent, origin: String, transient: Bool) -> ClipOffer {
        ClipOffer(
            offer_id: UUID().uuidString.lowercased(),
            origin_device_id: origin,
            kind: clipKind(content.mime),
            mime: content.mime,
            size: Int64(content.rawBytes.count),
            sha256: content.sha256,
            file_names: content.fileNames,
            text_fallback: content.textFallback,
            transient: transient,
            expires_at: Int64(Date().addingTimeInterval(5 * 60).timeIntervalSince1970)
        )
    }

    private func clipKind(_ mime: String) -> String {
        if mime == ProtocolConst.mimeClipboardFiles { return ProtocolConst.clipKindFiles }
        if mime == ProtocolConst.mimeClipboardHTML { return ProtocolConst.clipKindRTF }
        if mime.hasPrefix("image/") { return ProtocolConst.clipKindImage }
        return ProtocolConst.clipKindText
    }

    private func routeTip() -> String? {
        guard currentStatus.connected || !lanPeerIDs.get().isEmpty else { return nil }
        let lan = !lanPeerIDs.get().isEmpty
        let relayOnly = !relayPeerIDs.get().subtracting(lanPeerIDs.get()).isEmpty
        if lan && relayOnly {
            return L10n.text("status.route_lan") + "\n" + L10n.text("status.route_relay")
        }
        if lan { return L10n.text("status.route_lan") }
        return L10n.text("status.route_relay")
    }

    private func applyModuleHealth(_ module: L10n.Module, _ health: ModuleHealth) {
        switch module {
        case .sms: smsHealth = health
        case .calls: callHealth = health
        case .clipboard: break
        }
        refreshMenuStatus()
    }

    private func ensureHistoryStore() -> ClipboardHistoryStore? {
        if let historyStore { return historyStore }
        do {
            let store = try ClipboardHistoryStore()
            historyStore = store
            return store
        } catch {
            fputs("历史库打开失败: \(error)\n", stderr)
            return nil
        }
    }

    /// 只在历史开关打开时写入。调用方必须已经滤掉密码管理器和隐藏类型。
    private func recordHistory(
        kind: String,
        mime: String,
        sha256: String,
        body: Data,
        textFallback: String?,
        fileNames: [String]?,
        origin: String
    ) {
        guard config?.history_enabled == true, !body.isEmpty, !sha256.isEmpty else { return }
        guard let store = ensureHistoryStore() else { return }
        let items = config?.history_max_items ?? HistoryLimits.defaultItems
        let megabytes = config?.history_max_mb ?? HistoryLimits.defaultMegabytes
        do {
            try store.record(
                kind: kind,
                mime: mime,
                sha256: sha256,
                body: body,
                textFallback: textFallback,
                fileNames: fileNames,
                originDevice: origin,
                maxItems: items,
                maxMB: megabytes
            )
        } catch {
            fputs("写入剪贴板历史失败: \(error)\n", stderr)
        }
    }

    private func recordPulledOffer(_ offer: ClipOffer, data: Data) {
        recordHistory(
            kind: offer.kind,
            mime: offer.mime,
            sha256: offer.sha256,
            body: data,
            textFallback: offer.text_fallback,
            fileNames: offer.file_names,
            origin: offer.origin_device_id
        )
    }

    private func replyHistoryList(_ req: HistoryListReq, to deviceID: String) {
        let items: [HistorySummary]
        if config?.history_enabled == true, let store = ensureHistoryStore() {
            let limit = (req.limit ?? 0) > 0 ? (req.limit ?? 100) : 100
            let offset = max(0, req.offset ?? 0)
            items = (try? store.list(query: req.query, limit: limit, offset: offset)) ?? []
        } else {
            items = []
        }
        router.deliver(
            payload: Payload(
                type: ProtocolConst.msgTypeHistoryListResp,
                history_list_resp: HistoryListResp(req_id: req.req_id, items: items)
            ),
            onlyDeviceID: deviceID
        )
    }

    private func performHistoryAction(_ action: HistoryAction, requester: String, localDeviceID: String) {
        guard config?.history_enabled == true else {
            replyHistoryAction(reqID: action.req_id, ok: false, error: "disabled", to: requester)
            return
        }
        guard let store = ensureHistoryStore() else {
            replyHistoryAction(reqID: action.req_id, ok: false, error: "missing", to: requester)
            return
        }
        do {
            switch action.action {
            case "pin":
                guard let id = action.id, !id.isEmpty else {
                    replyHistoryAction(reqID: action.req_id, ok: false, error: "missing", to: requester)
                    return
                }
                try store.setPinned(id: id, pinned: true)
            case "unpin":
                guard let id = action.id, !id.isEmpty else {
                    replyHistoryAction(reqID: action.req_id, ok: false, error: "missing", to: requester)
                    return
                }
                try store.setPinned(id: id, pinned: false)
            case "delete":
                guard let id = action.id, !id.isEmpty else {
                    replyHistoryAction(reqID: action.req_id, ok: false, error: "missing", to: requester)
                    return
                }
                try store.delete(id: id)
            case "clear":
                try store.clearAll()
                historyWindow?.reload()
            case "paste":
                guard let id = action.id, !id.isEmpty else {
                    replyHistoryAction(reqID: action.req_id, ok: false, error: "missing", to: requester)
                    return
                }
                guard let item = try store.payload(id: id), !item.body.isEmpty else {
                    replyHistoryAction(reqID: action.req_id, ok: false, error: "missing", to: requester)
                    return
                }
                try sendHistoryPaste(item, to: requester, localDeviceID: localDeviceID)
            default:
                replyHistoryAction(reqID: action.req_id, ok: false, error: "bad_action", to: requester)
                return
            }
        } catch {
            replyHistoryAction(reqID: action.req_id, ok: false, error: "missing", to: requester)
            return
        }
        replyHistoryAction(reqID: action.req_id, ok: true, error: nil, to: requester)
        historyWindow?.reload()
    }

    private func sendHistoryPaste(_ item: HistoryPayload, to deviceID: String, localDeviceID: String) throws {
        if item.body.count <= ProtocolConst.lazyPullThreshold {
            let sync = ClipboardSync(
                origin_device_id: localDeviceID,
                mime: item.summary.mime,
                sha256: item.sha256,
                text_fallback: item.textFallback,
                file_names: item.summary.file_names
            )
            router.deliver(
                payload: Payload(type: ProtocolConst.msgTypeClipboard, clipboard: sync),
                body: item.body,
                onlyDeviceID: deviceID
            )
            return
        }
        ensureClipExchange()
        let content = ClipboardContent(
            mime: item.summary.mime,
            rawBytes: item.body,
            text: nil,
            textFallback: item.textFallback,
            fileNames: item.summary.file_names,
            sha256: item.sha256,
            sourceApp: nil
        )
        let offer = makeOffer(content: content, origin: localDeviceID, transient: config?.mark_transient == true)
        guard let exchange = clipExchange else {
            throw HistoryStoreError.io("offer store missing")
        }
        try exchange.store.put(offer: offer, body: item.body)
        router.deliver(
            payload: Payload(type: ProtocolConst.msgTypeClipOffer, clip_offer: offer),
            onlyDeviceID: deviceID
        )
    }

    private func replyHistoryAction(reqID: String, ok: Bool, error: String?, to deviceID: String) {
        router.deliver(
            payload: Payload(
                type: ProtocolConst.msgTypeHistoryActionResp,
                history_action_resp: HistoryActionResp(req_id: reqID, ok: ok, error: error)
            ),
            onlyDeviceID: deviceID
        )
    }

    @discardableResult
    private func clearHistoryNow() -> Bool {
        guard let store = ensureHistoryStore() else { return false }
        do {
            try store.clearAll()
            historyWindow?.reload()
            return true
        } catch {
            fputs("清空剪贴板历史失败: \(error)\n", stderr)
            return false
        }
    }

    @objc private func openHistory() {
        guard config?.history_enabled == true, let store = ensureHistoryStore() else { return }
        historyWindow?.close()
        let window = HistoryWindow(store: store) { [weak self] id in
            self?.pasteHistory(id: id)
        }
        historyWindow = window
        window.show()
    }

    private func pasteHistory(id: String) {
        guard let store = historyStore, let item = try? store.payload(id: id), !item.body.isEmpty else { return }
        let text = item.summary.mime.hasPrefix("text/") ? String(data: item.body, encoding: .utf8) : nil
        let wrote: Bool
        if modules?.hasClipboard == true {
            wrote = modules?.installHistory(
                mime: item.summary.mime,
                text: text,
                textFallback: item.textFallback,
                rawBytes: item.body,
                sha256: item.sha256
            ) ?? false
        } else {
            wrote = LocalClipboardWrite.apply(
                mime: item.summary.mime,
                text: text,
                textFallback: item.textFallback,
                rawBytes: item.body,
                sha256: item.sha256
            )
        }
        guard wrote else { return }
        let content = ClipboardContent(
            mime: item.summary.mime,
            rawBytes: item.body,
            text: text,
            textFallback: item.textFallback,
            fileNames: item.summary.file_names,
            sha256: item.sha256,
            sourceApp: nil
        )
        if config?.enable_clipboard == true {
            publishLocalClipboard(content)
        } else {
            recordHistory(
                kind: item.summary.kind,
                mime: item.summary.mime,
                sha256: item.sha256,
                body: item.body,
                textFallback: item.textFallback,
                fileNames: item.summary.file_names,
                origin: identity?.deviceID ?? item.originDevice
            )
        }
    }

    private func refreshMenuStatus() {
        let cfg = config
        historyItem?.isHidden = cfg?.history_enabled != true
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
        connStatusMenuItem.toolTip = routeTip()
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
            router.deliver(payload: Payload(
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

/// 后台剪贴板读取要知道有没有 Linux 在线，不能直接碰主线程上的状态。
final class OnlineFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var online = false

    func set(_ value: Bool) {
        lock.lock()
        online = value
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return online
    }
}

final class IDSet: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<String> = []

    func set(_ ids: Set<String>) {
        lock.lock()
        self.ids = ids
        lock.unlock()
    }

    func get() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return ids
    }
}

final class IntBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int

    init(_ value: Int) {
        self.value = value
    }

    func set(_ value: Int) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    func get() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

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
