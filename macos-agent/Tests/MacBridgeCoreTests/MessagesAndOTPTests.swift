import Contacts
import Foundation
import SQLite3
import Testing
import TypedStreamUnarchiver
@testable import MacBridgeCore

@Test func extractsChineseVerificationCodeBesideDistractors() {
    let text = "【招商银行】您正在登录网上银行，验证码为384291。2026年消费100.00元，手机13800138000，客服95588。"
    #expect(OTPExtractor.extract(from: text) == "384291")
    #expect(OTPExtractor.extract(from: "动态码9021，请在5分钟内输入。") == "9021")
    #expect(OTPExtractor.extract(from: "安全码12345678") == "12345678")
}

@Test func extractsEnglishOTPAndVerificationCode() {
    #expect(OTPExtractor.extract(from: "Your OTP is 839201. Do not share it.") == "839201")
    #expect(OTPExtractor.extract(from: "Your verification code is 492813.") == "492813")
    #expect(OTPExtractor.extract(from: "PIN: 44819") == "44819")
    #expect(OTPExtractor.extract(from: "passcode 902133") == "902133")
}

@Test func ignoresOrdinaryMessagesAndUnscopedNumbers() {
    #expect(OTPExtractor.extract(from: "今晚七点在3号楼3201室开会，记得带笔记本。") == nil)
    #expect(OTPExtractor.extract(from: "See you at the station tonight.") == nil)
    #expect(OTPExtractor.extract(from: "验证码123") == nil)
    #expect(OTPExtractor.extract(from: "验证码123456789") == nil)
}

@Test func doesNotTreatYearAmountPhoneOrServiceNumberAsCode() {
    let unscoped = "您的尾号6228卡于2026年12月12日消费100.00元，手机号13800138000，客服95588。"
    #expect(OTPExtractor.extract(from: unscoped) == nil)

    #expect(OTPExtractor.extract(from: "验证码2026年，请输入672910") == "672910")
    #expect(OTPExtractor.extract(from: "验证码25000元，请输入672910") == "672910")
    #expect(OTPExtractor.extract(from: "验证码20000.50，请输入672910") == "672910")
    #expect(OTPExtractor.extract(from: "验证码95588，请输入672910") == "95588")
    #expect(OTPExtractor.extract(from: "验证码95588，请输入672910", excludedNumbers: ["95588"]) == "672910")
    #expect(OTPExtractor.extract(from: "验证码13800138000，请输入672910") == "672910")
    #expect(OTPExtractor.extract(from: "年份2026的账单已出。") == nil)
}

@Test func normalizesPhoneKeysByLast10And11Digits() {
    #expect(
        ContactResolver.normalizedPhoneKeys("+86 138-0013-8000")
            == ["8613800138000", "13800138000", "3800138000"]
    )
    #expect(ContactResolver.normalizedPhoneKeys("4155550138") == ["4155550138"])
    #expect(ContactResolver.normalizedPhoneKeys("12-34") == ["1234"])
    #expect(ContactResolver.normalizedPhoneKeys("12") == [])
    #expect(ContactResolver.normalizedEmail("  User@Example.com ") == "user@example.com")
    #expect(ContactResolver.normalizedEmail("13800138000") == nil)
}

@Test func returnsNilForBlankHandlesWithoutContactPrompt() {
    let resolver = ContactResolver()
    #expect(resolver.name(for: "") == nil)
    #expect(resolver.name(for: "   ") == nil)
    if CNContactStore.authorizationStatus(for: .contacts) != .authorized {
        #expect(resolver.name(for: "+86 138-0013-8000") == nil)
        #expect(resolver.name(for: "person@example.com") == nil)
    }
}

@Test func parsesKeyedArchiveAndTypedStreamBodies() throws {
    let keyed = try NSKeyedArchiver.archivedData(
        withRootObject: NSAttributedString(string: "你好，验证码582013"),
        requiringSecureCoding: true
    )
    let keyedBody = try #require(MessagesWatcher.parseAttributedBody(keyed))
    #expect(keyedBody.text == "你好，验证码582013")
    #expect(keyedBody.appleOTPCode == nil)

    let typed = try #require(CBArchiveTypedStream(NSAttributedString(string: "hi")))
    #expect(MessagesWatcher.parseAttributedBody(typed)?.text == "hi")
}

