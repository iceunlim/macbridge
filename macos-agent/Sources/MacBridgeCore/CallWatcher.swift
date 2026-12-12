import Darwin
import Foundation

/// 电话 / FaceTime 通知的 Bundle ID。这些通知只补全来电人，不再当作普通 App 通知转发。
enum CallBundles {
    static let ids = ["com.apple.FaceTime", "com.apple.mobilephone", "com.apple.Phone"]

    static func matches(_ bundleID: String) -> Bool {
        ids.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    static func service(for bundleID: String) -> String {
        bundleID.range(of: "facetime", options: .caseInsensitive) != nil ? "facetime" : "cellular"
    }
}

/// 把 callservicesd 日志行归约成 `ringing | answered | ended | missed`。
/// 同一通话的同一状态只产出一次。日志里的号码若是 `<private>`，用电话通知补全来电人。
public final class CallEventParser: @unchecked Sendable {
    private struct Session {
        var state: String
        var callerName: String?
        var callerHandle: String?
        var service: String
        var openedAt: Date
        var fromNotification: Bool
    }

    private struct PendingCaller {
        var name: String?
        var handle: String?
        var service: String
        var at: Date
    }

    private let lock = NSLock()
    private let now: @Sendable () -> Date
    private var sessions: [String: Session] = [:]
    private var recentIDs: [String] = []
    private var lastEmitted: [String: String] = [:]
    private var aliases: [String: String] = [:]
    private var pending: PendingCaller?
    private var syntheticCounter = 0

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// 解析一行 `log stream --style ndjson` 或纯文本。无法识别或重复状态时返回 nil，不抛错。
    public func processLogLine(_ line: String) -> CallEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }

        let message: String
        let category: String?
        if trimmed.hasPrefix("{") {
            guard let decoded = Self.decodeLogLine(trimmed) else { return nil }
            message = decoded.message
            category = decoded.category
        } else {
            message = trimmed
            category = nil
        }

