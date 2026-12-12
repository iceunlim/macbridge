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
    private var notes: [AppNotification] = []
    private var calls: [(String, String?, String?, String?)] = []
    private var health: [ModuleHealth] = []

    func addNote(_ note: AppNotification) {
        lock.lock()
        notes.append(note)
        lock.unlock()
    }

    func addCall(_ bundleID: String, _ title: String?, _ subtitle: String?, _ body: String?) {
        lock.lock()
        calls.append((bundleID, title, subtitle, body))
        lock.unlock()
    }

    func addHealth(_ state: ModuleHealth) {
        lock.lock()
        health.append(state)
        lock.unlock()
    }

    func notesSnapshot() -> [AppNotification] {
        lock.lock()
        defer { lock.unlock() }
        return notes
    }

    func callsSnapshot() -> [(String, String?, String?, String?)] {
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
    onlyIPhoneNotifications: Bool = true,
    appNameOverrides: [String: String] = [:],
    pollInterval: TimeInterval = 0.05,
    standbyRetryInterval: TimeInterval = 0.1
) -> NotificationsWatcher {
    NotificationsWatcher(
        databasePath: fixture.databasePath,
        ncprefsPath: fixture.ncprefsPath,
        onlyIPhoneNotifications: onlyIPhoneNotifications,
        appNameOverrides: appNameOverrides,
        pollInterval: pollInterval,
        standbyRetryInterval: standbyRetryInterval,
        onNotification: { box.addNote($0) },
        onCallNotification: { box.addCall($0, $1, $2, $3) },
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

@Test func resolvesAppNamesFromOverridesBundleAndHint() {
    #expect(NotificationsWatcher.friendlyAppName(
        bundleID: "com.apple.Safari",
        hint: "不用提示",
        overrides: ["com.apple.Safari": "我的浏览器"]
    ) == "我的浏览器")

    #expect(NotificationsWatcher.friendlyAppName(bundleID: "com.apple.finder", hint: "不用提示") == "Finder")

    #expect(NotificationsWatcher.friendlyAppName(bundleID: "com.example.FoodApp", hint: nil) == "FoodApp")
    #expect(NotificationsWatcher.friendlyAppName(bundleID: "com.example.my_app", hint: "示例") == "示例")
    #expect(NotificationsWatcher.friendlyAppName(
        bundleID: "com.tencent.xin",
        hint: "微信提示",
        overrides: ["COM.TENCENT.XIN": "微信"]
    ) == "微信")
}

@Test func watcherSkipsHistoryAndReadsNewIPhoneNotification() async throws {
    let fixture = try UsernotedFixture(createDatabase: true, includeDeliveredDate: true)
    defer {
        fixture.close()
        try? FileManager.default.removeItem(at: fixture.directory)
    }
    try fixture.setNcprefs(universalBundles: ["com.tencent.xin"])
    try fixture.insert(recID: 1, bundle: "com.tencent.xin", record: [
        "req": ["titl": "旧消息", "body": "忽略我", "iden": "hist-1"],
    ])

    let box = CaptureBox()
    let watcher = makeWatcher(fixture: fixture, box: box, appNameOverrides: ["com.tencent.xin": "微信"])
    defer { watcher.stop() }
    watcher.start()
    #expect(await waitUntil { box.healthSnapshot().contains(.active) })

    try fixture.insert(recID: 2, bundle: "com.tencent.xin", record: [
        "req": ["titl": "新消息", "subt": "副标题", "body": "正文", "iden": "new-1"],
    ])
    #expect(await waitUntil { box.notesSnapshot().contains { $0.notif_id == "new-1" } })

    let notes = box.notesSnapshot()
    #expect(notes.count == 1)
    #expect(notes.first?.bundle_id == "com.tencent.xin")
    #expect(notes.first?.app_name == "微信")
    #expect(notes.first?.title == "新消息")
    #expect(notes.first?.subtitle == "副标题")
    #expect(notes.first?.body == "正文")
    #expect(!notes.contains { $0.notif_id == "hist-1" })
}