@Test func returnsNilForCorruptAttributedBody() {
    #expect(MessagesWatcher.parseAttributedBody(Data()) == nil)
    #expect(MessagesWatcher.parseAttributedBody(Data([0x00, 0xFF, 0x2B, 0x04])) == nil)

    var brokenTypedStream = Data([0x04, 0x0B])
    brokenTypedStream.append(contentsOf: "streamtyped".utf8)
    brokenTypedStream.append(contentsOf: [0xFF, 0x00, 0x13, 0x37])
    #expect(MessagesWatcher.parseAttributedBody(brokenTypedStream) == nil)

    var brokenKeyed = Data("bplist00".utf8)
    brokenKeyed.append(contentsOf: [0xFF, 0x00, 0x01])
    #expect(MessagesWatcher.parseAttributedBody(brokenKeyed) == nil)
}

@Test func ignoresHistoryAndOutboundThenCapturesNewInboundSMS() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let dbPath = dir.appendingPathComponent("chat.db").path

    let setup = try openReadWrite(dbPath)
    try createChatSchema(setup)
    try execSQL(setup, "INSERT INTO handle (ROWID, id) VALUES (1, '+8613800138000')")
    try insertMessage(
        setup,
        rowID: 1,
        text: "历史验证码111111",
        body: nil,
        fromMe: 0,
        handleID: 1
    )
    try insertMessage(
        setup,
        rowID: 2,
        text: "我发出的验证码222222",
        body: nil,
        fromMe: 1,
        handleID: 1
    )
    sqlite3_close(setup)

    let log = WatchLog()
    let watcher = MessagesWatcher(
        databasePath: dbPath,
        pollInterval: 0.12,
        standbyRetryInterval: 0.12,
        onSMS: { log.addSMS($0) },
        onHealthChange: { log.addHealth($0) }
    )
    defer { watcher.stop() }
    watcher.start()

    let started = log.snapshot()
    #expect(started.health.contains(.active))
    #expect(started.messages.isEmpty)

    let attributed = String(repeating: "甲", count: 40) + "验证码为839201"
    let writer = try openReadWrite(dbPath)
    try insertMessage(
        writer,
        rowID: 3,
        text: "【招商银行】您正在登录网上银行，验证码为384291。",
        body: nil,
        fromMe: 0,
        handleID: 1
    )
    try insertMessage(writer, rowID: 4, text: nil, body: Data([0x00, 0x01, 0x02]), fromMe: 0, handleID: 1)
    try insertMessage(
        writer,
        rowID: 5,
        text: "   ",
        body: try attributedBody(attributed),
        fromMe: 0,
        handleID: 1
    )
    try insertMessage(
        writer,
        rowID: 6,
        text: "我发出的验证码999999",
        body: nil,
        fromMe: 1,
        handleID: 1
    )
    sqlite3_close(writer)

    let arrived = await waitUntil { log.snapshot().messages.count >= 2 }
    #expect(arrived)
    try await Task.sleep(for: .milliseconds(450))

    let messages = log.snapshot().messages
    #expect(messages.map(\.msg_id) == ["3", "5"])
    #expect(messages.map(\.otp_code) == ["384291", "839201"])
    #expect(messages.map(\.sender_handle) == ["+8613800138000", "+8613800138000"])
    #expect(messages[0].body.contains("384291"))
    #expect(messages[1].body == attributed)
    #expect(messages.allSatisfy { $0.otp_code != "111111" && $0.otp_code != "222222" && $0.otp_code != "999999" })
}

