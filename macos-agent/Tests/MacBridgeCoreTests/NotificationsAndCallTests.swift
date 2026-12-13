import Foundation
import SQLite3
import Testing
@testable import MacBridgeCore

private func binaryPlist(_ object: Any) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
}

private func waitUntil(_ condition: @Sendable () -> Bool) async -> Bool {
    for _ in 0..<60 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return condition()
}

private final class CaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [CallEvent] = []
    private var health: [ModuleHealth] = []

    func addCall(_ event: CallEvent) {
        lock.lock()
        calls.append(event)
        lock.unlock()
    }

    func addHealth(_ state: ModuleHealth) {
        lock.lock()
        health.append(state)
        lock.unlock()
    }

    func callsSnapshot() -> [CallEvent] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func healthSnapshot() -> [ModuleHealth] {
        lock.lock()
        defer { lock.unlock() }
        return health
    }
}

private struct FixtureError: Error, CustomStringConvertible {
    var message: String
    var description: String { message }
}

/// 临时 usernoted 库。列顺序故意和常见库不一致，用来确认读取按列名而不是按下标。
private final class UsernotedFixture {
    let directory: URL
    let databasePath: String
    let ncprefsPath: String
    private var db: OpaquePointer?
    private var nextAppID: Int64 = 1
    private var appIDs: [String: Int64] = [:]
    private let includeDeliveredDate: Bool
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(createDatabase: Bool, includeDeliveredDate: Bool) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("macbridge-notif-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databasePath = directory.appendingPathComponent("db").path
        ncprefsPath = directory.appendingPathComponent("ncprefs.plist").path
        self.includeDeliveredDate = includeDeliveredDate
        if createDatabase {
            try materializeDatabase()
        }
    }

    func materializeDatabase() throws {
        if db != nil { return }
        var handle: OpaquePointer?
        guard sqlite3_open(databasePath, &handle) == SQLITE_OK, let handle else {
            throw FixtureError(message: "无法创建临时通知库")
        }
        db = handle
        let recordSQL: String
        if includeDeliveredDate {
            recordSQL = """
            CREATE TABLE record (
              delivered_date REAL,
              data BLOB,
              app_id INTEGER,
              rec_id INTEGER PRIMARY KEY,
              flags INTEGER
            );
            """
        } else {
            recordSQL = """
            CREATE TABLE record (
              app_id INTEGER,
              data BLOB,
              rec_id INTEGER PRIMARY KEY
            );
            """
        }
        let appSQL = """
        CREATE TABLE app (
          identifier TEXT,
          badge INTEGER,
          app_id INTEGER PRIMARY KEY
        );
        """
        // 先把建表结果写回主库，避免只读连接在 WAL 尚未 checkpoint 时打开失败。
        try exec(recordSQL + appSQL + "PRAGMA journal_mode=WAL; PRAGMA wal_checkpoint(FULL);")
    }

    func setNcprefs(universalBundles: [String], plainBundles: [String] = []) throws {
        var apps: [[String: Any]] = universalBundles.map { bundle in
            ["bundle-id": bundle, "universal-app-id": bundle]
        }
        apps.append(contentsOf: plainBundles.map { ["bundle-id": $0] })
        let data = try binaryPlist(["apps": apps])
        try data.write(to: URL(fileURLWithPath: ncprefsPath))
    }

    func insert(recID: Int64, bundle: String, record: [String: Any]) throws {
        try insertRaw(recID: recID, bundle: bundle, payload: try binaryPlist(record))
    }

    func insertRaw(recID: Int64, bundle: String, payload: Data) throws {
        try materializeDatabase()
        let appID = try ensureApp(bundle)
        var stmt: OpaquePointer?
        let sql = "INSERT INTO record (rec_id, app_id, data) VALUES (?, ?, ?)"
        guard let db, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw FixtureError(message: sqliteMessage("准备写入通知失败"))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, recID)
        sqlite3_bind_int64(stmt, 2, appID)
        let bound = payload.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, 3, raw.baseAddress, Int32(payload.count), transient)
        }
        guard bound == SQLITE_OK, sqlite3_step(stmt) == SQLITE_DONE else {
            throw FixtureError(message: sqliteMessage("写入通知失败"))
        }
        try exec("PRAGMA wal_checkpoint(FULL);")
    }

    func close() {
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
    }

    private func ensureApp(_ bundle: String) throws -> Int64 {
        if let existing = appIDs[bundle] { return existing }
        let appID = nextAppID
        nextAppID += 1
        var stmt: OpaquePointer?
        guard let db, sqlite3_prepare_v2(db, "INSERT INTO app (app_id, identifier) VALUES (?, ?)", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw FixtureError(message: sqliteMessage("准备写入 app 失败"))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, appID)
        sqlite3_bind_text(stmt, 2, bundle, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw FixtureError(message: sqliteMessage("写入 app 失败"))
        }
        appIDs[bundle] = appID
        return appID
    }

    private func exec(_ sql: String) throws {
        guard let db, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw FixtureError(message: sqliteMessage("执行 SQL 失败"))
        }
    }

    private func sqliteMessage(_ prefix: String) -> String {
        let detail = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
        return "\(prefix): \(detail)"
    }
}

