import AppKit
import Foundation
import Testing
@testable import MacBridgeCore

@Test func omittedHistoryStaysOffAndOutOfRangeLimitsClamp() throws {
    let omitted = try JSONDecoder().decode(SharedSettings.self, from: Data("{}".utf8))
    #expect(!omitted.history_enabled)
    #expect(omitted.history_max_items == 100)
    #expect(omitted.history_max_mb == 200)

    let sharedJSON = """
    {"history_enabled":true,"history_max_items":2,"history_max_mb":9000}
    """
    let shared = try JSONDecoder().decode(SharedSettings.self, from: Data(sharedJSON.utf8))
    #expect(shared.history_enabled)
    #expect(shared.history_max_items == 10)
    #expect(shared.history_max_mb == 2048)

    let configJSON = """
    {"relay_url":"wss://h.example/ws","pair_id":"p","peer_pub":"k","history_max_items":9,"history_max_mb":19}
    """
    let config = try JSONDecoder().decode(AgentConfig.self, from: Data(configJSON.utf8))
    #expect(!config.history_enabled)
    #expect(config.history_max_items == 10)
    #expect(config.history_max_mb == 20)
}

@Test func dedupesSameKindAndHashAndKeepsThePin() throws {
    let (store, root) = try tempHistory()
    defer { try? FileManager.default.removeItem(at: root) }
    let body = Data("same-body".utf8)
    let sha = KeyDerivation.sha256Hex(body)
    let first = try store.record(
        kind: "files",
        mime: ProtocolConst.mimeClipboardFiles,
        sha256: sha,
        body: body,
        textFallback: nil,
        fileNames: ["a.txt"],
        originDevice: "linux-a",
        maxItems: 100,
        maxMB: 200
    )
    try store.setPinned(id: first, pinned: true)
    let before = try #require(try store.list(query: nil, limit: 10, offset: 0).first).created_at
    let second = try store.record(
        kind: "files",
        mime: ProtocolConst.mimeClipboardFiles,
        sha256: sha,
        body: body,
        textFallback: "plain",
        fileNames: ["b.txt"],
        originDevice: "linux-b",
        maxItems: 100,
        maxMB: 200
    )
    #expect(second == first)
    let again = try store.list(query: nil, limit: 10, offset: 0)
    #expect(again.count == 1)
    #expect(again[0].pinned)
    #expect(again[0].preview == "b.txt")
    #expect(again[0].file_names == ["b.txt"])
    #expect(again[0].created_at > before)
    let loaded = try #require(try store.load(id: first))
    #expect(loaded.1 == body)
    let blobs = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("blobs").path)
    #expect(blobs.count == 1)
}

@Test func dropsOldestUnpinnedWhenCountExceedsLimitAndKeepsPinned() throws {
    let (store, root) = try tempHistory()
    defer { try? FileManager.default.removeItem(at: root) }
    var ids: [String] = []
    for name in ["A", "B", "C", "D", "E"] {
        let body = Data(name.utf8)
        let id = try store.record(
            kind: "text",
            mime: "text/plain",
            sha256: KeyDerivation.sha256Hex(body),
            body: body,
            textFallback: nil,
            fileNames: nil,
            originDevice: "mac",
            maxItems: 100,
            maxMB: 200
        )
        ids.append(id)
    }
    try store.setPinned(id: ids[0], pinned: true)
    let extra = Data("F".utf8)
    let newest = try store.record(
        kind: "text",
        mime: "text/plain",
        sha256: KeyDerivation.sha256Hex(extra),
        body: extra,
        textFallback: nil,
        fileNames: nil,
        originDevice: "mac",
        maxItems: 3,
        maxMB: 200
    )
    let items = try store.list(query: nil, limit: 20, offset: 0)
    #expect(items.map(\.id) == [ids[0], newest, ids[4]])
    #expect(items[0].pinned)
    #expect(!items[1].pinned)
}