@Test func standsByWhenDatabaseIsMissingThenRecovers() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let finalURL = dir.appendingPathComponent("chat.db")

    let log = WatchLog()
    let watcher = MessagesWatcher(
        databasePath: finalURL.path,
        pollInterval: 0.12,
        standbyRetryInterval: 0.12,
        onSMS: { log.addSMS($0) },
        onHealthChange: { log.addHealth($0) }
    )
    defer { watcher.stop() }
    watcher.start()
    #expect(log.snapshot().health == [.standby(L10n.messagesDatabaseMissing())])

    let staging = dir.appendingPathComponent("staging.db")
    let setup = try openReadWrite(staging.path)
    try createChatSchema(setup)
    try execSQL(setup, "INSERT INTO handle (ROWID, id) VALUES (7, 'alice@example.com')")
    try insertMessage(setup, rowID: 1, text: "历史验证码111111", body: nil, fromMe: 0, handleID: 7)
    sqlite3_close(setup)
    try FileManager.default.moveItem(at: staging, to: finalURL)

    let becameActive = await waitUntil { log.snapshot().health.contains(.active) }
    #expect(becameActive)
    #expect(log.snapshot().messages.isEmpty)

    let writer = try openReadWrite(finalURL.path)
    try insertMessage(writer, rowID: 2, text: "登录验证码为672910", body: nil, fromMe: 0, handleID: 7)
    try insertMessage(writer, rowID: 3, text: "我发出的验证码222222", body: nil, fromMe: 1, handleID: 7)
    sqlite3_close(writer)

    let arrived = await waitUntil { log.snapshot().messages.contains { $0.otp_code == "672910" } }
    #expect(arrived)
    try await Task.sleep(for: .milliseconds(450))

    let snapshot = log.snapshot()
    #expect(snapshot.messages.map(\.otp_code) == ["672910"])
    #expect(snapshot.messages.first?.sender_handle == "alice@example.com")
    #expect(snapshot.messages.first?.body == "登录验证码为672910")
    #expect(snapshot.health.first == .standby(L10n.messagesDatabaseMissing()))
    #expect(snapshot.health.last == .active)
}

@Test func standsByWhenMessageTableIsMissing() throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let dbPath = dir.appendingPathComponent("chat.db").path
    let db = try openReadWrite(dbPath)
    sqlite3_close(db)

    let log = WatchLog()
    let watcher = MessagesWatcher(
        databasePath: dbPath,
        pollInterval: 0.2,
        standbyRetryInterval: 30,
        onSMS: { log.addSMS($0) },
        onHealthChange: { log.addHealth($0) }
    )
    defer { watcher.stop() }
    watcher.start()

    #expect(log.snapshot().health == [.standby(L10n.messagesDatabaseSchema())])
    #expect(log.snapshot().messages.isEmpty)
}

@Test func oldConfigDefaultsNewSwitchesAndKeepsExplicitDisables() throws {
    let legacy = """
    {"relay_url":"wss://relay.example","pair_id":"default","peer_pub":"abc"}
    """
    let decoded = try JSONDecoder().decode(AgentConfig.self, from: Data(legacy.utf8))
    #expect(decoded.relay_url == "wss://relay.example")
    #expect(decoded.pair_id == "default")
    #expect(decoded.peer_pub == "abc")
    #expect(decoded.enable_clipboard == true)
    #expect(decoded.enable_sms == true)
    #expect(decoded.enable_calls == true)
    #expect(decoded.enable_notifications == true)
    #expect(decoded.only_iphone_notifications == true)
    #expect(decoded.blocked_notification_bundles == ["com.apple.MobileSMS"])
    #expect(decoded.allowed_notification_bundles == nil)
    #expect(decoded.max_clip_bytes == ProtocolConst.maxClipboardBytes)
    #expect(decoded.ignored_apps.contains("com.apple.Passwords"))
    #expect(decoded.app_name_overrides.isEmpty)
    #expect(decoded.otp_keywords == nil)
    #expect(decoded.otp_patterns == [])
    #expect(decoded.otp_excluded_numbers == [])

    let explicit = """
    {"relay_url":"wss://relay.example","pair_id":"p","peer_pub":"k","enable_sms":false,"enable_clipboard":true,"allowed_notification_bundles":["com.tencent.xin"]}
    """
    let narrowed = try JSONDecoder().decode(AgentConfig.self, from: Data(explicit.utf8))
    #expect(narrowed.enable_sms == false)
    #expect(narrowed.enable_clipboard == true)
    #expect(narrowed.enable_calls == true)
    #expect(narrowed.allowed_notification_bundles == ["com.tencent.xin"])

    let encoded = try JSONEncoder().encode(decoded)
    let roundTrip = try JSONDecoder().decode(AgentConfig.self, from: encoded)
    #expect(roundTrip.enable_notifications == true)
    #expect(roundTrip.blocked_notification_bundles == ["com.apple.MobileSMS"])
    #expect(roundTrip.otp_keywords == nil)
    #expect(roundTrip.otp_patterns == [])
    #expect(roundTrip.otp_excluded_numbers == [])

    let custom = """
    {"relay_url":"wss://relay.example","pair_id":"p","peer_pub":"k","otp_keywords":["暗语"],"otp_patterns":["标记([0-9]{4})"],"otp_excluded_numbers":["95588"],"app_name_overrides":{"com.example.App":"示例"}}
    """
    let configured = try JSONDecoder().decode(AgentConfig.self, from: Data(custom.utf8))
    #expect(configured.otp_keywords == ["暗语"])
    #expect(configured.otp_patterns == ["标记([0-9]{4})"])
    #expect(configured.otp_excluded_numbers == ["95588"])
    #expect(configured.app_name_overrides["com.example.App"] == "示例")
}

