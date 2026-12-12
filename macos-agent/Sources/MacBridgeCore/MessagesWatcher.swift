import Foundation
import SQLite3
import TypedStreamUnarchiver

/// `attributedBody` 解出的正文，以及苹果标在短信上的一次性验证码（如果有）。
public struct AttributedBodyContent: Sendable, Equatable {
    public let text: String
    public let appleOTPCode: String?

    public init(text: String, appleOTPCode: String?) {
        self.text = text
        self.appleOTPCode = appleOTPCode
    }
}

/// 只读监听 Messages `chat.db`，推送启动之后新到达的入站短信。
/// 无完全磁盘访问权限、数据库缺失或表结构异常时进入 standby，并按低频间隔静默重试。
public final class MessagesWatcher: @unchecked Sendable {
    public static var defaultDatabasePath: String {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Messages/chat.db")
            .path
    }

    private struct FileStamp: Equatable {
        var modified: Date?
        var size: UInt64?
    }

    private struct DBStamp: Equatable {
        var database: FileStamp
        var wal: FileStamp
    }

    private let databasePath: String
    private let pollInterval: TimeInterval
    private let standbyRetryInterval: TimeInterval
    private let contactResolver: ContactResolver
    private let otpKeywords: [String]?
    private let otpPatterns: [String]
    private let otpExcludedNumbers: [String]
    private let onSMS: @Sendable (SMSReceived) -> Void
    private let onHealthChange: (@Sendable (ModuleHealth) -> Void)?

    private let queueKey = DispatchSpecificKey<UInt8>()
    private let queue: DispatchQueue
    private let stateLock = NSLock()

    private var timer: DispatchSourceTimer?
    private var directoryWatch: DirectoryWriteWatch?
    private var scheduledInterval: TimeInterval?
    private var started = false
    private var db: OpaquePointer?
    private var lastRowID: Int64 = 0
    private var cursorReady = false
    private var lastStamp: DBStamp?
    private var health: ModuleHealth?

    public init(
        databasePath: String? = nil,
        pollInterval: TimeInterval = 15,
        standbyRetryInterval: TimeInterval = 30,
        contactResolver: ContactResolver = ContactResolver(),
        otpKeywords: [String]? = nil,
        otpPatterns: [String] = [],
        otpExcludedNumbers: [String] = [],
        onSMS: @escaping @Sendable (SMSReceived) -> Void,
        onHealthChange: (@Sendable (ModuleHealth) -> Void)? = nil
    ) {
        self.databasePath = databasePath ?? Self.defaultDatabasePath
        self.pollInterval = pollInterval
        self.standbyRetryInterval = standbyRetryInterval
        self.contactResolver = contactResolver
        self.otpKeywords = otpKeywords
        self.otpPatterns = otpPatterns
        self.otpExcludedNumbers = otpExcludedNumbers
        self.onSMS = onSMS
        self.onHealthChange = onHealthChange
        let queue = DispatchQueue(label: "macbridge.messages-watcher", qos: .utility)
        queue.setSpecific(key: queueKey, value: 1)
        self.queue = queue
    }

    deinit {
        tearDown()
    }

    public func start() {
        onQueueSync {
            guard !self.started else { return }
            self.started = true
            self.probe()
        }
    }

    public func stop() {
        tearDown()
    }

    /// 解出正文，并在苹果写入了 `__kIMOneTimeCodeAttributeName` 时带上验证码。
    /// Keyed Archive 走 `NSKeyedUnarchiver`，typedstream 走 `CBUnarchiveTypedStream`。损坏数据返回 nil。
    public static func parseAttributedBody(_ data: Data) -> AttributedBodyContent? {
        guard !data.isEmpty else { return nil }
        if data.starts(with: keyedArchiveMagic) {
            guard let attributed = unarchiveKeyedAttributedString(data) else { return nil }
            return content(from: attributed)
        }
        guard data.range(of: typedStreamMagic) != nil,
              let object = CBUnarchiveTypedStream(data) as? NSAttributedString else {
            return nil
        }
        return content(from: object)
    }