private func makeWatcher(
    fixture: UsernotedFixture,
    box: CaptureBox,
    pollInterval: TimeInterval = 0.05,
    standbyRetryInterval: TimeInterval = 0.1
) -> NotificationsWatcher {
    NotificationsWatcher(
        databasePath: fixture.databasePath,
        ncprefsPath: fixture.ncprefsPath,
        pollInterval: pollInterval,
        standbyRetryInterval: standbyRetryInterval,
        onCall: { box.addCall($0) },
        onHealthChange: { box.addHealth($0) }
    )
}

@Test func parsesBinaryPlistRequestFields() throws {
    let data = try binaryPlist([
        "req": [
            "titl": "你好",
            "subt": "副标题",
            "body": "正文",
            "iden": "n-1",
        ],
    ])
    let parsed = NotificationsWatcher.parseRecordPlist(data, fallbackBundleID: "com.tencent.xin")
    #expect(parsed?.bundleID == "com.tencent.xin")
    #expect(parsed?.notifID == "n-1")
    #expect(parsed?.title == "你好")
    #expect(parsed?.subtitle == "副标题")
    #expect(parsed?.body == "正文")
    #expect(parsed?.isRemoteOrIPhone == false)
}

@Test func remoteMarkerFlatFieldsAndCorruptPlist() throws {
    let remote = try binaryPlist([
        "app": "com.tencent.xin",
        "req": [
            "titl": "远程",
            "body": "来自手机",
            "srce": "iPhone",
        ],
    ])
    let remoteParsed = NotificationsWatcher.parseRecordPlist(remote, fallbackBundleID: nil)
    #expect(remoteParsed?.isRemoteOrIPhone == true)
    #expect(remoteParsed?.title == "远程")

    let flagged = try binaryPlist([
        "app": "com.alipay.iphoneclient",
        "title": "支付",
        "subtitle": "成功",
        "body": "1 元",
        "remote": true,
    ])
    let flat = NotificationsWatcher.parseRecordPlist(flagged, fallbackBundleID: "com.apple.Safari")
    #expect(flat?.bundleID == "com.alipay.iphoneclient")
    #expect(flat?.title == "支付")
    #expect(flat?.subtitle == "成功")
    #expect(flat?.body == "1 元")
    #expect(flat?.isRemoteOrIPhone == true)

    let arrayPlist = try binaryPlist(["不是字典"])
    #expect(NotificationsWatcher.parseRecordPlist(arrayPlist, fallbackBundleID: "com.apple.Safari") == nil)
    #expect(NotificationsWatcher.parseRecordPlist(Data([0x00, 0x01, 0xFF]), fallbackBundleID: "com.apple.Safari") == nil)
    #expect(NotificationsWatcher.parseRecordPlist(Data(), fallbackBundleID: "com.apple.Safari") == nil)
}

@Test func watcherSkipsHistoryAndReadsNewCall() async throws {
    let fixture = try UsernotedFixture(createDatabase: true, includeDeliveredDate: true)
    defer {
        fixture.close()
        try? FileManager.default.removeItem(at: fixture.directory)
    }
    try fixture.insert(recID: 1, bundle: "com.apple.mobilephone", record: [
        "req": ["titl": "旧来电", "body": "来电", "iden": "hist-1", "remote": true],
    ])

    let box = CaptureBox()
    let watcher = makeWatcher(fixture: fixture, box: box)
    defer { watcher.stop() }
    watcher.start()
    #expect(await waitUntil { box.healthSnapshot().contains(.active) })

    try fixture.insert(recID: 2, bundle: "com.apple.mobilephone", record: [
        "req": ["titl": "张三", "body": "来电", "iden": "new-1", "remote": true],
    ])
    #expect(await waitUntil { box.callsSnapshot().contains { $0.call_id == "new-1" } })
    let calls = box.callsSnapshot()
    #expect(calls.count == 1)
    #expect(calls.first?.caller_name == "张三")
    #expect(!calls.contains { $0.call_id == "hist-1" })
}