@Test func contactLookupRetriesAfterFailureAndRefreshesOnTTLOrAuthorization() {
    let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
    let attempts = CounterBox()
    let resolver = ContactResolver(
        cacheTTL: 300,
        failureBackoff: 0,
        now: { clock.date },
        isAuthorized: { true },
        loader: {
            attempts.value += 1
            if attempts.value == 1 {
                return .failed
            }
            if attempts.value == 2 {
                return .ready(phones: ["13800138000": "张三"], emails: [:])
            }
            return .ready(phones: ["13800138000": "李四"], emails: [:])
        }
    )
    #expect(resolver.name(for: "13800138000") == nil)
    #expect(attempts.value == 1)
    #expect(resolver.name(for: "13800138000") == "张三")
    #expect(attempts.value == 2)
    clock.advance(299)
    #expect(resolver.name(for: "13800138000") == "张三")
    #expect(attempts.value == 2)
    clock.advance(2)
    #expect(resolver.name(for: "13800138000") == "李四")
    #expect(attempts.value == 3)

    let authorized = FlagBox(false)
    let authAttempts = CounterBox()
    let gated = ContactResolver(
        cacheTTL: 300,
        failureBackoff: 60,
        now: { clock.date },
        isAuthorized: { authorized.value },
        loader: {
            authAttempts.value += 1
            return .ready(phones: [:], emails: ["a@b.co": "王五"])
        }
    )
    #expect(gated.name(for: "a@b.co") == nil)
    #expect(authAttempts.value == 0)
    authorized.value = true
    #expect(gated.name(for: "a@b.co") == "王五")
    #expect(authAttempts.value == 1)
}

@Test func unreadableMessagesDirectoryStandsByForFullDiskAccess() throws {
    let dir = try makeTempDirectory()
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try? FileManager.default.removeItem(at: dir)
    }
    let db = dir.appendingPathComponent("chat.db")
    try Data([0x00]).write(to: db)
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dir.path)

    let log = WatchLog()
    let watcher = MessagesWatcher(
        databasePath: db.path,
        pollInterval: 1,
        standbyRetryInterval: 30,
        onSMS: { log.addSMS($0) },
        onHealthChange: { log.addHealth($0) }
    )
    defer { watcher.stop() }
    watcher.start()
    #expect(log.snapshot().health == [.standby(L10n.fullDiskAccessRequired())])
    #expect(log.snapshot().messages.isEmpty)
}

@Test func readsAppleMarkedCodeWithoutKeywords() throws {
    let plain = try keyedAttributedBody("Token 749201", covering: "749201", attribute: "marked")
    let plainDetails = try #require(MessagesWatcher.parseAttributedBody(plain))
    #expect(plainDetails.text == "Token 749201")
    #expect(plainDetails.appleOTPCode == "749201")

    let coded = try keyedAttributedBody(
        "Token hidden",
        covering: "hidden",
        attribute: ["displayCode": "660011", "code": "111111", "AuthCode": "222222"]
    )
    #expect(MessagesWatcher.parseAttributedBody(coded)?.appleOTPCode == "660011")

    let google = try keyedAttributedBody("Token G-482910", covering: "G-482910", attribute: "marker")
    #expect(MessagesWatcher.parseAttributedBody(google)?.appleOTPCode == "482910")
    let spaced = try keyedAttributedBody("Token 123 456", covering: "123 456", attribute: ["displayCode": "123 456"])
    #expect(MessagesWatcher.parseAttributedBody(spaced)?.appleOTPCode == "123456")
    let dashed = try keyedAttributedBody("Token 123-456", covering: "123-456", attribute: "123-456")
    #expect(MessagesWatcher.parseAttributedBody(dashed)?.appleOTPCode == "123456")
    let leadingZero = try keyedAttributedBody("Token 012 345", covering: "012 345", attribute: ["displayCode": "012 345"])
    #expect(MessagesWatcher.parseAttributedBody(leadingZero)?.appleOTPCode == "012345")
    let trailingZero = try keyedAttributedBody("Token 123-045", covering: "123-045", attribute: "123-045")
    #expect(MessagesWatcher.parseAttributedBody(trailingZero)?.appleOTPCode == "123045")
}