@Test func dropsOldestUnpinnedBlobsUntilUnderMegabyteCap() throws {
    let (store, root) = try tempHistory()
    defer { try? FileManager.default.removeItem(at: root) }
    func chunk(_ marker: UInt8) -> Data {
        Data(repeating: marker, count: 400_000)
    }
    let partA = chunk(1)
    let idA = try store.record(
        kind: "text",
        mime: "text/plain",
        sha256: KeyDerivation.sha256Hex(partA),
        body: partA,
        textFallback: nil,
        fileNames: nil,
        originDevice: "mac",
        maxItems: 100,
        maxMB: 20
    )
    try store.setPinned(id: idA, pinned: true)
    let idB = try store.record(
        kind: "text",
        mime: "text/plain",
        sha256: KeyDerivation.sha256Hex(chunk(2)),
        body: chunk(2),
        textFallback: nil,
        fileNames: nil,
        originDevice: "mac",
        maxItems: 100,
        maxMB: 1
    )
    let idC = try store.record(
        kind: "text",
        mime: "text/plain",
        sha256: KeyDerivation.sha256Hex(chunk(3)),
        body: chunk(3),
        textFallback: nil,
        fileNames: nil,
        originDevice: "mac",
        maxItems: 100,
        maxMB: 1
    )
    let partD = chunk(4)
    let idD = try store.record(
        kind: "text",
        mime: "text/plain",
        sha256: KeyDerivation.sha256Hex(partD),
        body: partD,
        textFallback: nil,
        fileNames: nil,
        originDevice: "mac",
        maxItems: 100,
        maxMB: 1
    )
    let items = try store.list(query: nil, limit: 20, offset: 0)
    let ids = Set(items.map(\.id))
    #expect(ids == Set([idA, idD]))
    #expect(!ids.contains(idB))
    #expect(!ids.contains(idC))
    #expect(items.first { $0.id == idA }?.pinned == true)
    let loaded = try #require(try store.load(id: idA))
    #expect(loaded.1 == partA)
    let blobs = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("blobs").path)
    #expect(blobs.count == 2)
}

@Test func makesImageThumbnailAndSkipsItForText() throws {
    let (store, root) = try tempHistory()
    defer { try? FileManager.default.removeItem(at: root) }
    let png = noisyPNG(width: 320, height: 180)
    _ = try store.record(
        kind: "image",
        mime: "image/png",
        sha256: KeyDerivation.sha256Hex(png),
        body: png,
        textFallback: nil,
        fileNames: nil,
        originDevice: "mac",
        maxItems: 10,
        maxMB: 20
    )
    let text = Data("hello\n\nworld\nmore".utf8)
    _ = try store.record(
        kind: "text",
        mime: "text/plain",
        sha256: KeyDerivation.sha256Hex(text),
        body: text,
        textFallback: nil,
        fileNames: nil,
        originDevice: "mac",
        maxItems: 10,
        maxMB: 20
    )
    let long = Data(String(repeating: "x", count: 300).utf8)
    _ = try store.record(
        kind: "text",
        mime: "text/plain",
        sha256: KeyDerivation.sha256Hex(long),
        body: long,
        textFallback: nil,
        fileNames: nil,
        originDevice: "mac",
        maxItems: 10,
        maxMB: 20
    )
    let items = try store.list(query: nil, limit: 10, offset: 0)
    let image = try #require(items.first { $0.kind == "image" })
    let textItem = try #require(items.first { $0.preview == "hello\nworld" })
    let longItem = try #require(items.first { $0.preview.count == 240 })
    #expect(textItem.thumb_b64 == nil)
    #expect(longItem.thumb_b64 == nil)
    #expect(image.preview == "PNG 320×180")
    let thumbB64 = try #require(image.thumb_b64)
    let thumb = try #require(Data(base64Encoded: thumbB64))
    #expect(thumb.count <= 16 * 1024)
    let rep = try #require(NSBitmapImageRep(data: thumb))
    #expect(max(rep.pixelsWide, rep.pixelsHigh) <= 128)
    #expect(rep.pixelsWide > 0)
    #expect(rep.pixelsHigh > 0)
    let loaded = try #require(try store.load(id: image.id))
    #expect(loaded.1 == png)
}

