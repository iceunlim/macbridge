import Foundation

public enum OfferStoreError: Error, Equatable {
    case missing
}

private final class StoredOffer {
    let id: String
    let expires: Date
    let size: Int64
    var memory: Data?
    var path: String?
    var readers = 0
    var dead = false

    init(id: String, expires: Date, size: Int64, memory: Data?, path: String?) {
        self.id = id
        self.expires = expires
        self.size = size
        self.memory = memory
        self.path = path
    }
}

/// 最近 3 条本机发出的懒拉取正文，5 分钟后失效。大于 256 KiB 的内容写到磁盘。
public final class OfferStore: @unchecked Sendable {
    private let directory: URL
    private let now: @Sendable () -> Date
    private let ttl: TimeInterval
    private let keep: Int
    private let lock = NSLock()
    private var items: [StoredOffer] = []

    public init(
        directory: URL,
        now: @escaping @Sendable () -> Date = { Date() },
        ttl: TimeInterval = 5 * 60,
        keep: Int = 3
    ) {
        self.directory = directory
        self.now = now
        self.ttl = ttl
        self.keep = keep
    }

    public func put(offer: ClipOffer, body: Data) throws {
        let expires = offer.expires_at > 0 ? Date(timeIntervalSince1970: TimeInterval(offer.expires_at)) : now().addingTimeInterval(ttl)
        let item = StoredOffer(id: offer.offer_id, expires: expires, size: Int64(body.count), memory: nil, path: nil)
        if body.count > ProtocolConst.lazyPullThreshold {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(UUID().uuidString)
            try body.write(to: url, options: .atomic)
            item.path = url.path
        } else {
            item.memory = body
        }
        lock.lock()
        defer { lock.unlock() }
        drop(id: offer.offer_id)
        prune()
        items.append(item)
        while items.count > keep {
            kill(items.removeFirst())
        }
    }

    public func contains(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        prune()
        return items.contains { $0.id == id && !$0.dead }
    }

    public func stream(id: String, emit: (UInt32, Data, Bool, Int64) throws -> Void) throws {
        lock.lock()
        prune()
        guard let item = items.first(where: { $0.id == id && !$0.dead }) else {
            lock.unlock()
            throw OfferStoreError.missing
        }
        item.readers += 1
        let memory = item.memory
        let path = item.path
        let total = item.size
        lock.unlock()
        defer {
            lock.lock()
            item.readers -= 1
            if item.dead, item.readers == 0 {
                removeFile(item)
            }
            lock.unlock()
        }
        if let memory {
            try emitChunks(memory, total: total, emit: emit)
            return
        }
        guard let path, let handle = FileHandle(forReadingAtPath: path) else {
            throw OfferStoreError.missing
        }
        defer { try? handle.close() }
        try emitHandle(handle, total: total, emit: emit)
    }

    private func drop(id: String) {
        items.removeAll { item in
            if item.id == id {
                kill(item)
                return true
            }
            return false
        }
    }

    private func prune() {
        let current = now()
        items.removeAll { item in
            if item.expires <= current {
                kill(item)
                return true
            }
            return false
        }
    }

    private func kill(_ item: StoredOffer) {
        item.dead = true
        if item.readers == 0 {
            removeFile(item)
        }
    }

    private func removeFile(_ item: StoredOffer) {
        if let path = item.path {
            try? FileManager.default.removeItem(atPath: path)
            item.path = nil
        }
        item.memory = nil
    }
}

private func emitChunks(_ data: Data, total: Int64, emit: (UInt32, Data, Bool, Int64) throws -> Void) throws {
    if data.isEmpty {
        try emit(0, Data(), true, total)
        return
    }
    var offset = 0
    var seq: UInt32 = 0
    while offset < data.count {
        let end = min(offset + ProtocolConst.clipChunkSize, data.count)
        let chunk = data.subdata(in: offset..<end)
        offset = end
        try emit(seq, chunk, offset == data.count, total)
        seq += 1
    }
}

private func emitHandle(_ handle: FileHandle, total: Int64, emit: (UInt32, Data, Bool, Int64) throws -> Void) throws {
    var seq: UInt32 = 0
    var pending: Data?
    while true {
        let chunk = try handle.read(upToCount: ProtocolConst.clipChunkSize) ?? Data()
        if !chunk.isEmpty {
            if let pending {
                try emit(seq, pending, false, total)
                seq += 1
            }
            pending = chunk
            if chunk.count < ProtocolConst.clipChunkSize {
                try emit(seq, chunk, true, total)
                return
            }
            continue
        }
        if let pending {
            try emit(seq, pending, true, total)
        } else {
            try emit(seq, Data(), true, total)
        }
        return
    }
}