@Test func readsAppleCodeFromLegacyTypedStreamAndIgnoresCorruptArchives() throws {
    let text = "Token 749201"
    let string = NSMutableAttributedString(string: text)
    let range = (text as NSString).range(of: "749201")
    string.addAttribute(
        NSAttributedString.Key("__kIMOneTimeCodeAttributeName"),
        value: ["displayCode": "749201"],
        range: range
    )
    let archived = try #require(CBArchiveTypedStream(string))
    let details = try #require(MessagesWatcher.parseAttributedBody(archived))
    #expect(details.text == text)
    #expect(details.appleOTPCode == "749201")
}

@Test func capturesAppleMarkedCodeFromChatDatabase() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let dbPath = dir.appendingPathComponent("chat.db").path
    let setup = try openReadWrite(dbPath)
    try createChatSchema(setup)
    try execSQL(setup, "INSERT INTO handle (ROWID, id) VALUES (1, '+8613800138001')")
    try insertMessage(setup, rowID: 1, text: "历史消息", body: nil, fromMe: 0, handleID: 1)
    sqlite3_close(setup)

    let log = WatchLog()
    let watcher = MessagesWatcher(
        databasePath: dbPath,
        pollInterval: 0.12,
        standbyRetryInterval: 0.12,
        onSMS: { log.addSMS($0) },
        onHealthChange: { log.addHealth($0) }
    )
    defer { watcher.stop() }
    watcher.start()
    #expect(log.snapshot().health.contains(.active))

    let plain = try keyedAttributedBody("Token 749201", covering: "749201", attribute: "marked")
    let hidden = try keyedAttributedBody(
        "Token hidden",
        covering: "hidden",
        attribute: ["displayCode": "660011"]
    )
    let writer = try openReadWrite(dbPath)
    try insertMessage(writer, rowID: 2, text: "Token 749201", body: plain, fromMe: 0, handleID: 1)
    try insertMessage(writer, rowID: 3, text: nil, body: hidden, fromMe: 0, handleID: 1)
    sqlite3_close(writer)

    let arrived = await waitUntil { log.snapshot().messages.count >= 2 }
    #expect(arrived)
    try await Task.sleep(for: .milliseconds(450))

    let messages = log.snapshot().messages
    #expect(messages.map(\.msg_id) == ["2", "3"])
    #expect(messages.map(\.otp_code) == ["749201", "660011"])
    #expect(messages[0].body == "Token 749201")
    #expect(messages[1].body == "Token hidden")
}

@Test func extractsCommunityFormatsAndMixedCodes() {
    #expect(OTPExtractor.extract(from: "Your Google verification code is G-482910") == "482910")
    #expect(OTPExtractor.extract(from: "验证码 123 456，请及时输入") == "123456")
    #expect(OTPExtractor.extract(from: "验证码123-456") == "123456")
    #expect(OTPExtractor.extract(from: "验证码 X7Y9Z2") == "X7Y9Z2")
    #expect(OTPExtractor.extract(from: "Your code is A3K9B2.") == "A3K9B2")
    #expect(OTPExtractor.extract(from: "【銀行】驗證碼為582910，請於5分鐘內輸入。") == "582910")
    #expect(OTPExtractor.extract(from: "交易码 448812") == "448812")
    #expect(OTPExtractor.extract(from: "授权码：102938") == "102938")
    #expect(OTPExtractor.extract(from: "動態密碼 667721") == "667721")
    #expect(OTPExtractor.extract(from: "123456验证码654321") == "654321")
    #expect(OTPExtractor.extract(from: "验证码见 https://example.com/X7Y9Z2 谢谢") == nil)
    #expect(OTPExtractor.extract(from: "验证码联系 user@X7Y9Z2.com") == nil)
}