@Test func blocksMobileSMSAndDropsLocalNotifications() async throws {
    let fixture = try UsernotedFixture(createDatabase: true, includeDeliveredDate: true)
    defer {
        fixture.close()
        try? FileManager.default.removeItem(at: fixture.directory)
    }
    try fixture.setNcprefs(universalBundles: ["com.tencent.xin", "com.apple.MobileSMS"])
    let box = CaptureBox()
    let watcher = makeWatcher(fixture: fixture, box: box, appNameOverrides: ["com.tencent.xin": "微信"])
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
        "req": ["titl": "微信消息", "body": "在吗", "iden": "wx-1"],
    ])
    try fixture.insert(recID: 4, bundle: "com.example.FoodApp", record: [
        "app": "com.example.FoodApp",
        "title": "外卖",
        "body": "已送达",
        "remote": true,
        "iden": "food-1",
    ])

    #expect(await waitUntil {
        let notes = box.notesSnapshot()
        return notes.contains { $0.notif_id == "wx-1" } && notes.contains { $0.notif_id == "food-1" }
    })
    try await Task.sleep(for: .milliseconds(250))
    let notes = box.notesSnapshot()
    #expect(notes.count == 2)
    #expect(notes.contains { $0.bundle_id == "com.tencent.xin" && $0.app_name == "微信" && $0.title == "微信消息" })
    #expect(notes.contains { $0.bundle_id == "com.example.FoodApp" && $0.app_name == "FoodApp" && $0.title == "外卖" })
    #expect(!notes.contains { $0.bundle_id == "com.apple.MobileSMS" })
    #expect(!notes.contains { $0.bundle_id == "com.apple.Safari" })
}

@Test func disablingIPhoneFilterForwardsLocalNotificationsButStillBlocksSMS() async throws {
    let fixture = try UsernotedFixture(createDatabase: true, includeDeliveredDate: false)
    defer {
        fixture.close()
        try? FileManager.default.removeItem(at: fixture.directory)
    }
    let box = CaptureBox()
    let watcher = makeWatcher(fixture: fixture, box: box, onlyIPhoneNotifications: false)
    defer { watcher.stop() }
    watcher.start()
    #expect(await waitUntil { box.healthSnapshot().contains(.active) })

    try fixture.insert(recID: 1, bundle: "com.apple.MobileSMS", record: [
        "req": ["titl": "短信", "body": "你好", "iden": "sms-2"],
    ])
    try fixture.insert(recID: 2, bundle: "com.apple.Safari", record: [
        "req": ["titl": "页面", "body": "本地通知", "iden": "safari-2"],
    ])
    #expect(await waitUntil { box.notesSnapshot().contains { $0.notif_id == "safari-2" } })
    try await Task.sleep(for: .milliseconds(250))
    let notes = box.notesSnapshot()
    #expect(notes.count == 1)
    #expect(notes.first?.bundle_id == "com.apple.Safari")
    #expect(notes.first?.app_name == NotificationsWatcher.friendlyAppName(bundleID: "com.apple.Safari", hint: nil))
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
    #expect(calls.first?.0 == "com.apple.mobilephone")
    #expect(calls.first?.1 == "张三")
    #expect(calls.first?.3 == "来电")
    #expect(box.notesSnapshot().isEmpty)
}