        lock.lock()
        defer { lock.unlock() }
        return transition(message: message, category: category)
    }

    /// 用来自电话或 FaceTime 通知的标题补全当前通话。
    /// 没有进行中的振铃/接听，且文案不是未接来电时，直接合成一条 ringing，避免 callservicesd 日志格式变化后完全不弹窗。
    public func enrichFromNotification(bundleID: String, title: String?, subtitle: String?, body: String?) -> CallEvent? {
        lock.lock()
        defer { lock.unlock() }
        guard CallBundles.matches(bundleID) else { return nil }

        let parsed = Self.parseNotificationCaller(title: title, subtitle: subtitle, body: body)
        let service = CallBundles.service(for: bundleID)
        guard parsed.name != nil || parsed.handle != nil else { return nil }

        guard let id = enrichmentTargetID(), var session = sessions[id] else {
            if Self.isMissedNotice(title: title, subtitle: subtitle, body: body) {
                return nil
            }
            return startSyntheticRing(name: parsed.name, handle: parsed.handle, service: service)
        }

        var changed = false
        if session.callerName == nil, let name = parsed.name {
            session.callerName = name
            changed = true
        }
        if session.callerHandle == nil, let handle = parsed.handle {
            session.callerHandle = handle
            changed = true
        }
        if service == "facetime", session.service != "facetime" {
            session.service = service
            changed = true
        }
        guard changed else { return nil }
        sessions[id] = session
        return CallEvent(
            call_id: id,
            state: session.state,
            caller_name: session.callerName,
            caller_handle: session.callerHandle,
            service: session.service
        )
    }

    private func transition(message: String, category: String?) -> CallEvent? {
        if let category, Self.ignoredCategories.contains(category.lowercased()) {
            return nil
        }
        let lower = message.lowercased()
        // 徽章计数和 IDS“already connected”会持续刷日志，不能当成通话状态。
        if Self.isNoise(lower) { return nil }
        guard let state = Self.classify(lower) else { return nil }

        // 通知刚合成的 ringing 在 5 秒内若再收到同一通话的振铃日志，并入当前会话，不发第二次 ringing。
        if state == "ringing", let openID = notificationRingID(within: 5) {
            if let rawID = Self.extractCallID(message), rawID != openID {
                aliases[rawID] = openID
            }
            absorbCaller(into: openID, message: message, lower: lower)
            return nil
        }

        let rawID = Self.extractCallID(message)
        let caller = Self.extractCaller(message)
        let callID: String
        if let rawID {
            callID = aliases[rawID] ?? rawID
        } else if state == "ringing" {
            syntheticCounter += 1
            callID = "live-\(syntheticCounter)"
        } else if let open = openSessionID() {
            callID = open
        } else {
            return nil
        }

        if lastEmitted[callID] == state {
            return nil
        }

        var session = sessions[callID] ?? Session(
            state: state,
            callerName: nil,
            callerHandle: nil,
            service: "cellular",
            openedAt: now(),
            fromNotification: false
        )
        if let name = caller.name, session.callerName == nil {
            session.callerName = name
        }
        if let handle = caller.handle, session.callerHandle == nil {
            session.callerHandle = handle
        }
        if lower.contains("facetime") {
            session.service = "facetime"
        }
        if state == "ringing",
           session.callerName == nil,
           session.callerHandle == nil,
           let pending,
           now().timeIntervalSince(pending.at) < 20 {
            session.callerName = pending.name
            session.callerHandle = pending.handle
            if pending.service == "facetime" {
                session.service = "facetime"
            }
            self.pending = nil
        }
        session.state = state
        sessions[callID] = session
        lastEmitted[callID] = state
        touch(callID)
        prune()

        return CallEvent(
            call_id: callID,
            state: state,
            caller_name: session.callerName,
            caller_handle: session.callerHandle,
            service: session.service
        )
    }

    private func enrichmentTargetID() -> String? {
        let open = recentIDs.reversed().filter { id in
            guard let session = sessions[id] else { return false }
            return session.state == "ringing" || session.state == "answered"
        }
        if let needy = open.first(where: { id in
            guard let session = sessions[id] else { return false }
            return session.callerName == nil && session.callerHandle == nil
        }) {
            return needy
        }
        return open.first
    }

    /// 通知合成的振铃会话。随后的 ended/answered 通过 openSessionID 或别名命中同一个 call_id。
    private func startSyntheticRing(name: String?, handle: String?, service: String) -> CallEvent {
        syntheticCounter += 1
        let id = "live-\(syntheticCounter)"
        sessions[id] = Session(
            state: "ringing",
            callerName: name,
            callerHandle: handle,
            service: service,
            openedAt: now(),
            fromNotification: true
        )
        lastEmitted[id] = "ringing"
        pending = nil
        touch(id)
        prune()
        return CallEvent(
            call_id: id,
            state: "ringing",
            caller_name: name,
            caller_handle: handle,
            service: service
        )
    }

    private func notificationRingID(within seconds: TimeInterval) -> String? {
        guard let id = openSessionID(), let session = sessions[id], session.fromNotification else {
            return nil
        }
        if now().timeIntervalSince(session.openedAt) < seconds {
            return id
        }
        return nil
    }

    private func absorbCaller(into id: String, message: String, lower: String) {
        guard var session = sessions[id] else { return }
        let caller = Self.extractCaller(message)
        if session.callerName == nil, let name = caller.name {
            session.callerName = name
        }
        if session.callerHandle == nil, let handle = caller.handle {
            session.callerHandle = handle
        }
        if lower.contains("facetime") {
            session.service = "facetime"
        }
        sessions[id] = session
    }

    private func openSessionID() -> String? {
        recentIDs.reversed().first { id in
            guard let session = sessions[id] else { return false }
            return session.state == "ringing" || session.state == "answered"
        }
    }

    private func touch(_ id: String) {
        recentIDs.removeAll { $0 == id }
        recentIDs.append(id)
    }

    private func prune() {
        while recentIDs.count > 30, let oldest = recentIDs.first {
            if let session = sessions[oldest], session.state == "ringing" || session.state == "answered" {
                break
            }
            recentIDs.removeFirst()
            sessions.removeValue(forKey: oldest)
            lastEmitted.removeValue(forKey: oldest)
            aliases = aliases.filter { $0.value != oldest }
        }
    }

    private static let ignoredCategories: Set<String> = ["badging", "daemoncontroller"]

    private static func decodeLogLine(_ line: String) -> (message: String, category: String?)? {
        guard let data = line.data(using: .utf8) else { return nil }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            return nil
        }
        guard let dict = object as? [String: Any] else { return nil }
        let message = (dict["eventMessage"] as? String) ?? (dict["composedMessage"] as? String) ?? ""
        if message.isEmpty { return nil }
        return (message, dict["category"] as? String)
    }

    private static func isNoise(_ lower: String) -> Bool {
        if lower.contains("badgecounts") || lower.contains("missedfacetime") || lower.contains("missedtelephony") {
            return true
        }
        if lower.contains("found missed calls") || lower.contains("setting badge") {
            return true
        }
        if lower.contains("until connected") || lower.contains("already connected") {
            return true
        }
        return false
    }

    private static func classify(_ lower: String) -> String? {
        if isMissed(lower) { return "missed" }
        if isEnded(lower) { return "ended" }
        if isAnswered(lower) { return "answered" }
        if isRinging(lower) { return "ringing" }
        return nil
    }

    private static func isMissed(_ lower: String) -> Bool {
        if containsPhrase(lower, "declined") || containsPhrase(lower, "unanswered") { return true }
        if hasLabeledStatus(lower, "missed") || hasArrowStatus(lower, "missed") { return true }
        if containsPhrase(lower, "missed call") || containsPhrase(lower, "was missed") { return true }
        return false
    }

    private static func isEnded(_ lower: String) -> Bool {
        if containsPhrase(lower, "disconnected") { return true }
        if containsPhrase(lower, "call ended") || containsPhrase(lower, "ended call") || containsPhrase(lower, "end call") {
            return true
        }
        if lower.contains("endcall") { return true }
        if hasLabeledStatus(lower, "ended") || hasLabeledStatus(lower, "disconnected") { return true }
        if hasArrowStatus(lower, "ended") || hasArrowStatus(lower, "disconnected") { return true }
        return lower == "ended" || lower == "disconnected"
    }

    private static func isAnswered(_ lower: String) -> Bool {
        if containsPhrase(lower, "answered") || lower.contains("hasconnected") { return true }
        if hasLabeledStatus(lower, "connected") || hasLabeledStatus(lower, "active") { return true }
        if hasArrowStatus(lower, "connected") || hasArrowStatus(lower, "active") { return true }
        if containsPhrase(lower, "call connected") || containsPhrase(lower, "now active") || containsPhrase(lower, "call active") {
            return true
        }
        return false
    }

    private static func isRinging(_ lower: String) -> Bool {
        if containsPhrase(lower, "ringing") || containsPhrase(lower, "incoming call") { return true }
        if hasLabeledStatus(lower, "ringing") || hasArrowStatus(lower, "ringing") { return true }
        return false
    }

    private static func extractCallID(_ text: String) -> String? {
        if let token = labeledToken(in: text, labels: ["callUUID", "call_id", "callID", "callId"]),
           !isPrivateToken(token),
           token.count >= 4 {
            return token
        }
        return firstUUID(in: text)
    }

    private static func extractCaller(_ text: String) -> (name: String?, handle: String?) {
        var name = labeledToken(in: text, labels: ["displayName", "callerName"])
        var handle = labeledToken(in: text, labels: ["handle", "callerHandle", "phoneNumber"])
        if let currentName = name, isHandle(currentName), handle == nil {
            handle = currentName
            name = nil
        }
        if let currentHandle = handle, !isHandle(currentHandle), name == nil {
            name = currentHandle
            handle = nil
        }
        if let currentName = name, isGenericCallerText(currentName) {
            name = nil
        }
        return (name, handle)
    }

    private static func parseNotificationCaller(title: String?, subtitle: String?, body: String?) -> (name: String?, handle: String?) {
        var name: String?
        var handle: String?
        for raw in [title, subtitle, body] {
            guard let text = usableCallerText(raw) else { continue }
            if isHandle(text) {
                if handle == nil { handle = text }
            } else if name == nil {
                name = text
            }
        }
        return (name, handle)
    }

    private static func usableCallerText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || isPrivateToken(text) || isGenericCallerText(text) || text.count > 80 {
            return nil
        }
        return text
    }

    private static func isPrivateToken(_ raw: String) -> Bool {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return token.isEmpty || token == "<private>" || token == "private" || token == "(null)" || token == "null" || token == "<redacted>" || token == "redacted"
    }

    private static func isMissedNotice(title: String?, subtitle: String?, body: String?) -> Bool {
        for raw in [title, subtitle, body] {
            guard let raw else { continue }
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if token.isEmpty { continue }
            if token.contains("未接来电") || containsPhrase(token, "missed") {
                return true
            }
        }
        return false
    }

    private static func isGenericCallerText(_ raw: String) -> Bool {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if genericCallerTexts.contains(token) { return true }
        return token.hasPrefix("facetime") && token.count < 24
    }

    private static func isHandle(_ text: String) -> Bool {
        if text.contains("@"), text.contains("."), !text.contains(" ") {
            return true
        }
        let digits = text.filter(\.isNumber).count
        guard digits >= 5 else { return false }
        return text.allSatisfy { ch in
            ch.isNumber || "+-() .".contains(ch)
        }
    }

    private static let genericCallerTexts: Set<String> = [
        "来电", "未接来电", "incoming call", "incoming", "call", "phone",
        "facetime", "facetime audio", "facetime video", "facetime 音频", "facetime 视频",
        "facetime 语音", "蜂窝网络", "cellular", "mobile", "iphone", "电话", "手机",
        "audio", "video", "通话", "未接", "已接听", "拒接", "已挂断", "语音通话", "视频通话",
    ]

    private static func labeledToken(in text: String, labels: [String]) -> String? {
        for label in labels {
            var search = text.startIndex
            while let range = text.range(of: label, options: .caseInsensitive, range: search..<text.endIndex) {
                if boundaryBefore(text, range.lowerBound) {
                    var index = range.upperBound
                    while index < text.endIndex, text[index].isWhitespace {
                        index = text.index(after: index)
                    }
                    if index < text.endIndex, text[index] == "=" || text[index] == ":" {
                        if let value = readValue(in: text, from: text.index(after: index)), !isPrivateToken(value) {
                            return value
                        }
                    }
                }
                search = text.index(after: range.lowerBound)
            }
        }
        return nil
    }

    private static func readValue(in text: String, from index: String.Index) -> String? {
        var index = index
        while index < text.endIndex, text[index].isWhitespace {
            index = text.index(after: index)
        }
        guard index < text.endIndex else { return nil }
        if text[index] == "<" {
            let start = text.index(after: index)
            guard let end = text[start...].firstIndex(of: ">") else { return nil }
            return String(text[start..<end])
        }
        let start = index
        while index < text.endIndex {
            let ch = text[index]
            if ch.isWhitespace || ch == "," || ch == ";" || ch == "}" || ch == "\"" { break }
            index = text.index(after: index)
        }
        guard index > start else { return nil }
        return String(text[start..<index])
    }

    private static func firstUUID(in text: String) -> String? {
        let chars = Array(text)
        guard chars.count >= 36 else { return nil }
        var index = 0
        while index + 36 <= chars.count {
            if let uuid = uuidAt(chars, index) {
                return uuid
            }
            index += 1
        }
        return nil
    }

    private static func uuidAt(_ chars: [Character], _ start: Int) -> String? {
        let groups = [8, 4, 4, 4, 12]
        var index = start
        var out: [Character] = []
        for (group, length) in groups.enumerated() {
            if group > 0 {
                guard index < chars.count, chars[index] == "-" else { return nil }
                out.append("-")
                index += 1
            }
            for _ in 0..<length {
                guard index < chars.count, chars[index].isHexDigit else { return nil }
                out.append(chars[index])
                index += 1
            }
        }
        if index < chars.count, chars[index].isHexDigit || chars[index] == "-" {
            return nil
        }
        return String(out)
    }

    private static func containsPhrase(_ lower: String, _ phrase: String) -> Bool {
        guard !phrase.isEmpty else { return false }
        var search = lower.startIndex
        while search < lower.endIndex, let range = lower.range(of: phrase, range: search..<lower.endIndex) {
            if boundaryBefore(lower, range.lowerBound) && boundaryAfter(lower, range.upperBound) {
                return true
            }
            search = lower.index(after: range.lowerBound)
        }
        return false
    }

    private static func hasLabeledStatus(_ lower: String, _ status: String) -> Bool {
        for key in ["status", "state"] {
            var search = lower.startIndex
            while let range = lower.range(of: key, range: search..<lower.endIndex) {
                if boundaryBefore(lower, range.lowerBound) && boundaryAfter(lower, range.upperBound) {
                    var index = range.upperBound
                    while index < lower.endIndex, lower[index] == " " || lower[index] == ":" || lower[index] == "=" || lower[index] == "\t" {
                        index = lower.index(after: index)
                    }
                    if hasStatusToken(lower, status, at: index) {
                        return true
                    }
                }
                search = lower.index(after: range.lowerBound)
            }
        }
        return false
    }

    private static func hasArrowStatus(_ lower: String, _ status: String) -> Bool {
        if containsPhrase(lower, "to \(status)") { return true }
        for arrow in ["->", "→"] {
            var search = lower.startIndex
            while let range = lower.range(of: arrow, range: search..<lower.endIndex) {
                var index = range.upperBound
                while index < lower.endIndex, lower[index].isWhitespace {
                    index = lower.index(after: index)
                }
                if hasStatusToken(lower, status, at: index) {
                    return true
                }
                search = lower.index(after: range.lowerBound)
            }
        }
        return false
    }

    private static func hasStatusToken(_ lower: String, _ status: String, at index: String.Index) -> Bool {
        guard lower[index...].hasPrefix(status) else { return false }
        let end = lower.index(index, offsetBy: status.count, limitedBy: lower.endIndex) ?? lower.endIndex
        return boundaryAfter(lower, end)
    }

    private static func boundaryBefore(_ text: String, _ index: String.Index) -> Bool {
        guard index > text.startIndex else { return true }
        let ch = text[text.index(before: index)]
        return !ch.isLetter && !ch.isNumber && ch != "_"
    }

    private static func boundaryAfter(_ text: String, _ index: String.Index) -> Bool {
        guard index < text.endIndex else { return true }
        let ch = text[index]
        return !ch.isLetter && !ch.isNumber && ch != "_"
    }
}