@Test func keepsZeroPrefixedSeparatedCodesAndDropsLandlines() {
    #expect(OTPExtractor.extract(from: "验证码012 345") == "012345")
    #expect(OTPExtractor.extract(from: "验证码123 045") == "123045")
    #expect(OTPExtractor.extract(from: "验证码123-045") == "123045")
    #expect(OTPExtractor.extract(from: "验证码请拨010-8888") == nil)
    #expect(OTPExtractor.extract(from: "验证码请拨0755-88881234") == nil)
    #expect(OTPExtractor.extract(from: "验证码请拨010-8888，或使用394821") == "394821")
    #expect(OTPExtractor.extract(from: "验证码请拨0755-88881234，或使用394821") == "394821")
}

@Test func ignoresDistractorsCloserThanTheRealCode() {
    let bank = "【招商银行】您尾号8888的储蓄卡于2026年12月12日14:30消费1000.00元，动态密码394821，如有疑问致电95555"
    #expect(OTPExtractor.extract(from: bank) == "394821")
    #expect(OTPExtractor.extract(from: "动态密码1000.00元，序号394821") == "394821")
    #expect(OTPExtractor.extract(from: "验证码见尾号8888，请改用394821") == "394821")
    #expect(OTPExtractor.extract(from: "验证码见订单号12345678，实际为394821") == "394821")
    #expect(OTPExtractor.extract(from: "验证码请拨010-8888，或使用394821") == "394821")
    #expect(OTPExtractor.extract(from: "验证码见2026-12-12后使用394821") == "394821")
    #expect(OTPExtractor.extract(from: "回复1234确认退订本服务") == nil)
    #expect(OTPExtractor.extract(from: "回复确认码123456") == nil)
    #expect(OTPExtractor.extract(from: "回复1234是验证码，真正的是394821") == "394821")
}

@Test func appliesCustomKeywordsAndPatternsBeforeBuiltInRules() {
    #expect(OTPExtractor.extract(from: "暗语445566已发送") == nil)
    #expect(OTPExtractor.extract(from: "暗语445566已发送", keywords: ["暗语"]) == "445566")
    #expect(OTPExtractor.extract(from: "请输入暗号X445566", keywords: ["暗号."]) == nil)
    #expect(OTPExtractor.extract(from: "请输入暗号. 445566", keywords: ["暗号."]) == "445566")
    #expect(OTPExtractor.extract(from: "验证码111111，工单号222222", patterns: ["工单号([0-9]{6})"]) == "222222")
    #expect(OTPExtractor.extract(from: "标记998877结束", patterns: ["标记[0-9]{6}"]) == "标记998877")
    #expect(OTPExtractor.extract(from: "验证码384291", patterns: ["[unclosed", "*"]) == "384291")
}

@Test func forwardsCustomOTPRulesFromTheWatcher() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let dbPath = dir.appendingPathComponent("chat.db").path
    let setup = try openReadWrite(dbPath)
    try createChatSchema(setup)
    try execSQL(setup, "INSERT INTO handle (ROWID, id) VALUES (1, 'bob@example.com')")
    try insertMessage(setup, rowID: 1, text: "历史", body: nil, fromMe: 0, handleID: 1)
    sqlite3_close(setup)

    let log = WatchLog()
    let watcher = MessagesWatcher(
        databasePath: dbPath,
        pollInterval: 0.12,
        standbyRetryInterval: 0.12,
        otpKeywords: ["暗语"],
        otpPatterns: ["[unclosed", "流水([A-Z0-9]{6})"],
        onSMS: { log.addSMS($0) },
        onHealthChange: { log.addHealth($0) }
    )
    defer { watcher.stop() }
    watcher.start()
    #expect(log.snapshot().health.contains(.active))

    let writer = try openReadWrite(dbPath)
    try insertMessage(writer, rowID: 2, text: "暗语445566已发送", body: nil, fromMe: 0, handleID: 1)
    try insertMessage(writer, rowID: 3, text: "流水ZX9K2Q请查收", body: nil, fromMe: 0, handleID: 1)
    try insertMessage(writer, rowID: 4, text: "验证码384291", body: nil, fromMe: 0, handleID: 1)
    sqlite3_close(writer)

    let arrived = await waitUntil { log.snapshot().messages.count >= 3 }
    #expect(arrived)
    try await Task.sleep(for: .milliseconds(450))
    #expect(log.snapshot().messages.map(\.otp_code) == ["445566", "ZX9K2Q", "384291"])
}