    private func tearDown() {
        onQueueSync {
            self.started = false
            self.stopDirectoryWatch()
            self.timer?.setEventHandler {}
            self.timer?.cancel()
            self.timer = nil
            self.scheduledInterval = nil
            self.closeDatabase()
            self.cursorReady = false
            self.lastStamp = nil
        }
    }

    private func onQueueSync(_ body: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            body()
        } else {
            queue.sync(execute: body)
        }
    }

    private func probe() {
        guard started else { return }
        switch DatabasePathProbe.status(of: databasePath) {
        case .missing:
            enterStandby(L10n.messagesDatabaseMissing())
            return
        case .unauthorized:
            enterStandby(L10n.fullDiskAccessRequired())
            return
        case .present:
            break
        }
        guard let handle = openDatabase() else { return }

        if !cursorReady {
            // 先记下文件戳再读游标。查询期间到达的新短信会改变戳，下一轮仍会读到。
            let stamp = currentStamp()
            guard let maxRow = queryMaxRowID(handle) else {
                if isBusy(handle) {
                    startDirectoryWatch()
                    schedule(pollInterval)
                    return
                }
                enterStandby(schemaOrReadReason(handle))
                return
            }
            lastRowID = maxRow
            cursorReady = true
            lastStamp = stamp
            armActive()
            return
        }

        let stamp = currentStamp()
        if stamp == lastStamp {
            armActive()
            return
        }
        guard let batch = queryNewMessages(handle) else {
            if isBusy(handle) {
                startDirectoryWatch()
                schedule(pollInterval)
                return
            }
            enterStandby(schemaOrReadReason(handle))
            return
        }
        // 保存探测前的戳。查询期间若有新写入，下一轮戳不一致，会再次读取。
        lastStamp = stamp
        armActive()
        for message in batch where started {
            onSMS(message)
        }
    }

    private func enterStandby(_ reason: String) {
        closeDatabase()
        cursorReady = false
        lastStamp = nil
        stopDirectoryWatch()
        publishHealth(.standby(reason))
        schedule(standbyRetryInterval)
    }

    /// 数据库可读时监听所在目录，并用构造时给定的间隔做低频兜底。
    private func armActive() {
        startDirectoryWatch()
        publishHealth(.active)
        schedule(pollInterval)
    }

    private func startDirectoryWatch() {
        if directoryWatch == nil {
            directoryWatch = DirectoryWriteWatch(queue: queue) { [weak self] in
                self?.probe()
            }
        }
        let directory = (databasePath as NSString).deletingLastPathComponent
        directoryWatch?.start(directory: directory)
    }

    private func stopDirectoryWatch() {
        directoryWatch?.stop()
    }

    private func publishHealth(_ newValue: ModuleHealth) {
        stateLock.lock()
        let changed = health != newValue
        if changed {
            health = newValue
        }
        stateLock.unlock()
        if changed {
            onHealthChange?(newValue)
        }
    }

    private func schedule(_ interval: TimeInterval) {
        guard started else { return }
        if timer != nil, scheduledInterval == interval {
            return
        }
        timer?.setEventHandler {}
        timer?.cancel()
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + interval, repeating: interval)
        source.setEventHandler { [weak self] in
            self?.probe()
        }
        scheduledInterval = interval
        timer = source
        source.resume()
    }

    private func openDatabase() -> OpaquePointer? {
        if let db {
            return db
        }
        var handle: OpaquePointer?
        let uri = Self.readonlyURI(for: databasePath)
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        let rc = uri.withCString { pointer in
            sqlite3_open_v2(pointer, &handle, flags, nil)
        }
        guard rc == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? ""
            if let handle {
                sqlite3_close(handle)
            }
            enterStandby(Self.standbyReason(rc: rc, message: message, path: databasePath))
            return nil
        }
        sqlite3_busy_timeout(handle, 400)
        db = handle
        return handle
    }

    private func closeDatabase() {
        if let db {
            sqlite3_close(db)
        }
        db = nil
    }

    private func queryMaxRowID(_ handle: OpaquePointer) -> Int64? {
        var statement: OpaquePointer?
        let sql = "SELECT COALESCE(MAX(ROWID), 0) FROM message"
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            return nil
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(statement, 0)
    }

    private func queryNewMessages(_ handle: OpaquePointer) -> [SMSReceived]? {
        var statement: OpaquePointer?
        let sql = """
        SELECT m.ROWID, m.text, m.attributedBody, IFNULL(h.id, '')
        FROM message AS m
        LEFT JOIN handle AS h ON h.ROWID = m.handle_id
        WHERE m.ROWID > ? AND m.is_from_me = 0
        ORDER BY m.ROWID ASC
        """
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            return nil
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, lastRowID)

        var pendingLastRowID = lastRowID
        var batch: [SMSReceived] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE {
                lastRowID = pendingLastRowID
                return batch
            }
            if step != SQLITE_ROW {
                return nil
            }
            let rowID = sqlite3_column_int64(statement, 0)
            pendingLastRowID = rowID
            let text = columnText(statement, 1)
            let attributed = columnBlob(statement, 2)
            let handleID = columnText(statement, 3) ?? ""
            let parsed = attributed.flatMap { Self.parseAttributedBody($0) }
            guard let body = resolveBody(text: text, parsedText: parsed?.text) else { continue }
            let sender = handleID.trimmingCharacters(in: .whitespacesAndNewlines)
            let otp = parsed?.appleOTPCode ?? OTPExtractor.extract(
                from: body,
                keywords: otpKeywords,
                patterns: otpPatterns,
                excludedNumbers: otpExcludedNumbers
            )
            batch.append(SMSReceived(
                msg_id: String(rowID),
                sender_name: sender.isEmpty ? nil : contactResolver.name(for: sender),
                sender_handle: sender,
                body: body,
                otp_code: otp
            ))
        }
    }

    private func resolveBody(text: String?, parsedText: String?) -> String? {
        if let text {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return text
            }
        }
        guard let parsedText else { return nil }
        let trimmed = parsedText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : parsedText
    }

    private func isBusy(_ handle: OpaquePointer) -> Bool {
        let code = sqlite3_errcode(handle) & 0xFF
        return code == SQLITE_BUSY || code == SQLITE_LOCKED
    }

    private func schemaOrReadReason(_ handle: OpaquePointer) -> String {
        let message = String(cString: sqlite3_errmsg(handle))
        let lower = message.lowercased()
        if lower.contains("no such table") || lower.contains("no such column") {
            return L10n.messagesDatabaseSchema()
        }
        if Self.isPermissionMessage(lower) {
            return L10n.fullDiskAccessRequired()
        }
        return L10n.messagesDatabaseUnavailable()
    }

    private func currentStamp() -> DBStamp {
        DBStamp(
            database: fileStamp(databasePath),
            wal: fileStamp(databasePath + "-wal")
        )
    }

    private func fileStamp(_ path: String) -> FileStamp {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            return FileStamp(modified: nil, size: nil)
        }
        return FileStamp(
            modified: attributes[.modificationDate] as? Date,
            size: (attributes[.size] as? NSNumber)?.uint64Value
        )
    }

    private func columnText(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) == SQLITE_TEXT,
              let pointer = sqlite3_column_text(statement, index) else {
            return nil
        }
        return String(cString: pointer)
    }

    private func columnBlob(_ statement: OpaquePointer, _ index: Int32) -> Data? {
        guard sqlite3_column_type(statement, index) == SQLITE_BLOB else { return nil }
        let count = sqlite3_column_bytes(statement, index)
        guard count > 0, let pointer = sqlite3_column_blob(statement, index) else { return nil }
        return Data(bytes: pointer, count: Int(count))
    }

    /// 文件还在、但 SQLite 报 `SQLITE_CANTOPEN` / unable to open 时，macOS TCC 下是缺少完全磁盘访问，不是库文件丢失。
    static func standbyReason(rc: Int32, message: String, path: String) -> String {
        let lower = message.lowercased()
        let primary = rc & 0xFF
        let exists = FileManager.default.fileExists(atPath: path)
        let cantOpen = primary == SQLITE_CANTOPEN || lower.contains("unable to open")
        let missingHint = !exists || lower.contains("no such file") || lower.contains("enoent")
        if exists && cantOpen && !missingHint {
            return L10n.fullDiskAccessRequired()
        }
        if isPermissionMessage(lower) || primary == SQLITE_PERM || primary == SQLITE_AUTH {
            return L10n.fullDiskAccessRequired()
        }
        if missingHint {
            return L10n.messagesDatabaseMissing()
        }
        return L10n.messagesDatabaseUnavailable()
    }

    private static func isPermissionMessage(_ lower: String) -> Bool {
        lower.contains("authorization denied")
            || lower.contains("operation not permitted")
            || lower.contains("permission denied")
    }

    static func readonlyURI(for path: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#%")
        let encoded = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        return "file:\(encoded)?mode=ro"
    }

    private static let keyedArchiveMagic = Data("bplist00".utf8)
    private static let typedStreamMagic = Data("streamtyped".utf8)
    private static let appleOTPAttribute = NSAttributedString.Key("__kIMOneTimeCodeAttributeName")
    private static let appleCodeKeys = ["displayCode", "code", "AuthCode"]
    private static let keyedArchiveClasses: [AnyClass] = [
        NSAttributedString.self,
        NSMutableAttributedString.self,
        NSString.self,
        NSDictionary.self,
        NSArray.self,
        NSNumber.self,
        NSURL.self,
        NSDate.self,
        NSData.self
    ]
    private static let appleGoogleRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"^G-([0-9]{4,8})$"#)
    }()
    private static let appleSeparatedRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"^([0-9]{3,4})(?: |-)([0-9]{3,4})$"#)
    }()

    private static func unarchiveKeyedAttributedString(_ data: Data) -> NSAttributedString? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClasses: keyedArchiveClasses, from: data) as? NSAttributedString
    }

    private static func content(from attributed: NSAttributedString) -> AttributedBodyContent? {
        let text = attributed.string
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return AttributedBodyContent(text: text, appleOTPCode: appleOTPCode(in: attributed))
    }

    /// 属性值若是带 displayCode / code / AuthCode 的字典，用其中的字符串；否则用属性覆盖的原文片段。
    private static func appleOTPCode(in attributed: NSAttributedString) -> String? {
        let ns = attributed.string as NSString
        let full = NSRange(location: 0, length: ns.length)
        guard full.length > 0 else { return nil }
        var found: String?
        attributed.enumerateAttribute(appleOTPAttribute, in: full, options: []) { value, range, stop in
            // 没有该属性的区间也会被枚举到，value 为 nil，不能把整段正文当成验证码。
            guard let value, !(value is NSNull) else { return }
            let code = codeFromAppleAttribute(value, range: range, text: ns)
            guard let code else { return }
            found = code
            stop.pointee = true
        }
        return found
    }

    private static func codeFromAppleAttribute(_ value: Any?, range: NSRange, text: NSString) -> String? {
        if let value, !(value is NSNull), let coded = stringFromCodeDictionary(value) {
            return normalizeAppleMarkedCode(coded)
        }
        guard let snippet = substring(text, range) else { return nil }
        return normalizeAppleMarkedCode(snippet)
    }

    private static func stringFromCodeDictionary(_ value: Any) -> String? {
        guard let dict = value as? NSDictionary else { return nil }
        for key in appleCodeKeys {
            guard let raw = dict[key] as? String else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    /// 苹果标出的 `G-123456`、`012 345`、`123-045` 收成数字。四位年份开头的分段保持原样。
    private static func normalizeAppleMarkedCode(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let ns = trimmed as NSString
        let full = NSRange(location: 0, length: ns.length)
        if let match = appleGoogleRegex.firstMatch(in: trimmed, options: [], range: full),
           match.range.length == ns.length,
           let digits = substring(ns, match.range(at: 1)) {
            return digits
        }
        if let match = appleSeparatedRegex.firstMatch(in: trimmed, options: [], range: full),
           match.range.length == ns.length,
           let left = substring(ns, match.range(at: 1)),
           let right = substring(ns, match.range(at: 2)) {
            let combined = left + right
            let leftIsYear = left.count == 4 && (1900...2099).contains(Int(left) ?? -1)
            if (4...8).contains(combined.count), !leftIsYear {
                return combined
            }
        }
        return trimmed
    }

    private static func substring(_ text: NSString, _ range: NSRange) -> String? {
        guard range.location != NSNotFound,
              range.length > 0,
              range.location + range.length <= text.length else {
            return nil
        }
        return text.substring(with: range)
    }
}
