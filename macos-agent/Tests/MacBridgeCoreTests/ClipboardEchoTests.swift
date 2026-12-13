import Foundation
import Testing
@testable import MacBridgeCore

@Test func sameClipboardHashIsForwardedOnceInsideTheWindow() {
    var window = InjectionWindow(ttl: 3)
    let now = Date(timeIntervalSince1970: 1_000)
    #expect(window.seen("abc", now: now) == false)
    window.remember(["abc"], now: now)
    #expect(window.seen("abc", now: now.addingTimeInterval(2.9)) == true)
    #expect(window.seen("abc", now: now.addingTimeInterval(3)) == false)
    #expect(window.seen("other", now: now.addingTimeInterval(1)) == false)
}

@Test func rejoiningDeviceStillReceivesItsOwnClipboard() {
    let copied = Payload(
        type: ProtocolConst.msgTypeClipboard,
        clipboard: ClipboardSync(origin_device_id: "linux-a", mime: "text/plain", sha256: "abc", text: "hello")
    )
    let replay = ClipboardReplay.forDevice(copied, deviceID: "linux-a", localDeviceID: "mac")
    #expect(replay?.clipboard?.origin_device_id == "mac")
    #expect(replay?.clipboard?.text == "hello")

    let other = ClipboardReplay.forDevice(copied, deviceID: "linux-b", localDeviceID: "mac")
    #expect(other?.clipboard?.origin_device_id == "linux-a")
    #expect(ClipboardReplay.forDevice(nil, deviceID: "linux-b", localDeviceID: "mac") == nil)
}