@Test func appNotificationsAreNotForwarded() async throws {
    let fixture = try UsernotedFixture(createDatabase: true, includeDeliveredDate: true)
    defer {
        fixture.close()
        try? FileManager.default.removeItem(at: fixture.directory)
    }
    try fixture.setNcprefs(universalBundles: ["com.tencent.xin", "com.apple.MobileSMS"])
    let box = CaptureBox()
    let watcher = makeWatcher(fixture: fixture, box: box)
    defer { watcher.stop() }
    watcher.start()
    #expect(await waitUntil { box.healthSnapshot().contains(.active) })

    try fixture.insert(recID: 1, bundle: "com.apple.MobileSMS", record: [
        "req": ["titl": "短信", "body": "验证码", "iden": "sms-1", "remote": true],
    ])
    try fixture.insert(recID: 2, bundle: "com.apple.Safari", record: [
        "req": ["titl": "本地", "body": "网页", "iden": "safari-1"],
    ])
    try fixture.insert(recID: 3, bundle: "com.tencent.xin", record: [
        "req": ["titl": "微信消息", "body": "在吗", "iden": "wx-1", "srce": "iPhone"],
    ])
    try fixture.insert(recID: 4, bundle: "com.apple.mobilephone", record: [
        "req": ["titl": "李四", "body": "来电", "iden": "call-only", "remote": true],
    ])

    #expect(await waitUntil { box.callsSnapshot().contains { $0.call_id == "call-only" } })
    try await Task.sleep(for: .milliseconds(250))
    #expect(box.callsSnapshot().count == 1)
}

@Test func phoneNotificationIsRoutedToCallCallback() async throws {
    let fixture = try UsernotedFixture(createDatabase: true, includeDeliveredDate: true)
    defer {
        fixture.close()
        try? FileManager.default.removeItem(at: fixture.directory)
    }
    let box = CaptureBox()
    let watcher = makeWatcher(fixture: fixture, box: box)
    defer { watcher.stop() }
    watcher.start()
    #expect(await waitUntil { box.healthSnapshot().contains(.active) })

    try fixture.insert(recID: 1, bundle: "com.apple.mobilephone", record: [
        "req": ["titl": "张三", "body": "来电", "iden": "call-1", "remote": true],
    ])
    #expect(await waitUntil { box.callsSnapshot().count == 1 })
    try await Task.sleep(for: .milliseconds(200))
    let calls = box.callsSnapshot()
    #expect(calls.count == 1)
    #expect(calls.first?.call_id == "call-1")
    #expect(calls.first?.state == "ringing")
    #expect(calls.first?.caller_name == "张三")
    #expect(calls.first?.service == "cellular")
}

@Test func corruptRecordIsSkippedAndLaterNotificationArrives() async throws {
    let fixture = try UsernotedFixture(createDatabase: true, includeDeliveredDate: false)
    defer {
        fixture.close()
        try? FileManager.default.removeItem(at: fixture.directory)
    }
    let box = CaptureBox()
    let watcher = makeWatcher(fixture: fixture, box: box)
    defer { watcher.stop() }
    watcher.start()
    #expect(await waitUntil { box.healthSnapshot().contains(.active) })

    try fixture.insertRaw(recID: 1, bundle: "com.apple.mobilephone", payload: Data([0x00, 0x01, 0x02, 0x03]))
    try fixture.insert(recID: 2, bundle: "com.apple.mobilephone", record: [
        "req": ["titl": "还能读到", "body": "来电", "iden": "after-corrupt", "remote": true],
    ])
    #expect(await waitUntil { box.callsSnapshot().contains { $0.call_id == "after-corrupt" } })
    #expect(box.callsSnapshot().count == 1)
    #expect(box.callsSnapshot().first?.caller_name == "还能读到")
}

@Test func missingDatabaseStaysOnStandbyUntilItAppears() async throws {
    let fixture = try UsernotedFixture(createDatabase: false, includeDeliveredDate: false)
    defer {
        fixture.close()
        try? FileManager.default.removeItem(at: fixture.directory)
    }
    try fixture.setNcprefs(universalBundles: ["com.tencent.xin"])
    let box = CaptureBox()
    let watcher = makeWatcher(fixture: fixture, box: box)
    defer { watcher.stop() }
    watcher.start()

    #expect(await waitUntil {
        box.healthSnapshot().contains { state in
            if case .standby(let reason) = state { return !reason.isEmpty }
            return false
        }
    })
    #expect(box.callsSnapshot().isEmpty)

    try fixture.materializeDatabase()
    #expect(await waitUntil { box.healthSnapshot().last == .active })

    try fixture.insert(recID: 1, bundle: "com.apple.mobilephone", record: [
        "req": ["titl": "恢复后", "body": "来电", "iden": "healed-1", "remote": true],
    ])
    #expect(await waitUntil { box.callsSnapshot().contains { $0.call_id == "healed-1" } })
    let calls = box.callsSnapshot()
    #expect(calls.count == 1)
    #expect(calls.first?.caller_name == "恢复后")
}

