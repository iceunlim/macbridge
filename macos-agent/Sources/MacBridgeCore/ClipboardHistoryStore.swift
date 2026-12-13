import AppKit
import Foundation
import SQLite3

private let historySQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum HistoryStoreError: Error {
    case sqlite(String)
    case io(String)
}

/// 历史库和缩略图缓存的默认位置。测试传入自己的路径，不碰这两处。
public enum ClipboardHistoryPaths {
    public static func databaseURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("MacBridge", isDirectory: true)
            .appendingPathComponent("history.sqlite3")
    }

    public static func blobsDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches")
        return base
            .appendingPathComponent("MacBridge", isDirectory: true)
            .appendingPathComponent("history-blobs", isDirectory: true)
    }
}

/// 读出一条历史时附带正文和纯文本兜底。列表接口只返回摘要。
public struct HistoryPayload: Sendable {
    public var summary: HistorySummary
    public var body: Data
    public var textFallback: String?
    public var sha256: String
    public var originDevice: String
}

/// Mac 上的剪贴板历史。小段文本放在库内，图片、文件和大段正文落到缓存目录。
/// 同一 kind 与 sha256 只保留一行，再次写入时刷新时间和摘要。自动清理不删除置顶条目。
public final class ClipboardHistoryStore: @unchecked Sendable {
    private static let inlineLimit = 4 * 1024
    private static let thumbMaxEdge = 128
    private static let thumbMaxBytes = 16 * 1024

    private let dbURL: URL
    private let blobsDir: URL
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var lastStamp: Int64 = 0

    public convenience init() throws {
        try self.init(dbURL: ClipboardHistoryPaths.databaseURL(), blobsDir: ClipboardHistoryPaths.blobsDirectory())
    }

    public init(dbURL: URL, blobsDir: URL) throws {
        self.dbURL = dbURL
        self.blobsDir = blobsDir
        try Self.makePrivateDirectory(dbURL.deletingLastPathComponent())
        try Self.makePrivateDirectory(blobsDir)
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        var opened: OpaquePointer?
        let rc = sqlite3_open_v2(dbURL.path, &opened, flags, nil)
        if rc != SQLITE_OK {
            let message = opened.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "open"
            if let opened {
                sqlite3_close(opened)
            }
            throw HistoryStoreError.sqlite(message)
        }
        db = opened
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dbURL.path)
        sqlite3_busy_timeout(opened, 2000)
        do {
            try exec("PRAGMA journal_mode = DELETE")
            try exec("PRAGMA synchronous = NORMAL")
            try exec("""
            CREATE TABLE IF NOT EXISTS history_items (
                id TEXT PRIMARY KEY,
                kind TEXT NOT NULL,
                mime TEXT NOT NULL,
                sha256 TEXT NOT NULL,
                preview TEXT NOT NULL,
                size INTEGER NOT NULL,
                origin_device TEXT NOT NULL,
                text_fallback TEXT,
                file_names_json TEXT,
                thumb_png BLOB,
                blob_path TEXT,
                inline_body BLOB,
                pinned INTEGER NOT NULL DEFAULT 0,
                created_at INTEGER NOT NULL
            )
            """)
            try exec("CREATE UNIQUE INDEX IF NOT EXISTS history_kind_sha ON history_items(kind, sha256)")
            try exec("CREATE INDEX IF NOT EXISTS history_created ON history_items(created_at)")
        } catch {
            sqlite3_close(opened)
            db = nil
            throw error
        }
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    /// 记下一条剪贴板。maxItems / maxMB 由调用方决定；非正数表示不做对应的自动清理。
    @discardableResult
    public func record(
        kind: String,
        mime: String,
        sha256: String,
        body: Data,
        textFallback: String?,
        fileNames: [String]?,
        originDevice: String,
        maxItems: Int,
        maxMB: Int
    ) throws -> String {
        let preview = Self.preview(kind: kind, mime: mime, body: body, textFallback: textFallback, fileNames: fileNames)
        let thumb = kind == ProtocolConst.clipKindImage ? Self.thumbnail(body) : nil
        let namesJSON = Self.namesJSON(fileNames)
        let fallback = Self.blankToNil(textFallback)
        let spill = Self.shouldSpill(kind: kind, body: body)
        lock.lock()
        defer { lock.unlock() }
        let stamp = nextStampLocked()
        let existing = try findIDLocked(kind: kind, sha256: sha256)
        var createdName: String?
        if existing == nil, spill {
            createdName = try writeBlob(body)
        }
        try exec("BEGIN IMMEDIATE")
        do {
            let id: String
            if let existing {
                id = existing
                try updateLocked(
                    id: existing,
                    mime: mime,
                    preview: preview,
                    origin: originDevice,
                    fallback: fallback,
                    namesJSON: namesJSON,
                    createdAt: stamp
                )
            } else {
                id = UUID().uuidString.lowercased()
                try insertLocked(
                    id: id,
                    kind: kind,
                    mime: mime,
                    sha256: sha256,
                    preview: preview,
                    size: Int64(body.count),
                    origin: originDevice,
                    fallback: fallback,
                    namesJSON: namesJSON,
                    thumb: thumb,
                    blobName: createdName,
                    inline: spill ? nil : body,
                    createdAt: stamp
                )
            }
            let removed = try pruneLocked(maxItems: maxItems, maxBytes: Int64(maxMB) * 1024 * 1024)
            try exec("COMMIT")
            for name in removed {
                removeBlob(name)
            }
            sweepLocked()
            return id
        } catch {
            _ = try? exec("ROLLBACK")
            if let createdName {
                removeBlob(createdName)
            }
            throw error
        }
    }