/// 跟踪 `/usr/bin/log stream` 里的 callservicesd。子进程异常退出时指数退避重连，`stop` 会关掉管道并回收进程。
public final class CallWatcher: @unchecked Sendable {
    public static let defaultLogArguments = [
        "stream",
        "--style", "ndjson",
        "--info",
        "--predicate", #"process == "callservicesd""#,
    ]

    private let onEvent: @Sendable (CallEvent) -> Void
    private let onHealthChange: (@Sendable (ModuleHealth) -> Void)?
    private let logExecutable: String
    private let logArguments: [String]
    private let parser = CallEventParser()
    private let queue = DispatchQueue(label: "macbridge.callwatcher", qos: .utility)

    private var running = false
    private var stopped = true
    private var generation = 0
    private var backoffSeconds: TimeInterval = 1
    private var process: Process?
    private var stdoutPipe: Pipe?
    private var readerFD: Int32 = -1
    private var lineBuffer = Data()
    private var retryTimer: DispatchSourceTimer?
    private var stabilityTimer: DispatchSourceTimer?
    private var reportedHealth: ModuleHealth?

    public init(
        onEvent: @escaping @Sendable (CallEvent) -> Void,
        onHealthChange: (@Sendable (ModuleHealth) -> Void)? = nil,
        logExecutable: String = "/usr/bin/log",
        logArguments: [String] = CallWatcher.defaultLogArguments
    ) {
        self.onEvent = onEvent
        self.onHealthChange = onHealthChange
        self.logExecutable = logExecutable
        self.logArguments = logArguments
    }

