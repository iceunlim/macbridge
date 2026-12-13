import Foundation
import Testing
@testable import MacBridgeCore

@Test func focusAssertionsMapSleepAndDoNotDisturbOnly() throws {
    #expect(FocusSilence.silenced(from: assertionJSON([FocusSilence.sleepMode])) == true)
    #expect(FocusSilence.silenced(from: assertionJSON([FocusSilence.doNotDisturbMode])) == true)
    #expect(FocusSilence.silenced(from: assertionJSON(["com.apple.focus.work"])) == false)
    #expect(FocusSilence.silenced(from: assertionJSON([])) == false)
    #expect(FocusSilence.silenced(from: Data("not-json".utf8)) == nil)
    #expect(FocusSilence.silenced(from: Data("{}".utf8)) == nil)
}

@Test func unicastFocusReplayDoesNotSuppressTheFollowingBroadcast() {
    let unicast = FocusPublish.plan(force: true, unicast: true, lastSent: false, value: true)
    #expect(unicast.send)
    #expect(unicast.lastSent == false)

    let broadcast = FocusPublish.plan(force: false, unicast: false, lastSent: unicast.lastSent, value: true)
    #expect(broadcast.send)
    #expect(broadcast.lastSent == true)

    let repeatBroadcast = FocusPublish.plan(force: false, unicast: false, lastSent: broadcast.lastSent, value: true)
    #expect(!repeatBroadcast.send)
    #expect(repeatBroadcast.lastSent == true)
}

@Test func focusWatcherEmitsOnlyWhenSilenceChanges() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("macbridge-focus-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent("Assertions.json")
    try assertionJSON([]).write(to: file)
    defer { try? FileManager.default.removeItem(at: directory) }

    let box = FocusBox()
    let watcher = FocusWatcher(path: file.path, pollInterval: 0.05) { box.add($0) }
    defer { watcher.stop() }
    watcher.start()
    #expect(await focusWait { box.snapshot() == [false] })

    try assertionJSON([FocusSilence.sleepMode]).write(to: file)
    #expect(await focusWait { box.snapshot() == [false, true] })

    try assertionJSON([FocusSilence.sleepMode]).write(to: file)
    try await Task.sleep(for: .milliseconds(200))
    #expect(box.snapshot() == [false, true])

    try assertionJSON(["com.apple.focus.work"]).write(to: file)
    #expect(await focusWait { box.snapshot() == [false, true, false] })
}

private func focusWait(_ condition: @Sendable () -> Bool) async -> Bool {
    for _ in 0..<60 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return condition()
}

private func assertionJSON(_ modes: [String]) -> Data {
    let records: [[String: Any]] = modes.map { mode in
        ["assertionDetails": ["assertionDetailsModeIdentifier": mode]]
    }
    let root: [String: Any] = ["data": [["storeAssertionRecords": records]]]
    return try! JSONSerialization.data(withJSONObject: root)
}

private final class FocusBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []

    func add(_ value: Bool) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    func snapshot() -> [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}