@Test func corruptRecordIsSkippedAndLaterNotificationArrives() async throws {
    let fixture = try UsernotedFixture(createDatabase: true, includeDeliveredDate: false)
    defer {
        fixture.close()
        try? FileManager.default.removeItem(at: fixture.directory)
    }
    let box = CaptureBox()
    let watcher = makeWatcher(fixture: fixture, box: box, onlyIPhoneNotifications: false)
    defer { watcher.stop() }
    watcher.start()
    #expect(await waitUntil { box.healthSnapshot().contains(.active) })

    try fixture.insertRaw(recID: 1, bundle: "com.example.FoodApp", payload: Data([0x00, 0x01, 0x02, 0x03]))
    try fixture.insert(recID: 2, bundle: "com.example.FoodApp", record: [
        "app": "com.example.FoodApp",
        "title": "还能读到",
        "body": "下一条",
        "iden": "after-corrupt",
    ])
    #expect(await waitUntil { box.notesSnapshot().contains { $0.notif_id == "after-corrupt" } })
    #expect(box.notesSnapshot().count == 1)
    #expect(box.notesSnapshot().first?.title == "还能读到")
}

@Test func missingDatabaseStaysOnStandbyUntilItAppears() async throws {
    let fixture = try UsernotedFixture(createDatabase: false, includeDeliveredDate: false)
    defer {
        fixture.close()
        try? FileManager.default.removeItem(at: fixture.directory)
    }
    try fixture.setNcprefs(universalBundles: ["com.tencent.xin"])
    let box = CaptureBox()
    let watcher = makeWatcher(fixture: fixture, box: box, appNameOverrides: ["com.tencent.xin": "微信"])
    defer { watcher.stop() }
    watcher.start()

    #expect(await waitUntil {
        box.healthSnapshot().contains { state in
            if case .standby(let reason) = state { return !reason.isEmpty }
            return false
        }
    })
    #expect(box.notesSnapshot().isEmpty)

    try fixture.materializeDatabase()
    #expect(await waitUntil { box.healthSnapshot().last == .active })

    try fixture.insert(recID: 1, bundle: "com.tencent.xin", record: [
        "req": ["titl": "恢复后", "body": "新通知", "iden": "healed-1"],
    ])
    #expect(await waitUntil { box.notesSnapshot().contains { $0.notif_id == "healed-1" } })
    let notes = box.notesSnapshot()
    #expect(notes.count == 1)
    #expect(notes.first?.app_name == "微信")
    #expect(notes.first?.title == "恢复后")
}

@Test func callParserTracksRingEnrichAnswerHangupAndDebounces() {
    let parser = CallEventParser()
    let id = "11111111-2222-4333-8444-555555555555"
    let ringing = #"{"category":"Call","eventMessage":"Incoming call ringing callUUID=\#(id) handle=<private> displayName=<private>"}"#
    let answered = #"{"category":"Call","eventMessage":"Call \#(id) state changed from ringing to active"}"#
    let ended = #"{"category":"Call","eventMessage":"Call \#(id) disconnected"}"#

    let ring = parser.processLogLine(ringing)
    #expect(ring?.call_id == id)
    #expect(ring?.state == "ringing")
    #expect(ring?.caller_name == nil)
    #expect(ring?.caller_handle == nil)
    #expect(ring?.service == "cellular")
    #expect(parser.processLogLine(ringing) == nil)

    let enriched = parser.enrichFromNotification(
        bundleID: "com.apple.mobilephone",
        title: "张三",
        subtitle: "13800138000",
        body: "来电"
    )
    #expect(enriched?.call_id == id)
    #expect(enriched?.state == "ringing")
    #expect(enriched?.caller_name == "张三")
    #expect(enriched?.caller_handle == "13800138000")
    #expect(enriched?.service == "cellular")
    #expect(parser.enrichFromNotification(
        bundleID: "com.apple.mobilephone",
        title: "张三",
        subtitle: "13800138000",
        body: "来电"
    ) == nil)

    let answer = parser.processLogLine(answered)
    #expect(answer?.state == "answered")
    #expect(answer?.caller_name == "张三")
    #expect(answer?.caller_handle == "13800138000")
    #expect(parser.processLogLine(answered) == nil)

    let hangup = parser.processLogLine(ended)
    #expect(hangup?.state == "ended")
    #expect(hangup?.caller_name == "张三")
    #expect(parser.processLogLine(ended) == nil)

    let faceTimeID = "22222222-3333-4444-8555-666666666666"
    let faceTime = parser.processLogLine(
        #"{"category":"Call","eventMessage":"Incoming FaceTime call ringing callUUID=\#(faceTimeID) handle=<private>"}"#
    )
    #expect(faceTime?.state == "ringing")
    #expect(faceTime?.service == "facetime")
    #expect(faceTime?.caller_name == nil)
    let named = parser.enrichFromNotification(
        bundleID: "com.apple.FaceTime",
        title: "王五",
        subtitle: nil,
        body: "FaceTime 音频"
    )
    #expect(named?.caller_name == "王五")
    #expect(named?.caller_handle == nil)
    #expect(named?.service == "facetime")
    let faceTimeEnd = parser.processLogLine(#"{"eventMessage":"Call \#(faceTimeID) disconnected"}"#)
    #expect(faceTimeEnd?.state == "ended")
    #expect(faceTimeEnd?.service == "facetime")
    #expect(faceTimeEnd?.caller_name == "王五")
}