    public func list(query: String?, limit: Int, offset: Int) throws -> [HistorySummary] {
        let needle = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let capped = limit <= 0 ? 100 : min(limit, 1000)
        let skip = max(0, offset)
        lock.lock()
        defer { lock.unlock() }
        var sql = """
        SELECT id, kind, mime, preview, size, pinned, created_at, file_names_json, thumb_png
        FROM history_items
        """
        if !needle.isEmpty {
            sql += " WHERE instr(lower(preview), lower(?)) > 0 OR instr(lower(ifnull(file_names_json, '')), lower(?)) > 0"
        }
        sql += " ORDER BY pinned DESC, created_at DESC, rowid DESC LIMIT ? OFFSET ?"
        return try withStatement(sql, bind: { stmt in
            var index: Int32 = 1
            if !needle.isEmpty {
                self.bindText(stmt, index, needle)
                index += 1
                self.bindText(stmt, index, needle)
                index += 1
            }
            sqlite3_bind_int(stmt, index, Int32(capped))
            sqlite3_bind_int(stmt, index + 1, Int32(skip))
        }, read: { stmt in
            var items: [HistorySummary] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                items.append(self.summary(stmt))
            }
            return items
        })
    }

    public func load(id: String) throws -> (HistorySummary, Data)? {
        guard let item = try payload(id: id) else { return nil }
        return (item.summary, item.body)
    }

    public func payload(id: String) throws -> HistoryPayload? {
        lock.lock()
        defer { lock.unlock() }
        return try loadLocked(id: id)
    }

    public func setPinned(id: String, pinned: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        try withStatement(
            "UPDATE history_items SET pinned = ? WHERE id = ?",
            bind: { stmt in
                sqlite3_bind_int(stmt, 1, pinned ? 1 : 0)
                self.bindText(stmt, 2, id)
            },
            read: { stmt in
                if sqlite3_step(stmt) != SQLITE_DONE {
                    throw self.lastError("pin")
                }
            }
        )
    }

    public func delete(id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if let name = try deleteRowLocked(id: id) {
            removeBlob(name)
        }
        sweepLocked()
    }

    public func clearAll() throws {
        lock.lock()
        defer { lock.unlock() }
        try exec("DELETE FROM history_items")
        sweepLocked()
    }

    private func loadLocked(id: String) throws -> HistoryPayload? {
        try withStatement("""
        SELECT id, kind, mime, preview, size, pinned, created_at, file_names_json, thumb_png,
               text_fallback, sha256, origin_device, blob_path, inline_body
        FROM history_items WHERE id = ? LIMIT 1
        """, bind: { stmt in
            self.bindText(stmt, 1, id)
        }, read: { stmt -> HistoryPayload? in
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            let summary = self.summary(stmt)
            let fallback = self.columnText(stmt, 9)
            let sha = self.columnText(stmt, 10) ?? ""
            let origin = self.columnText(stmt, 11) ?? ""
            let blobName = self.columnText(stmt, 12)
            let inline = self.columnBlob(stmt, 13)
            let body: Data
            if let blobName, !blobName.isEmpty {
                body = try self.readBlob(blobName)
            } else {
                body = inline ?? Data()
            }
            return HistoryPayload(summary: summary, body: body, textFallback: fallback, sha256: sha, originDevice: origin)
        })
    }

    private func summary(_ stmt: OpaquePointer?) -> HistorySummary {
        let names = Self.decodeNames(columnText(stmt, 7))
        let thumb = columnBlob(stmt, 8)
        return HistorySummary(
            id: columnText(stmt, 0) ?? "",
            kind: columnText(stmt, 1) ?? "",
            mime: columnText(stmt, 2) ?? "",
            preview: columnText(stmt, 3) ?? "",
            size: sqlite3_column_int64(stmt, 4),
            pinned: sqlite3_column_int(stmt, 5) != 0,
            created_at: sqlite3_column_int64(stmt, 6),
            file_names: names,
            thumb_b64: (thumb?.isEmpty == false) ? thumb?.base64EncodedString() : nil
        )
    }

    private func findIDLocked(kind: String, sha256: String) throws -> String? {
        try withStatement(
            "SELECT id FROM history_items WHERE kind = ? AND sha256 = ? LIMIT 1",
            bind: { stmt in
                self.bindText(stmt, 1, kind)
                self.bindText(stmt, 2, sha256)
            },
            read: { stmt in
                guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
                return self.columnText(stmt, 0)
            }
        )
    }

    private func insertLocked(
        id: String,
        kind: String,
        mime: String,
        sha256: String,
        preview: String,
        size: Int64,
        origin: String,
        fallback: String?,
        namesJSON: String?,
        thumb: Data?,
        blobName: String?,
        inline: Data?,
        createdAt: Int64
    ) throws {
        try withStatement("""
        INSERT INTO history_items (
            id, kind, mime, sha256, preview, size, origin_device,
            text_fallback, file_names_json, thumb_png, blob_path, inline_body, pinned, created_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?)
        """, bind: { stmt in
            self.bindText(stmt, 1, id)
            self.bindText(stmt, 2, kind)
            self.bindText(stmt, 3, mime)
            self.bindText(stmt, 4, sha256)
            self.bindText(stmt, 5, preview)
            sqlite3_bind_int64(stmt, 6, size)
            self.bindText(stmt, 7, origin)
            self.bindOptionalText(stmt, 8, fallback)
            self.bindOptionalText(stmt, 9, namesJSON)
            self.bindBlob(stmt, 10, thumb)
            self.bindOptionalText(stmt, 11, blobName)
            self.bindBlob(stmt, 12, inline)
            sqlite3_bind_int64(stmt, 13, createdAt)
        }, read: { stmt in
            if sqlite3_step(stmt) != SQLITE_DONE {
                throw self.lastError("insert")
            }
        })
    }

    private func updateLocked(
        id: String,
        mime: String,
        preview: String,
        origin: String,
        fallback: String?,
        namesJSON: String?,
        createdAt: Int64
    ) throws {
        try withStatement("""
        UPDATE history_items
        SET created_at = ?, preview = ?, origin_device = ?, mime = ?, text_fallback = ?, file_names_json = ?
        WHERE id = ?
        """, bind: { stmt in
            sqlite3_bind_int64(stmt, 1, createdAt)
            self.bindText(stmt, 2, preview)
            self.bindText(stmt, 3, origin)
            self.bindText(stmt, 4, mime)
            self.bindOptionalText(stmt, 5, fallback)
            self.bindOptionalText(stmt, 6, namesJSON)
            self.bindText(stmt, 7, id)
        }, read: { stmt in
            if sqlite3_step(stmt) != SQLITE_DONE {
                throw self.lastError("update")
            }
        })
    }

    /// 先按条数删最旧的未置顶条目，再按缓存文件体积删最旧的未置顶大对象。置顶条目保留。
    private func pruneLocked(maxItems: Int, maxBytes: Int64) throws -> [String] {
        var removed: [String] = []
        if maxItems > 0 {
            var steps = 0
            while try countLocked() > maxItems {
                steps += 1
                if steps > 10000 { break }
                guard let id = try oldestIDLocked(blobsOnly: false) else { break }
                if let name = try deleteRowLocked(id: id) {
                    removed.append(name)
                }
            }
        }
        if maxBytes > 0 {
            var steps = 0
            while try blobBytesLocked() > maxBytes {
                steps += 1
                if steps > 10000 { break }
                guard let id = try oldestIDLocked(blobsOnly: true) else { break }
                let before = try blobBytesLocked()
                if let name = try deleteRowLocked(id: id) {
                    removed.append(name)
                }
                if try blobBytesLocked() >= before {
                    break
                }
            }
        }
        return removed
    }

    private func countLocked() throws -> Int {
        try scalarIntLocked("SELECT COUNT(*) FROM history_items")
    }

    private func blobBytesLocked() throws -> Int64 {
        try scalarInt64Locked("SELECT COALESCE(SUM(size), 0) FROM history_items WHERE blob_path IS NOT NULL AND blob_path != ''")
    }

    private func oldestIDLocked(blobsOnly: Bool) throws -> String? {
        let sql = blobsOnly
            ? "SELECT id FROM history_items WHERE pinned = 0 AND blob_path IS NOT NULL AND blob_path != '' ORDER BY created_at ASC, rowid ASC LIMIT 1"
            : "SELECT id FROM history_items WHERE pinned = 0 ORDER BY created_at ASC, rowid ASC LIMIT 1"
        return try withStatement(sql, bind: { _ in }, read: { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return self.columnText(stmt, 0)
        })
    }

    @discardableResult
    private func deleteRowLocked(id: String) throws -> String? {
        let name = try withStatement(
            "SELECT blob_path FROM history_items WHERE id = ? LIMIT 1",
            bind: { self.bindText($0, 1, id) },
            read: { stmt -> String? in
                guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
                return self.columnText(stmt, 0)
            }
        )
        try withStatement(
            "DELETE FROM history_items WHERE id = ?",
            bind: { self.bindText($0, 1, id) },
            read: { stmt in
                if sqlite3_step(stmt) != SQLITE_DONE {
                    throw self.lastError("delete")
                }
            }
        )
        return name
    }

    private func scalarIntLocked(_ sql: String) throws -> Int {
        try withStatement(sql, bind: { _ in }, read: { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
            return Int(sqlite3_column_int64(stmt, 0))
        })
    }

    private func scalarInt64Locked(_ sql: String) throws -> Int64 {
        try withStatement(sql, bind: { _ in }, read: { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
            return sqlite3_column_int64(stmt, 0)
        })
    }

    /// 同一毫秒内的连续写入加 1ms，保证去重后仍排在最新，清理顺序也稳定。
    private func nextStampLocked() -> Int64 {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let stamp = max(now, lastStamp + 1)
        lastStamp = stamp
        return stamp
    }

    private func writeBlob(_ body: Data) throws -> String {
        let name = UUID().uuidString.lowercased() + ".bin"
        let url = blobsDir.appendingPathComponent(name)
        do {
            try body.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw HistoryStoreError.io(error.localizedDescription)
        }
        return name
    }

    private func readBlob(_ name: String) throws -> Data {
        guard let url = blobURL(name) else {
            throw HistoryStoreError.io("invalid blob name")
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw HistoryStoreError.io(error.localizedDescription)
        }
    }

    private func removeBlob(_ name: String) {
        guard let url = blobURL(name) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func blobURL(_ name: String) -> URL? {
        let base = (name as NSString).lastPathComponent
        guard !base.isEmpty, base == name, base != ".", base != ".." else { return nil }
        return blobsDir.appendingPathComponent(base)
    }

    /// 删掉目录里已经没有记录指向的缓存文件。
    private func sweepLocked() {
        guard let entries = try? FileManager.default.contentsOfDirectory(at: blobsDir, includingPropertiesForKeys: nil) else {
            return
        }
        let referenced = (try? referencedBlobsLocked()) ?? []
        for url in entries where !referenced.contains(url.lastPathComponent) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func referencedBlobsLocked() throws -> Set<String> {
        try withStatement(
            "SELECT blob_path FROM history_items WHERE blob_path IS NOT NULL AND blob_path != ''",
            bind: { _ in },
            read: { stmt in
                var names = Set<String>()
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let name = self.columnText(stmt, 0), !name.isEmpty {
                        names.insert(name)
                    }
                }
                return names
            }
        )
    }

    private func withStatement<T>(_ sql: String, bind: (OpaquePointer?) -> Void, read: (OpaquePointer?) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastError("prepare")
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        return try read(stmt)
    }

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            let message = err.map { String(cString: $0) } ?? "sqlite"
            sqlite3_free(err)
            throw HistoryStoreError.sqlite(message)
        }
    }

    private func lastError(_ context: String) -> HistoryStoreError {
        let detail = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "sqlite"
        return .sqlite("\(context): \(detail)")
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        _ = value.withCString { ptr in
            sqlite3_bind_text(stmt, index, ptr, -1, historySQLiteTransient)
        }
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        guard let value else {
            sqlite3_bind_null(stmt, index)
            return
        }
        bindText(stmt, index, value)
    }

    private func bindBlob(_ stmt: OpaquePointer?, _ index: Int32, _ data: Data?) {
        guard let data else {
            sqlite3_bind_null(stmt, index)
            return
        }
        if data.isEmpty {
            sqlite3_bind_zeroblob(stmt, index, 0)
            return
        }
        guard data.count <= Int(Int32.max) else {
            sqlite3_bind_null(stmt, index)
            return
        }
        _ = data.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(data.count), historySQLiteTransient)
        }
    }

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0, let raw = sqlite3_column_text(stmt, index) else { return "" }
        let data = Data(bytes: raw, count: count)
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func columnBlob(_ stmt: OpaquePointer?, _ index: Int32) -> Data? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0, let raw = sqlite3_column_blob(stmt, index) else { return Data() }
        return Data(bytes: raw, count: count)
    }

    private static func shouldSpill(kind: String, body: Data) -> Bool {
        guard !body.isEmpty else { return false }
        return body.count > inlineLimit || kind == ProtocolConst.clipKindImage || kind == ProtocolConst.clipKindFiles
    }

    private static func makePrivateDirectory(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        } catch {
            throw HistoryStoreError.io(error.localizedDescription)
        }
    }

    private static func blankToNil(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : text
    }

    private static func namesJSON(_ names: [String]?) -> String? {
        guard let names, !names.isEmpty, let data = try? JSONEncoder().encode(names) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func decodeNames(_ json: String?) -> [String]? {
        guard let json, let data = json.data(using: .utf8),
              let names = try? JSONDecoder().decode([String].self, from: data),
              !names.isEmpty else {
            return nil
        }
        return names
    }

    static func preview(kind: String, mime: String, body: Data, textFallback: String?, fileNames: [String]?) -> String {
        switch kind {
        case ProtocolConst.clipKindFiles:
            let names = fileNames ?? []
            if names.isEmpty { return "files" }
            return clipPreview(names.joined(separator: ", "))
        case ProtocolConst.clipKindImage:
            if let rep = NSBitmapImageRep(data: body), rep.pixelsWide > 0, rep.pixelsHigh > 0 {
                return "\(imageLabel(mime)) \(rep.pixelsWide)×\(rep.pixelsHigh)"
            }
            return "\(imageLabel(mime)) \(body.count) B"
        case ProtocolConst.clipKindRTF:
            if let textFallback, !textFallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return clipPreview(textFallback)
            }
            if let text = String(data: body, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return clipPreview(text)
            }
            return "RTF"
        default:
            if let text = String(data: body, encoding: .utf8), !text.isEmpty {
                return clipPreview(text)
            }
            if let textFallback {
                return clipPreview(textFallback)
            }
            return ""
        }
    }

    private static func imageLabel(_ mime: String) -> String {
        let lower = mime.lowercased()
        if lower.contains("png") { return "PNG" }
        if lower.contains("jpeg") || lower.contains("jpg") { return "JPEG" }
        if lower.contains("tiff") { return "TIFF" }
        return "image"
    }

    /// 收成最多两行，并截断到 240 个字符。
    private static func clipPreview(_ raw: String) -> String {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let joined: String
        if lines.isEmpty {
            joined = ""
        } else if lines.count == 1 {
            joined = lines[0]
        } else {
            joined = lines[0] + "\n" + lines[1]
        }
        if joined.count <= 240 {
            return joined
        }
        return String(joined.prefix(240))
    }

    /// 图片缩略图最长边不超过 128，PNG 不超过 16 KiB。非图片不调用。
    private static func thumbnail(_ body: Data) -> Data? {
        let render = { () -> Data? in
            guard let source = NSBitmapImageRep(data: body), source.pixelsWide > 0, source.pixelsHigh > 0 else {
                return nil
            }
            var edge = thumbMaxEdge
            while edge >= 16 {
                if let png = scaledPNG(source, maxEdge: edge), png.count <= thumbMaxBytes {
                    return png
                }
                edge /= 2
            }
            return nil
        }
        if Thread.isMainThread {
            return render()
        }
        return DispatchQueue.main.sync(execute: render)
    }

    private static func scaledPNG(_ source: NSBitmapImageRep, maxEdge: Int) -> Data? {
        let width = source.pixelsWide
        let height = source.pixelsHigh
        let longest = max(width, height)
        let scale = min(1.0, Double(maxEdge) / Double(longest))
        let targetW = max(1, Int((Double(width) * scale).rounded(.down)))
        let targetH = max(1, Int((Double(height) * scale).rounded(.down)))
        guard let dest = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: targetW,
            pixelsHigh: targetH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: dest)
        source.draw(in: NSRect(x: 0, y: 0, width: targetW, height: targetH))
        NSGraphicsContext.restoreGraphicsState()
        return dest.representation(using: .png, properties: [:])
    }
}