@Test func deleteRemovesOneEntryAndClearRemovesTheRest() throws {
    let (store, root) = try tempHistory()
    defer { try? FileManager.default.removeItem(at: root) }
    let small = Data("tiny".utf8)
    let smallID = try store.record(
        kind: "text",
        mime: "text/plain",
        sha256: KeyDerivation.sha256Hex(small),
        body: small,
        textFallback: nil,
        fileNames: nil,
        originDevice: "mac",
        maxItems: 20,
        maxMB: 20
    )
    let big = Data(repeating: 7, count: 5000)
    let bigID = try store.record(
        kind: "text",
        mime: "text/plain",
        sha256: KeyDerivation.sha256Hex(big),
        body: big,
        textFallback: nil,
        fileNames: nil,
        originDevice: "mac",
        maxItems: 20,
        maxMB: 20
    )
    let blobDir = root.appendingPathComponent("blobs")
    #expect(try FileManager.default.contentsOfDirectory(atPath: blobDir.path).count == 1)
    #expect(try store.load(id: "missing") == nil)
    try store.delete(id: bigID)
    #expect(try store.load(id: bigID) == nil)
    let kept = try #require(try store.load(id: smallID))
    #expect(kept.1 == small)
    #expect(try FileManager.default.contentsOfDirectory(atPath: blobDir.path).isEmpty)
    try store.clearAll()
    #expect(try store.list(query: nil, limit: 10, offset: 0).isEmpty)
    #expect(try store.load(id: smallID) == nil)
}

@Test func filtersByPreviewAndHonorsLimitOffset() throws {
    let (store, root) = try tempHistory()
    defer { try? FileManager.default.removeItem(at: root) }
    for name in ["alpha cat", "beta", "alpha dog"] {
        let body = Data(name.utf8)
        _ = try store.record(
            kind: "text",
            mime: "text/plain",
            sha256: KeyDerivation.sha256Hex(body),
            body: body,
            textFallback: nil,
            fileNames: nil,
            originDevice: "mac",
            maxItems: 20,
            maxMB: 20
        )
    }
    let found = try store.list(query: "ALPHA", limit: 10, offset: 0)
    #expect(found.map(\.preview).sorted() == ["alpha cat", "alpha dog"])
    let page = try store.list(query: nil, limit: 1, offset: 1)
    #expect(page.count == 1)
    #expect(page[0].preview == "beta")
}

@Test func keepsDatabaseAndBlobFilesPrivate() throws {
    let (store, root) = try tempHistory()
    defer { try? FileManager.default.removeItem(at: root) }
    let body = Data(repeating: 3, count: 5000)
    _ = try store.record(
        kind: "text",
        mime: "text/plain",
        sha256: KeyDerivation.sha256Hex(body),
        body: body,
        textFallback: nil,
        fileNames: nil,
        originDevice: "mac",
        maxItems: 10,
        maxMB: 20
    )
    #expect(try permissionBits(root.path) == 0o700)
    #expect(try permissionBits(root.appendingPathComponent("history.sqlite3").path) == 0o600)
    let blobs = root.appendingPathComponent("blobs")
    #expect(try permissionBits(blobs.path) == 0o700)
    let files = try FileManager.default.contentsOfDirectory(at: blobs, includingPropertiesForKeys: nil)
    #expect(files.count == 1)
    #expect(try permissionBits(files[0].path) == 0o600)
}

@Test func recordsDistinctItemsFromSeveralThreads() throws {
    let (store, root) = try tempHistory()
    defer { try? FileManager.default.removeItem(at: root) }
    let group = DispatchGroup()
    let queue = DispatchQueue(label: "macbridge.history.test", attributes: .concurrent)
    for index in 0..<12 {
        group.enter()
        queue.async {
            let body = Data("item-\(index)".utf8)
            _ = try? store.record(
                kind: "text",
                mime: "text/plain",
                sha256: KeyDerivation.sha256Hex(body),
                body: body,
                textFallback: nil,
                fileNames: nil,
                originDevice: "mac",
                maxItems: 100,
                maxMB: 20
            )
            group.leave()
        }
    }
    group.wait()
    let items = try store.list(query: nil, limit: 50, offset: 0)
    #expect(items.count == 12)
}

private func tempHistory() throws -> (ClipboardHistoryStore, URL) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("macbridge-history-\(UUID().uuidString)", isDirectory: true)
    let store = try ClipboardHistoryStore(
        dbURL: root.appendingPathComponent("history.sqlite3"),
        blobsDir: root.appendingPathComponent("blobs", isDirectory: true)
    )
    return (store, root)
}

private func permissionBits(_ path: String) throws -> Int {
    let attrs = try FileManager.default.attributesOfItem(atPath: path)
    let raw = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
    return raw & 0o777
}

private func noisyPNG(width: Int, height: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    if let raw = rep.bitmapData {
        for index in 0..<(width * height * 4) {
            raw[index] = UInt8((index * 17 + 31) % 256)
        }
    }
    return rep.representation(using: .png, properties: [:])!
}
