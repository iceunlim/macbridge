import AppKit
import Foundation
import SQLite3

/// 从通知中心 `record.data` 解出的一条通知。`isRemoteOrIPhone` 只反映 plist 里的远程标记。
public struct ParsedNotification: Sendable, Equatable {
    public var bundleID: String
    public var notifID: String?
    public var title: String?
    public var subtitle: String?
    public var body: String?
    public var appName: String?
    public var isRemoteOrIPhone: Bool
}

/// 只读增量扫描通知中心数据库，并把 iPhone / 远程通知转成 `AppNotification`。
/// 启动时记下当前最大 `rec_id`，不补发历史；数据库缺失或无权限时待机，权限恢复后重新对齐游标。
public final class NotificationsWatcher: @unchecked Sendable {
    public static let defaultBlockedBundleIDs: Set<String> = ["com.apple.MobileSMS"]

    private enum DBFailure: Error, Equatable {
        case missing
        case unauthorized
        case locked
        case unreadable

        var reason: String {
            switch self {
            case .missing:
                return L10n.notificationsDatabaseMissing()
            case .unauthorized:
                return L10n.notificationsDatabaseUnauthorized()
            case .locked:
                return L10n.notificationsDatabaseLocked()
            case .unreadable:
                return L10n.notificationsDatabaseUnreadable()
            }
        }
    }

    private let databasePath: String
    private let ncprefsPath: String
    private let onlyIPhoneNotifications: Bool
    private let blockedBundleIDs: Set<String>
    private let allowedBundleIDs: Set<String>?
    private let appNameOverrides: [String: String]
    private let pollInterval: TimeInterval
    private let standbyRetryInterval: TimeInterval
    private struct FileStamp: Equatable {
        var modified: Date?
        var size: UInt64?
    }

    private struct DBStamp: Equatable {
        var database: FileStamp
        var wal: FileStamp
    }

    private let onNotification: @Sendable (AppNotification) -> Void
    private let onCallNotification: (@Sendable (String, String?, String?, String?) -> Void)?
    private let onHealthChange: (@Sendable (ModuleHealth) -> Void)?
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let queue: DispatchQueue

    private var running = false
    private var stopped = true
    private var cursor: Int64?
    private var lastStamp: DBStamp?
    private var timer: DispatchSourceTimer?
    private var directoryWatch: DirectoryWriteWatch?
    private var armedInterval: TimeInterval = -1
    private var iphoneBundles: Set<String> = []
    private var ncprefsMtime: Date?
    private var seenOrder: [String] = []
    private var seenSet: Set<String> = []
    private var health: ModuleHealth?

    public init(
        databasePath: String = NotificationsWatcher.defaultDatabasePath(),
        ncprefsPath: String? = nil,
        onlyIPhoneNotifications: Bool = true,
        blockedBundleIDs: Set<String> = NotificationsWatcher.defaultBlockedBundleIDs,
        allowedBundleIDs: Set<String>? = nil,
        appNameOverrides: [String: String] = [:],
        pollInterval: TimeInterval = 15,
        standbyRetryInterval: TimeInterval = 30,
        onNotification: @escaping @Sendable (AppNotification) -> Void,
        onCallNotification: (@Sendable (_ bundleID: String, _ title: String?, _ subtitle: String?, _ body: String?) -> Void)? = nil,
        onHealthChange: (@Sendable (ModuleHealth) -> Void)? = nil
    ) {
        self.databasePath = databasePath
        self.ncprefsPath = ncprefsPath ?? Self.defaultNcprefsPath()
        self.onlyIPhoneNotifications = onlyIPhoneNotifications
        self.blockedBundleIDs = blockedBundleIDs
        self.allowedBundleIDs = allowedBundleIDs
        self.appNameOverrides = appNameOverrides
        self.pollInterval = max(0.02, pollInterval)
        self.standbyRetryInterval = max(0.02, standbyRetryInterval)
        self.onNotification = onNotification
        self.onCallNotification = onCallNotification
        self.onHealthChange = onHealthChange
        let queue = DispatchQueue(label: "macbridge.notifications", qos: .utility)
        queue.setSpecific(key: queueKey, value: 1)
        self.queue = queue
    }

    deinit {
        onQueue {
            self.shutdownLocked()
        }
    }