    deinit {
        retryTimer?.cancel()
        stabilityTimer?.cancel()
        if readerFD >= 0 {
            Darwin.close(readerFD)
        }
        if let process, process.isRunning {
            process.terminate()
        }
    }

    public func start() {
        queue.sync {
            guard !running else { return }
            running = true
            stopped = false
            backoffSeconds = 1
            launchOnQueue()
        }
    }

    public func stop() {
        let snapshot: (Process?, Int32) = queue.sync {
            running = false
            stopped = true
            generation &+= 1
            retryTimer?.cancel()
            retryTimer = nil
            stabilityTimer?.cancel()
            stabilityTimer = nil
            lineBuffer.removeAll(keepingCapacity: false)
            let current = process
            let fd = readerFD
            process = nil
            readerFD = -1
            stdoutPipe = nil
            return (current, fd)
        }
        // 先关掉读取端，阻塞中的 read 会立刻返回，避免和子进程回收互相等待。
        if snapshot.1 >= 0 {
            Darwin.close(snapshot.1)
        }
        if let proc = snapshot.0 {
            terminateAndReap(proc)
        }
    }

    /// 把通知模块送来的电话 / FaceTime 文案交给解析器，补全被脱敏的来电人。
    public func ingestCallNotification(bundleID: String, title: String?, subtitle: String?, body: String?) {
        queue.async { [weak self] in
            guard let self else { return }
            guard let event = self.parser.enrichFromNotification(
                bundleID: bundleID,
                title: title,
                subtitle: subtitle,
                body: body
            ) else { return }
            let callback = self.onEvent
            DispatchQueue.global(qos: .utility).async {
                callback(event)
            }
        }
    }