@Test func phoneNoticeClassifiesRingMissedAndIgnoresOtherApps() {
    let ringing = CallNotice.event(
        callID: "call-1",
        bundleID: "com.apple.mobilephone",
        title: "张三",
        subtitle: "13800138000",
        body: "来电"
    )
    #expect(ringing?.state == "ringing")
    #expect(ringing?.caller_name == "张三")
    #expect(ringing?.caller_handle == "13800138000")
    #expect(ringing?.service == "cellular")
    #expect(CallNotice.event(callID: "x", bundleID: "com.tencent.xin", title: "微信", subtitle: nil, body: "你好") == nil)

    let missed = CallNotice.event(
        callID: "call-2",
        bundleID: "com.apple.Phone",
        title: "未接来电",
        subtitle: "王五",
        body: nil
    )
    #expect(missed?.state == "missed")
    #expect(missed?.caller_name == "王五")
    #expect(missed?.service == "cellular")

    let face = CallNotice.event(
        callID: "ft-1",
        bundleID: "com.apple.FaceTime",
        title: "赵六",
        subtitle: nil,
        body: "FaceTime 音频"
    )
    #expect(face?.state == "ringing")
    #expect(face?.caller_name == "赵六")
    #expect(face?.service == "facetime")
}

@Test func repeatedCallRecordIsSentOnceAndMissedClosesTheSameCall() async throws {
    let fixture = try UsernotedFixture(createDatabase: true, includeDeliveredDate: true)
    defer {
        fixture.close()
        try? FileManager.default.removeItem(at: fixture.directory)
    }
    let box = CaptureBox()
    let watcher = makeWatcher(fixture: fixture, box: box)
    defer { watcher.stop() }
    watcher.start()
    #expect(await waitUntil { box.healthSnapshot().contains(.active) })

    let ringing: [String: Any] = [
        "req": ["titl": "张三", "subt": "13800138000", "body": "来电", "iden": "call-1", "remote": true],
    ]
    try fixture.insert(recID: 1, bundle: "com.apple.mobilephone", record: ringing)
    #expect(await waitUntil { box.callsSnapshot().count == 1 })

    try fixture.insert(recID: 2, bundle: "com.apple.mobilephone", record: ringing)
    try fixture.insert(recID: 3, bundle: "com.apple.mobilephone", record: [
        "req": ["titl": "未接来电", "subt": "张三", "iden": "call-miss", "remote": true],
    ])
    #expect(await waitUntil { box.callsSnapshot().contains { $0.state == "missed" } })
    try await Task.sleep(for: .milliseconds(200))
    let calls = box.callsSnapshot()
    #expect(calls.count == 2)
    #expect(calls[0].state == "ringing")
    #expect(calls[0].call_id == "call-1")
    #expect(calls[1].state == "missed")
    #expect(calls[1].call_id == "call-1")
    #expect(calls[1].caller_name == "张三")
}

@Test func protectedPathMapsPermissionErrorsSeparatelyFromMissingFiles() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("macbridge-tcc-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let database = directory.appendingPathComponent("db")
    try Data("x".utf8).write(to: database)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: database.path)
        try? FileManager.default.removeItem(at: directory)
    }

    #expect(DatabasePathProbe.status(of: database.path) == .present)
    #expect(DatabasePathProbe.status(of: directory.appendingPathComponent("absent").path) == .missing)

    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: directory.path)
    #expect(DatabasePathProbe.status(of: database.path) == .unauthorized)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)

    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: database.path)
    #expect(FileManager.default.fileExists(atPath: database.path))
    #expect(MessagesWatcher.standbyReason(rc: SQLITE_CANTOPEN, message: "unable to open database file", path: database.path) == "未授予完全磁盘访问权限")
    let missing = directory.appendingPathComponent("gone.db").path
    #expect(MessagesWatcher.standbyReason(rc: SQLITE_CANTOPEN, message: "unable to open database file", path: missing) == "短信数据库不存在")
    #expect(MessagesWatcher.standbyReason(rc: SQLITE_CANTOPEN, message: "unable to open database file: No such file or directory", path: database.path) == "短信数据库不存在")
    #expect(MessagesWatcher.readonlyURI(for: "/tmp/a b?c#d%.db") == "file:/tmp/a%20b%3Fc%23d%25.db?mode=ro")
}