    public static func defaultDatabasePath() -> String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.usernoted/db2/db")
            .path
    }

    public static func defaultNcprefsPath() -> String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/com.apple.ncprefs.plist")
            .path
    }

    /// 显示名优先级：用户覆盖 → 本机 Bundle 本地化名 → 通知 hint → Bundle ID 末段。
    public static func friendlyAppName(
        bundleID: String,
        hint: String?,
        overrides: [String: String] = [:]
    ) -> String {
        if let override = overrideName(bundleID, overrides: overrides) {
            return override
        }
        if let localized = localizedApplicationName(bundleID) {
            return localized
        }
        if let hint {
            let trimmed = hint.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed.caseInsensitiveCompare(bundleID) != .orderedSame {
                return trimmed
            }
        }
        return cleanedBundleTail(bundleID)
    }

    public func start() {
        onQueue {
            guard !self.running else { return }
            self.running = true
            self.stopped = false
            self.poll()
        }
    }

    public func stop() {
        onQueue {
            self.shutdownLocked()
        }
    }

    private func onQueue(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            body()
        } else {
            queue.sync(execute: body)
        }
    }

    private func shutdownLocked() {
        running = false
        stopped = true
        stopDirectoryWatch()
        timer?.cancel()
        timer = nil
        armedInterval = -1
    }

    /// 解析 `record.data`。兼容 `req.titl/subt/body/iden/srce` 以及平铺的 `title/subtitle/body`。损坏数据返回 nil。
    public static func parseRecordPlist(_ data: Data, fallbackBundleID: String?) -> ParsedNotification? {
        guard !data.isEmpty else { return nil }
        let rootObject: Any
        do {
            rootObject = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            return nil
        }
        guard let root = asDict(rootObject) else { return nil }
        let req = asDict(root["req"])
        let bundle = firstString(root, ["app", "bundle-id", "bundleID", "bundle_id"])
            ?? firstString(req, ["app", "sbid", "bundle-id", "bundleID"])
            ?? stringValue(fallbackBundleID)
        guard let bundle else { return nil }
        return ParsedNotification(
            bundleID: bundle,
            notifID: firstString(req, ["iden", "id", "uuid"]) ?? firstString(root, ["iden", "id", "uuid"]),
            title: firstString(req, ["titl", "title"]) ?? firstString(root, ["titl", "title"]),
            subtitle: firstString(req, ["subt", "subtitle"]) ?? firstString(root, ["subt", "subtitle"]),
            body: firstString(req, ["body"]) ?? firstString(root, ["body"]),
            appName: firstString(root, ["appName", "appn", "dnam"]) ?? firstString(req, ["appName", "appn", "dnam"]),
            isRemoteOrIPhone: isRemoteNotification(root: root, req: req)
        )
    }

    private func poll() {
        guard !stopped else { return }
        reloadIPhoneBundles()
        switch DatabasePathProbe.status(of: databasePath) {
        case .missing:
            enterStandby(.missing)
            return
        case .unauthorized:
            enterStandby(.unauthorized)
            return
        case .present:
            break
        }
        let stamp = currentStamp()
        // 游标已对齐且主库与 WAL 的 mtime/size 都没变时，不再打开 SQLite，也不跑 PRAGMA table_info。
        if cursor != nil, stamp == lastStamp {
            enterActive()
            return
        }
        switch openDatabase() {
        case .failure(let failure):
            enterStandby(failure)
        case .success(let db):
            defer { sqlite3_close(db) }
            switch fetchNewRecords(db) {
            case .failure(let failure):
                enterStandby(failure)
            case .success:
                lastStamp = stamp
                enterActive()
            }
        }
    }

    private func enterStandby(_ failure: DBFailure) {
        if failure != .locked {
            cursor = nil
            lastStamp = nil
        }
        stopDirectoryWatch()
        publishHealth(.standby(failure.reason))
        arm(standbyRetryInterval)
    }

    private func enterActive() {
        startDirectoryWatch()
        publishHealth(.active)
        arm(pollInterval)
    }

    private func startDirectoryWatch() {
        if directoryWatch == nil {
            directoryWatch = DirectoryWriteWatch(queue: queue) { [weak self] in
                self?.poll()
            }
        }
        let directory = (databasePath as NSString).deletingLastPathComponent
        directoryWatch?.start(directory: directory)
    }

    private func stopDirectoryWatch() {
        directoryWatch?.stop()
    }

    private func arm(_ interval: TimeInterval) {
        guard !stopped else { return }
        if timer != nil, armedInterval == interval { return }
        timer?.cancel()
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + interval, repeating: interval)
        source.setEventHandler { [weak self] in
            self?.poll()
        }
        timer = source
        armedInterval = interval
        source.resume()
    }

    private func publishHealth(_ newValue: ModuleHealth) {
        if health == newValue { return }
        health = newValue
        onHealthChange?(newValue)
    }

    private func openDatabase() -> Result<OpaquePointer, DBFailure> {
        switch DatabasePathProbe.status(of: databasePath) {
        case .missing:
            return .failure(.missing)
        case .unauthorized:
            return .failure(.unauthorized)
        case .present:
            break
        }
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        let rc = sqlite3_open_v2(Self.readonlyURI(for: databasePath), &db, flags, nil)
        if rc != SQLITE_OK {
            if db != nil { sqlite3_close(db) }
            if DatabasePathProbe.status(of: databasePath) == .missing {
                return .failure(.missing)
            }
            switch rc {
            case SQLITE_PERM, SQLITE_AUTH, SQLITE_CANTOPEN:
                return .failure(.unauthorized)
            case SQLITE_BUSY, SQLITE_LOCKED:
                return .failure(.locked)
            default:
                return .failure(.unreadable)
            }
        }
        guard let db else { return .failure(.unreadable) }
        sqlite3_busy_timeout(db, 400)
        return .success(db)
    }

    private func fetchNewRecords(_ db: OpaquePointer) -> Result<Void, DBFailure> {
        if cursor == nil {
            switch maxRecID(db) {
            case .failure(let failure):
                return .failure(failure)
            case .success(let maxID):
                cursor = maxID
                return .success(())
            }
        }
        guard let cursor else { return .success(()) }
        return selectNew(db, after: cursor)
    }

    /// macOS 15+ 通知库：`record(rec_id, app_id, data)` 左连 `app(app_id, identifier)`。
    private func maxRecID(_ db: OpaquePointer) -> Result<Int64, DBFailure> {
        let sql = "SELECT COALESCE(MAX(rec_id), 0) FROM record"
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else { return .failure(mapSQLiteCode(rc)) }
        defer { sqlite3_finalize(stmt) }
        let step = sqlite3_step(stmt)
        guard step == SQLITE_ROW else { return .failure(mapSQLiteCode(step)) }
        return .success(sqlite3_column_int64(stmt, 0))
    }

    private func selectNew(_ db: OpaquePointer, after cursor: Int64) -> Result<Void, DBFailure> {
        let sql = """
        SELECT record.rec_id, record.data, app.identifier
        FROM record
        LEFT JOIN app ON record.app_id = app.app_id
        WHERE record.rec_id > ?
        ORDER BY record.rec_id ASC
        LIMIT 200
        """
        var stmt: OpaquePointer?
        let prep = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prep == SQLITE_OK, let stmt else { return .failure(mapSQLiteCode(prep)) }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, cursor)

        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return .success(()) }
            if rc != SQLITE_ROW { return .failure(mapSQLiteCode(rc)) }
            let recID = sqlite3_column_int64(stmt, 0)
            let blob = columnBlob(stmt, 1)
            let fallback = columnText(stmt, 2)
            self.cursor = recID
            guard let blob, let parsed = Self.parseRecordPlist(blob, fallbackBundleID: fallback) else { continue }
            deliver(parsed, recID: recID)
        }
    }

    private func deliver(_ parsed: ParsedNotification, recID: Int64) {
        if CallBundles.matches(parsed.bundleID) {
            guard let callback = onCallNotification else { return }
            let bundleID = parsed.bundleID
            let title = parsed.title
            let subtitle = parsed.subtitle
            let body = parsed.body
            DispatchQueue.global(qos: .utility).async {
                callback(bundleID, title, subtitle, body)
            }
            return
        }
        if isBlocked(parsed.bundleID) { return }
        if let allowedBundleIDs, !containsBundle(allowedBundleIDs, parsed.bundleID) { return }
        if onlyIPhoneNotifications && !parsed.isRemoteOrIPhone && !iphoneBundles.contains(parsed.bundleID.lowercased()) {
            return
        }
        if parsed.title == nil, parsed.subtitle == nil, parsed.body == nil { return }

        let notifID = parsed.notifID ?? "rec-\(recID)"
        guard remember(notifID) else { return }
        let note = AppNotification(
            notif_id: notifID,
            bundle_id: parsed.bundleID,
            app_name: Self.friendlyAppName(
                bundleID: parsed.bundleID,
                hint: parsed.appName,
                overrides: appNameOverrides
            ),
            title: parsed.title,
            subtitle: parsed.subtitle,
            body: parsed.body,
            icon_hash: nil
        )
        let callback = onNotification
        DispatchQueue.global(qos: .utility).async {
            callback(note)
        }
    }

    private func remember(_ id: String) -> Bool {
        if seenSet.contains(id) { return false }
        seenSet.insert(id)
        seenOrder.append(id)
        if seenOrder.count > 500 {
            let overflow = seenOrder.count - 400
            for old in seenOrder.prefix(overflow) {
                seenSet.remove(old)
            }
            seenOrder.removeFirst(overflow)
        }
        return true
    }

    private func isBlocked(_ bundleID: String) -> Bool {
        containsBundle(blockedBundleIDs, bundleID)
    }

    private func containsBundle(_ set: Set<String>, _ bundleID: String) -> Bool {
        set.contains(bundleID) || set.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    private func reloadIPhoneBundles() {
        guard FileManager.default.fileExists(atPath: ncprefsPath) else {
            iphoneBundles = []
            ncprefsMtime = nil
            return
        }
        let mtime = (try? FileManager.default.attributesOfItem(atPath: ncprefsPath)[.modificationDate]) as? Date
        if let mtime, mtime == ncprefsMtime { return }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: ncprefsPath)),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else {
            return
        }
        var found: Set<String> = []
        Self.collectUniversalBundles(plist, into: &found, depth: 0)
        iphoneBundles = found
        ncprefsMtime = mtime
    }

    private func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        if sqlite3_column_type(stmt, index) == SQLITE_NULL { return nil }
        guard let raw = sqlite3_column_text(stmt, index) else { return nil }
        let text = String(cString: raw)
        return text.isEmpty ? nil : text
    }

    private func columnBlob(_ stmt: OpaquePointer, _ index: Int32) -> Data? {
        if sqlite3_column_type(stmt, index) == SQLITE_NULL { return nil }
        let count = sqlite3_column_bytes(stmt, index)
        guard count > 0, let raw = sqlite3_column_blob(stmt, index) else { return nil }
        return Data(bytes: raw, count: Int(count))
    }

    private func currentStamp() -> DBStamp {
        DBStamp(database: fileStamp(databasePath), wal: fileStamp(databasePath + "-wal"))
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

    private func mapSQLiteCode(_ rc: Int32) -> DBFailure {
        switch rc {
        case SQLITE_BUSY, SQLITE_LOCKED:
            return .locked
        case SQLITE_PERM, SQLITE_AUTH, SQLITE_CANTOPEN:
            return .unauthorized
        default:
            return .unreadable
        }
    }

    private static func readonlyURI(for path: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#%")
        let encoded = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        return "file:\(encoded)?mode=ro"
    }

    private static func collectUniversalBundles(_ value: Any, into set: inout Set<String>, depth: Int) {
        guard depth < 8 else { return }
        if let dict = asDict(value) {
            let marked = dict.keys.contains { key in
                key.caseInsensitiveCompare("universal-app-id") == .orderedSame || key == "universalAppID"
            }
            if marked {
                let raw = dict["bundle-id"] ?? dict["bundleID"] ?? dict["bundle_id"] ?? dict["identifier"]
                if let bundleID = stringValue(raw) {
                    set.insert(bundleID.lowercased())
                }
            }
            for child in dict.values {
                collectUniversalBundles(child, into: &set, depth: depth + 1)
            }
            return
        }
        if let list = value as? [Any] {
            for child in list {
                collectUniversalBundles(child, into: &set, depth: depth + 1)
            }
        }
    }

    private static func isRemoteNotification(root: [String: Any], req: [String: Any]?) -> Bool {
        if hasTrueBool(root) || hasTrueBool(req) || hasUniversalKey(root) || hasUniversalKey(req) {
            return true
        }
        return sourceIsRemote(root["srce"]) || sourceIsRemote(req?["srce"])
            || sourceIsRemote(root["orig"]) || sourceIsRemote(req?["orig"])
            || sourceIsRemote(root["source"]) || sourceIsRemote(req?["source"])
    }

    private static let remoteBoolKeys = ["remote", "isRemote", "iphone", "isIPhone", "isIphone", "forwarded", "fromIPhone"]

    private static func hasTrueBool(_ dict: [String: Any]?) -> Bool {
        guard let dict else { return false }
        for key in remoteBoolKeys where boolValue(dict[key]) == true {
            return true
        }
        return false
    }

    private static func hasUniversalKey(_ dict: [String: Any]?) -> Bool {
        guard let dict else { return false }
        return dict.keys.contains { key in
            key.caseInsensitiveCompare("universal-app-id") == .orderedSame || key == "universalAppID"
        }
    }

    private static func sourceIsRemote(_ value: Any?) -> Bool {
        guard let value else { return false }
        if boolValue(value) == true { return true }
        if let text = stringValue(value) {
            let lower = text.lowercased()
            if lower.contains(".") { return false }
            return lower == "iphone" || lower == "ios" || lower == "remote" || lower == "paired" || lower == "mirror" || lower.contains("iphone")
        }
        if let dict = asDict(value) {
            if hasUniversalKey(dict) || hasTrueBool(dict) { return true }
            for key in ["device", "dev", "type", "kind", "name", "class", "model"] where sourceIsRemote(dict[key]) {
                return true
            }
        }
        return false
    }

    private static func firstString(_ dict: [String: Any]?, _ keys: [String]) -> String? {
        guard let dict else { return nil }
        for key in keys {
            if let text = stringValue(dict[key]) { return text }
        }
        return nil
    }

    private static func stringValue(_ value: Any?) -> String? {
        let raw: String?
        if let text = value as? String {
            raw = text
        } else if let text = value as? NSString {
            raw = text as String
        } else {
            raw = nil
        }
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "<private>" { return nil }
        return trimmed
    }

    private static func boolValue(_ value: Any?) -> Bool? {
        guard let value else { return nil }
        if value is NSNull { return nil }
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue
        }
        return nil
    }

    private static func asDict(_ value: Any?) -> [String: Any]? {
        guard let value else { return nil }
        if let dict = value as? [String: Any] { return dict }
        if let dict = value as? NSDictionary {
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (key, item) in dict {
                guard let name = key as? String else { continue }
                out[name] = item
            }
            return out
        }
        return nil
    }

    private final class BundleNameCache: @unchecked Sendable {
        let lock = NSLock()
        var names: [String: String] = [:]
    }

    private static let bundleNameCache = BundleNameCache()

    private static func overrideName(_ bundleID: String, overrides: [String: String]) -> String? {
        if let exact = nonEmptyName(overrides[bundleID]) {
            return exact
        }
        for (key, value) in overrides where key.caseInsensitiveCompare(bundleID) == .orderedSame {
            if let name = nonEmptyName(value) {
                return name
            }
        }
        return nil
    }

    private static func localizedApplicationName(_ bundleID: String) -> String? {
        bundleNameCache.lock.lock()
        if let cached = bundleNameCache.names[bundleID] {
            bundleNameCache.lock.unlock()
            return cached.isEmpty ? nil : cached
        }
        bundleNameCache.lock.unlock()
        let resolved = readLocalizedApplicationName(bundleID) ?? ""
        bundleNameCache.lock.lock()
        bundleNameCache.names[bundleID] = resolved
        bundleNameCache.lock.unlock()
        return resolved.isEmpty ? nil : resolved
    }

    private static func readLocalizedApplicationName(_ bundleID: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
              let bundle = Bundle(url: url) else {
            return nil
        }
        if let name = nonEmptyName(bundle.localizedInfoDictionary?["CFBundleDisplayName"]) {
            return name
        }
        if let name = nonEmptyName(bundle.infoDictionary?["CFBundleDisplayName"]) {
            return name
        }
        if let name = nonEmptyName(bundle.localizedInfoDictionary?["CFBundleName"]) {
            return name
        }
        if let name = nonEmptyName(bundle.infoDictionary?["CFBundleName"]) {
            return name
        }
        return nil
    }

    private static func nonEmptyName(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func cleanedBundleTail(_ bundleID: String) -> String {
        let tail = bundleID.split(separator: ".").last.map(String.init) ?? bundleID
        let cleaned = tail
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        let collapsed = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.isEmpty ? bundleID : collapsed
    }
}