private func keyedAttributedBody(_ text: String, covering snippet: String, attribute: Any) throws -> Data {
    let string = NSMutableAttributedString(string: text)
    let range = (text as NSString).range(of: snippet)
    guard range.location != NSNotFound else {
        throw FixtureError(description: "样本文本里没有 \(snippet)")
    }
    string.addAttribute(NSAttributedString.Key("__kIMOneTimeCodeAttributeName"), value: attribute, range: range)
    return try NSKeyedArchiver.archivedData(withRootObject: string, requiringSecureCoding: true)
}

private final class FlagBox: @unchecked Sendable {
    var value: Bool
    init(_ value: Bool) { self.value = value }
}

private final class CounterBox: @unchecked Sendable {
    var value = 0
}

private final class MutableClock: @unchecked Sendable {
    private var current: Date
    init(_ date: Date) { current = date }
    var date: Date { current }
    func advance(_ seconds: TimeInterval) { current = current.addingTimeInterval(seconds) }
}

private final class WatchLog: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [SMSReceived] = []
    private var health: [ModuleHealth] = []

    func addSMS(_ message: SMSReceived) {
        lock.lock()
        messages.append(message)
        lock.unlock()
    }

    func addHealth(_ state: ModuleHealth) {
        lock.lock()
        health.append(state)
        lock.unlock()
    }

    func snapshot() -> (messages: [SMSReceived], health: [ModuleHealth]) {
        lock.lock()
        defer { lock.unlock() }
        return (messages, health)
    }
}

private func waitUntil(
    timeout: Duration = .seconds(5),
    _ condition: @escaping @Sendable () -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !condition() {
        if clock.now >= deadline {
            return false
        }
        try? await clock.sleep(for: .milliseconds(30))
    }
    return true
}

private func makeTempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("macbridge-messages-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private struct FixtureError: Error, CustomStringConvertible {
    let description: String
}

private func openReadWrite(_ path: String) throws -> OpaquePointer {
    var db: OpaquePointer?
    let rc = sqlite3_open(path, &db)
    guard rc == SQLITE_OK, let db else {
        throw FixtureError(description: "无法打开测试数据库 \(rc)")
    }
    sqlite3_busy_timeout(db, 2000)
    return db
}

private func execSQL(_ db: OpaquePointer, _ sql: String) throws {
    var error: UnsafeMutablePointer<CChar>?
    let rc = sqlite3_exec(db, sql, nil, nil, &error)
    if rc != SQLITE_OK {
        let message = error.map { String(cString: $0) } ?? "sqlite \(rc)"
        sqlite3_free(error)
        throw FixtureError(description: message)
    }
}

private func createChatSchema(_ db: OpaquePointer) throws {
    try execSQL(db, """
    CREATE TABLE handle (
      ROWID INTEGER PRIMARY KEY,
      id TEXT
    );
    CREATE TABLE message (
      ROWID INTEGER PRIMARY KEY,
      text TEXT,
      attributedBody BLOB,
      is_from_me INTEGER NOT NULL DEFAULT 0,
      handle_id INTEGER
    );
    """)
}

private func insertMessage(
    _ db: OpaquePointer,
    rowID: Int64,
    text: String?,
    body: Data?,
    fromMe: Int,
    handleID: Int64
) throws {
    let textSQL = text.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" } ?? "NULL"
    let blobSQL = body.map { "X'\(hexString($0))'" } ?? "NULL"
    try execSQL(db, """
    INSERT INTO message (ROWID, text, attributedBody, is_from_me, handle_id)
    VALUES (\(rowID), \(textSQL), \(blobSQL), \(fromMe), \(handleID))
    """)
}

private func attributedBody(_ text: String) throws -> Data {
    try NSKeyedArchiver.archivedData(withRootObject: NSAttributedString(string: text), requiringSecureCoding: true)
}

private func hexString(_ data: Data) -> String {
    data.map { String(format: "%02X", $0) }.joined()
}
