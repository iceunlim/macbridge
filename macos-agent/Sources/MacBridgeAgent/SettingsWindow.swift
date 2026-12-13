import AppKit
import MacBridgeCore

/// 菜单栏「设置…」。共享项保存后发给 Linux；密码管理器列表只留在 Mac。
@MainActor
final class SettingsWindow: NSWindowController, NSWindowDelegate {
    private let onSave: (AgentConfig) -> Void
    private var config: AgentConfig

    private let clipboardBox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let smsBox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let callsBox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let maxField = NSTextField()
    private let patternsView = SettingsTextView(frame: .zero)
    private let keywordsView = SettingsTextView(frame: .zero)
    private let excludedView = SettingsTextView(frame: .zero)
    private let ignoredView = SettingsTextView(frame: .zero)

    init(config: AgentConfig, onSave: @escaping (AgentConfig) -> Void) {
        self.config = config
        self.onSave = onSave
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 520),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.settings().replacingOccurrences(of: "…", with: "")
        super.init(window: window)
        window.delegate = self
        window.contentView = build()
        load(config.sharedSettings())
        ignoredView.string = SettingsText.render(lines: config.ignored_apps)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    func show() {
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func build() -> NSView {
        let zh = L10n.language == .zh
        clipboardBox.title = zh ? "同步剪贴板" : "Sync clipboard"
        smsBox.title = zh ? "同步短信" : "Sync SMS"
        callsBox.title = zh ? "同步来电" : "Sync calls"
        for box in [clipboardBox, smsBox, callsBox] {
            box.setButtonType(.switch)
        }

        let relay = NSTextField(labelWithString: config.relay_url)
        relay.lineBreakMode = .byTruncatingMiddle
        maxField.placeholderString = "10"

        let save = NSButton(title: zh ? "保存" : "Save", target: self, action: #selector(save))
        save.bezelStyle = .rounded
        save.keyEquivalent = "\r"

        let form = NSStackView()
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 8
        form.translatesAutoresizingMaskIntoConstraints = false
        form.addArrangedSubview(label(zh ? "服务器（只读，改地址要重新配对）" : "Server (read-only; changing it means pairing again)"))
        form.addArrangedSubview(relay)
        form.addArrangedSubview(clipboardBox)
        form.addArrangedSubview(smsBox)
        form.addArrangedSubview(callsBox)
        form.addArrangedSubview(label(zh ? "剪贴板上限（MiB）" : "Clipboard limit (MiB)"))
        form.addArrangedSubview(maxField)
        form.addArrangedSubview(label(zh ? "验证码正则，一行一条" : "OTP patterns, one per line"))
        form.addArrangedSubview(scroll(patternsView, height: 72))
        form.addArrangedSubview(label(zh ? "额外关键词，一行一条" : "Extra keywords, one per line"))
        form.addArrangedSubview(scroll(keywordsView, height: 56))
        form.addArrangedSubview(label(zh ? "排除号码，一行一条" : "Excluded numbers, one per line"))
        form.addArrangedSubview(scroll(excludedView, height: 56))
        form.addArrangedSubview(label(zh ? "前台时不同步剪贴板的 Mac 应用（仅本机）" : "Mac apps whose clipboard is ignored while frontmost (this Mac only)"))
        form.addArrangedSubview(scroll(ignoredView, height: 56))
        form.addArrangedSubview(save)

        let clip = NSScrollView()
        clip.hasVerticalScroller = true
        clip.drawsBackground = false
        clip.documentView = form
        NSLayoutConstraint.activate([
            form.widthAnchor.constraint(equalTo: clip.widthAnchor, constant: -24),
        ])
        return clip
    }

    private func label(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        return field
    }

    private func scroll(_ text: SettingsTextView, height: CGFloat) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = text
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: height).isActive = true
        scroll.widthAnchor.constraint(equalToConstant: 460).isActive = true
        return scroll
    }

    private func load(_ shared: SharedSettings) {
        clipboardBox.state = shared.enable_clipboard ? .on : .off
        smsBox.state = shared.enable_sms ? .on : .off
        callsBox.state = shared.enable_calls ? .on : .off
        maxField.stringValue = String(max(1, shared.max_clip_bytes / (1024 * 1024)))
        patternsView.string = SettingsText.render(lines: shared.otp_patterns)
        keywordsView.string = SettingsText.render(lines: shared.otp_keywords ?? [])
        excludedView.string = SettingsText.render(lines: shared.otp_excluded_numbers)
    }

    @objc private func save() {
        let mib = Int(maxField.stringValue.trimmingCharacters(in: .whitespaces)) ?? 10
        let keywords = SettingsText.lines(keywordsView.string)
        let shared = SharedSettings(
            enable_clipboard: clipboardBox.state == .on,
            enable_sms: smsBox.state == .on,
            enable_calls: callsBox.state == .on,
            max_clip_bytes: max(1, mib) * 1024 * 1024,
            otp_keywords: keywords.isEmpty ? nil : keywords,
            otp_patterns: SettingsText.lines(patternsView.string),
            otp_excluded_numbers: SettingsText.lines(excludedView.string)
        )
        var next = config.applying(shared)
        let ignored = SettingsText.lines(ignoredView.string)
        next.ignored_apps = ignored.isEmpty ? AgentConfig.defaultIgnoredApps : ignored
        config = next
        onSave(next)
        window?.close()
    }
}

private final class SettingsTextView: NSTextView {
    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: 440, height: 80))
        isRichText = false
        font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        isAutomaticQuoteSubstitutionEnabled = false
        isHorizontallyResizable = false
        isVerticallyResizable = true
        textContainer?.widthTracksTextView = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }
}