    private func launchOnQueue() {
        guard !stopped else { return }
        generation &+= 1
        let gen = generation
        lineBuffer.removeAll(keepingCapacity: false)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: logExecutable)
        proc.arguments = logArguments
        proc.standardError = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        proc.standardOutput = pipe

        do {
            try proc.run()
        } catch {
            scheduleReconnect(reason: L10n.callLogStartFailed())
            return
        }
        if !proc.isRunning {
            terminateAndReap(proc)
            scheduleReconnect(reason: L10n.callLogExited())
            return
        }

        let fd = Darwin.dup(pipe.fileHandleForReading.fileDescriptor)
        if fd < 0 {
            terminateAndReap(proc)
            scheduleReconnect(reason: L10n.callLogStartFailed())
            return
        }
        process = proc
        stdoutPipe = pipe
        readerFD = fd
        publishHealth(.active)
        armStability(generation: gen)
        startReader(fd: fd, generation: gen)
    }

    /// 在独立线程阻塞读取。`stop` 关闭这份 dup 出来的 fd，即可打断 read，不必等日志进程先退出。
    private func startReader(fd: Int32, generation gen: Int) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let watcher = self else { return }
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = buffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.read(fd, base, raw.count)
                }
                if count <= 0 { break }
                let data = Data(buffer.prefix(count))
                watcher.queue.async {
                    watcher.consume(data, generation: gen)
                }
            }
            watcher.queue.async {
                watcher.handleStreamEnded(generation: gen)
            }
        }
    }

    private func consume(_ data: Data, generation gen: Int) {
        guard !stopped, gen == generation else { return }
        lineBuffer.append(data)
        if lineBuffer.count > 1_048_576 {
            lineBuffer.removeAll(keepingCapacity: false)
            return
        }
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            var chunk = lineBuffer.subdata(in: 0..<newline)
            lineBuffer.removeSubrange(0..<(newline + 1))
            if chunk.last == 0x0D { chunk.removeLast() }
            guard let line = String(data: chunk, encoding: .utf8) else { continue }
            guard let event = parser.processLogLine(line) else { continue }
            let callback = onEvent
            DispatchQueue.global(qos: .utility).async {
                callback(event)
            }
        }
    }

    private func handleStreamEnded(generation gen: Int) {
        guard !stopped, gen == generation else { return }
        let proc = process
        let fd = readerFD
        process = nil
        readerFD = -1
        stdoutPipe = nil
        if fd >= 0 {
            Darwin.close(fd)
        }
        if let proc {
            terminateAndReap(proc)
        }
        guard !stopped, gen == generation else { return }
        scheduleReconnect(reason: L10n.callLogExited())
    }

    private func scheduleReconnect(reason: String) {
        guard !stopped else { return }
        publishHealth(.standby(reason))
        let delay = backoffSeconds
        let doubled = backoffSeconds * 2
        backoffSeconds = doubled > 30 ? 30 : doubled
        retryTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + delay)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.retryTimer = nil
            self.launchOnQueue()
        }
        retryTimer = timer
        timer.resume()
    }

    private func armStability(generation gen: Int) {
        stabilityTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5)
        timer.setEventHandler { [weak self] in
            guard let self, self.generation == gen, !self.stopped else { return }
            self.backoffSeconds = 1
        }
        stabilityTimer = timer
        timer.resume()
    }

    private func publishHealth(_ newValue: ModuleHealth) {
        if reportedHealth == newValue { return }
        reportedHealth = newValue
        onHealthChange?(newValue)
    }

    /// `terminate` 之后必须 `waitUntilExit`，否则子进程会变成僵尸；两秒仍不退则 SIGKILL。
    private func terminateAndReap(_ proc: Process) {
        if proc.isRunning {
            proc.terminate()
        }
        let deadline = Date().addingTimeInterval(2)
        while proc.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
        }
        proc.waitUntilExit()
    }
}