@Test func notificationBeforeRingFillsCallerAndDeclineBecomesMissed() {
    let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
    let early = CallEventParser(now: { clock.date })
    let id = "33333333-4444-4555-8666-777777777777"
    let synthesized = early.enrichFromNotification(bundleID: "com.apple.Phone", title: "李四", subtitle: nil, body: nil)
    #expect(synthesized?.state == "ringing")
    #expect(synthesized?.caller_name == "李四")
    #expect(synthesized?.service == "cellular")
    let ring = early.processLogLine(
        #"{"eventMessage":"Incoming call ringing callUUID=\#(id) displayName=<private> handle=<private>"}"#
    )
    #expect(ring == nil)
    let ended = early.processLogLine(#"{"eventMessage":"Call \#(id) disconnected"}"#)
    #expect(ended?.state == "ended")
    #expect(ended?.call_id == synthesized?.call_id)
    #expect(ended?.caller_name == "李四")
    #expect(ended?.service == "cellular")

    let declined = CallEventParser()
    #expect(declined.processLogLine("Incoming call ringing callUUID=\(id)")?.state == "ringing")
    let missed = declined.processLogLine("Call \(id) declined")
    #expect(missed?.state == "missed")
    #expect(missed?.call_id == id)
    #expect(declined.processLogLine("Call \(id) declined") == nil)
}

@Test func notificationWithoutLiveLogStillRingsAndLaterLogDoesNotRepeat() {
    let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
    let parser = CallEventParser(now: { clock.date })
    let firstID = "44444444-5555-4666-8777-888888888888"
    let laterID = "55555555-6666-4777-8888-999999999999"

    let ringing = parser.enrichFromNotification(
        bundleID: "com.apple.mobilephone",
        title: "赵六",
        subtitle: "13900139000",
        body: "来电"
    )
    #expect(ringing?.state == "ringing")
    #expect(ringing?.caller_name == "赵六")
    #expect(ringing?.caller_handle == "13900139000")
    #expect(ringing?.call_id.hasPrefix("live-") == true)
    #expect(parser.enrichFromNotification(
        bundleID: "com.apple.mobilephone",
        title: "赵六",
        subtitle: "13900139000",
        body: "来电"
    ) == nil)

    let missed = CallEventParser()
    #expect(missed.enrichFromNotification(bundleID: "com.apple.Phone", title: "未接来电", subtitle: "王五", body: nil) == nil)
    #expect(missed.enrichFromNotification(bundleID: "com.apple.FaceTime", title: "王五", subtitle: nil, body: "Missed call") == nil)
    let afterMissed = missed.processLogLine(
        #"{"eventMessage":"Incoming call ringing callUUID=\#(laterID) displayName=<private> handle=<private>"}"#
    )
    #expect(afterMissed?.state == "ringing")
    #expect(afterMissed?.caller_name == nil)
    #expect(afterMissed?.caller_handle == nil)

    clock.advance(3)
    #expect(parser.processLogLine(
        #"{"eventMessage":"Incoming call ringing callUUID=\#(firstID) handle=<private>"}"#
    ) == nil)
    let answered = parser.processLogLine(
        #"{"eventMessage":"Call \#(firstID) state changed from ringing to active"}"#
    )
    #expect(answered?.state == "answered")
    #expect(answered?.call_id == ringing?.call_id)
    #expect(answered?.caller_name == "赵六")
    #expect(answered?.caller_handle == "13900139000")

    clock.advance(6)
    let another = parser.processLogLine(
        #"{"eventMessage":"Incoming call ringing callUUID=\#(laterID) displayName=孙七"}"#
    )
    #expect(another?.state == "ringing")
    #expect(another?.call_id == laterID)
    #expect(another?.caller_name == "孙七")
    #expect(another?.call_id != ringing?.call_id)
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

