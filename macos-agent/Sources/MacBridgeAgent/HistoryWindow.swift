import AppKit
import MacBridgeCore
import SwiftUI

/// 本机剪贴板历史。点一条就写回 Mac 剪贴板，并按平时的规则同步给在线 Linux。
@MainActor
final class HistoryWindow: NSWindowController {
    private let model: HistoryModel

    init(store: ClipboardHistoryStore, onPaste: @escaping (String) -> Void) {
        let model = HistoryModel(store: store, onPaste: onPaste)
        self.model = model
        let hosting = NSHostingController(rootView: HistoryRoot(model: model))
        let window = KeyableWindow(contentViewController: hosting)
        window.title = L10n.text("history.title")
        window.styleMask = [.titled, .closable, .resizable]
        window.level = .floating
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 460, height: 540))
        window.minSize = NSSize(width: 420, height: 420)
        super.init(window: window)
        model.closeWindow = { [weak window] in window?.close() }
        model.reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    func reload() {
        model.reload()
    }

    func show() {
        guard let window else { return }
        window.level = .floating
        model.reload()
        DispatchQueue.main.async {
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

@MainActor
private final class HistoryModel: ObservableObject {
    @Published var query = ""
    @Published var items: [HistorySummary] = []

    fileprivate var closeWindow: () -> Void = {}
    private let store: ClipboardHistoryStore
    private let onPaste: (String) -> Void

    init(store: ClipboardHistoryStore, onPaste: @escaping (String) -> Void) {
        self.store = store
        self.onPaste = onPaste
    }

    func reload() {
        items = (try? store.list(query: query, limit: 200, offset: 0)) ?? []
    }

    func paste(_ id: String) {
        onPaste(id)
        closeWindow()
    }

    func togglePin(_ item: HistorySummary) {
        try? store.setPinned(id: item.id, pinned: !item.pinned)
        reload()
    }

    func delete(_ item: HistorySummary) {
        try? store.delete(id: item.id)
        reload()
    }

    func clear() {
        try? store.clearAll()
        reload()
    }
}

private struct HistoryRoot: View {
    @ObservedObject var model: HistoryModel

    var body: some View {
        VStack(spacing: 0) {
            TextField(L10n.text("history.search"), text: $model.query)
                .textFieldStyle(.roundedBorder)
                .padding(12)
                .onChange(of: model.query) {
                    model.reload()
                }
            Divider()
            if model.items.isEmpty {
                Spacer()
                Text(L10n.text("history.empty"))
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.items, id: \.id) { item in
                            HistoryRow(item: item, model: model)
                            Divider()
                        }
                    }
                }
            }
            Divider()
            HStack {
                Spacer()
                Button(L10n.text("history.clear"), role: .destructive, action: model.clear)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .frame(minWidth: 420, minHeight: 420)
    }
}

private struct HistoryRow: View {
    let item: HistorySummary
    @ObservedObject var model: HistoryModel

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Button {
                model.paste(item.id)
            } label: {
                HStack(alignment: .center, spacing: 8) {
                    thumbnail
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.preview.isEmpty ? kindTitle : item.preview)
                            .font(.body)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("\(byteText(item.size)) · \(timeText(item.created_at))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                model.togglePin(item)
            } label: {
                Image(systemName: item.pinned ? "pin.fill" : "pin")
            }
            .buttonStyle(.borderless)
            .help(item.pinned ? L10n.text("history.unpin") : L10n.text("history.pin"))
            Button(role: .destructive) {
                model.delete(item)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help(L10n.text("history.delete"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var thumbnail: some View {
        if let b64 = item.thumb_b64, let data = Data(base64Encoded: b64), let image = NSImage(data: data) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.medium)
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 4))
        } else {
            Image(systemName: symbol)
                .font(.title3)
                .frame(width: 36, height: 36)
                .foregroundStyle(.secondary)
        }
    }

    private var symbol: String {
        switch item.kind {
        case ProtocolConst.clipKindRTF: return "doc.richtext"
        case ProtocolConst.clipKindImage: return "photo"
        case ProtocolConst.clipKindFiles: return "doc.on.doc"
        default: return "doc.text"
        }
    }

    private var kindTitle: String {
        switch item.kind {
        case ProtocolConst.clipKindRTF: return L10n.text("history.kind.rtf")
        case ProtocolConst.clipKindImage: return L10n.text("history.kind.image")
        case ProtocolConst.clipKindFiles: return L10n.text("history.kind.files")
        default: return L10n.text("history.kind.text")
        }
    }

    private func byteText(_ size: Int64) -> String {
        if size < 1024 { return "\(size) B" }
        if size < 1024 * 1024 {
            return String(format: "%.0f KiB", Double(size) / 1024)
        }
        return String(format: "%.1f MiB", Double(size) / 1024 / 1024)
    }

    private func timeText(_ millis: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(millis) / 1000)
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}