@Test func invalidCallLogAndBadgeNoiseDoNotEmitEvents() {
    let parser = CallEventParser()
    #expect(parser.processLogLine("{not json") == nil)
    #expect(parser.processLogLine("{") == nil)
    #expect(parser.processLogLine("") == nil)
    #expect(parser.processLogLine(#"{"category":"Badging","eventMessage":"Setting badge counts missedFaceTimeCalls: 1 missedTelephonyCalls: 2 found missed calls <private>"}"#) == nil)
    #expect(parser.processLogLine(#"{"category":"DaemonController","eventMessage":"Request to block until connected"}"#) == nil)
    #expect(parser.processLogLine(#"{"eventMessage":" => Not blocking, already connected"}"#) == nil)
    #expect(parser.enrichFromNotification(bundleID: "com.tencent.xin", title: "微信", subtitle: nil, body: "你好") == nil)
}

@Test func missingLogExecutableReportsStandbyWithoutCrashing() async {
    let box = CaptureBox()
    let missing = "/tmp/continuity-bridge-missing-log-\(UUID().uuidString)"
    let watcher = CallWatcher(
        onEvent: { _ in },
        onHealthChange: { box.addHealth($0) },
        logExecutable: missing,
        logArguments: ["stream"]
    )
    defer { watcher.stop() }
    watcher.start()
    #expect(await waitUntil {
        box.healthSnapshot().contains { state in
            if case .standby(let reason) = state { return !reason.isEmpty }
            return false
        }
    })
}

@Test func stopTerminatesLogChildProcess() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("macbridge-log-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let script = directory.appendingPathComponent("fake-log.sh")
    // exec 替换掉 shell，终止信号会直接落到 sleep，不会留下孤儿进程。
    let token = "macbridge-sleep-\(UUID().uuidString)"
    try "#!/bin/sh\nexec -a \(token) sleep 120\n".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    defer { try? FileManager.default.removeItem(at: directory) }

    let box = CaptureBox()
    let watcher = CallWatcher(
        onEvent: { _ in },
        onHealthChange: { box.addHealth($0) },
        logExecutable: script.path,
        logArguments: []
    )
    watcher.start()
    #expect(await waitUntil { box.healthSnapshot().contains(.active) })
    watcher.stop()

    let listing = processListing()
    #expect(!listing.contains(token))
}

private final class MutableClock: @unchecked Sendable {
    private var current: Date
    init(_ date: Date) { current = date }
    var date: Date { current }
    func advance(_ seconds: TimeInterval) { current = current.addingTimeInterval(seconds) }
}

private func processListing() -> String {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/ps")
    proc.arguments = ["-ax", "-o", "pid=,stat=,command="]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    do {
        try proc.run()
    } catch {
        return ""
    }
    // 必须先读完管道再 wait，否则 ps 输出超过管道容量时两边会互相卡住。
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    return String(data: data, encoding: .utf8) ?? ""
}
