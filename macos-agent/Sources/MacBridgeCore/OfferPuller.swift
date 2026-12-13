import Foundation

public enum OfferPullError: Error, Equatable {
    case timeout
    case tooLarge
    case hashMismatch
    case sequence
    case failed(String)
}

private final class PullPending {
    let offer: ClipOffer
    var buffer: Data?
    var handle: FileHandle?
    var path: String?
    var next: UInt32 = 0
    var got: Int64 = 0
    var semaphores: [DispatchSemaphore] = []
    var result: Result<Data, Error>?
    var finished = false

    init(offer: ClipOffer) {
        self.offer = offer
    }
}

/// 在调用线程上同步等分片。剪贴板提供方运行在主线程，分片必须从其它队列进入 acceptChunk。
public final class OfferPuller: @unchecked Sendable {
    private let maxBytes: @Sendable () -> Int
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var pending: [String: PullPending] = [:]

    public init(maxBytes: @escaping @Sendable () -> Int, timeout: TimeInterval = 20) {
        self.maxBytes = maxBytes
        self.timeout = timeout
    }

    public func wait(for offer: ClipOffer, sendPull: () -> Void) -> Result<Data, Error> {
        let limit = maxBytes()
        if limit > 0, offer.size > Int64(limit) {
            return .failure(OfferPullError.tooLarge)
        }
        let sem = DispatchSemaphore(value: 0)
        lock.lock()
        let state: PullPending
        let start: Bool
        if let existing = pending[offer.offer_id] {
            state = existing
            if let result = existing.result {
                lock.unlock()
                return result
            }
            existing.semaphores.append(sem)
            start = false
        } else {
            state = PullPending(offer: offer)
            if offer.size > Int64(ProtocolConst.lazyPullThreshold) {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("macbridge-pull-\(UUID().uuidString)")
                FileManager.default.createFile(atPath: url.path, contents: nil)
                state.handle = FileHandle(forWritingAtPath: url.path)
                state.path = url.path
            } else {
                state.buffer = Data()
            }
            state.semaphores.append(sem)
            pending[offer.offer_id] = state
            start = true
        }
        lock.unlock()
        if start {
            sendPull()
        }
        let wait = sem.wait(timeout: .now() + timeout)
        if wait == .timedOut {
            finish(offer.offer_id, state, .failure(OfferPullError.timeout))
        }
        lock.lock()
        let result = state.result ?? .failure(OfferPullError.timeout)
        lock.unlock()
        return result
    }

    /// 网络读回调直接调用。不要再派发到正在 wait 的主线程。
    public func acceptChunk(offerID: String, seq: UInt32, totalSize: Int64, eof: Bool, body: Data) {
        let limit = maxBytes()
        lock.lock()
        let state = pending[offerID]
        lock.unlock()
        guard let state else { return }
        lock.lock()
        defer { lock.unlock() }
        if state.finished { return }
        if seq != state.next {
            finishLocked(offerID, state, .failure(OfferPullError.sequence))
            return
        }
        if limit > 0, (totalSize > Int64(limit) || state.got + Int64(body.count) > Int64(limit)) {
            finishLocked(offerID, state, .failure(OfferPullError.tooLarge))
            return
        }
        if state.offer.size > 0, totalSize != state.offer.size {
            finishLocked(offerID, state, .failure(OfferPullError.failed("size")))
            return
        }
        if totalSize > 0, state.got + Int64(body.count) > totalSize {
            finishLocked(offerID, state, .failure(OfferPullError.tooLarge))
            return
        }
        if let buffer = state.buffer {
            var next = buffer
            next.append(body)
            state.buffer = next
        } else if let handle = state.handle {
            do {
                try handle.write(contentsOf: body)
            } catch {
                finishLocked(offerID, state, .failure(error))
                return
            }
        }
        state.got += Int64(body.count)
        state.next += 1
        guard eof else { return }
        if totalSize > 0, state.got != totalSize {
            finishLocked(offerID, state, .failure(OfferPullError.failed("short")))
            return
        }
        do {
            let data = try snapshot(state)
            try verify(offer: state.offer, data: data, maxBytes: limit)
            finishLocked(offerID, state, .success(data))
        } catch {
            finishLocked(offerID, state, .failure(error))
        }
    }

    public func fail(offerID: String, reason: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let state = pending[offerID] else { return }
        finishLocked(offerID, state, .failure(OfferPullError.failed(reason)))
    }

    private func finish(_ id: String, _ state: PullPending, _ result: Result<Data, Error>) {
        lock.lock()
        finishLocked(id, state, result)
        lock.unlock()
    }

    private func finishLocked(_ id: String, _ state: PullPending, _ result: Result<Data, Error>) {
        if state.finished { return }
        state.finished = true
        state.result = result
        if pending[id] === state {
            pending[id] = nil
        }
        try? state.handle?.close()
        if let path = state.path {
            try? FileManager.default.removeItem(atPath: path)
        }
        for sem in state.semaphores {
            sem.signal()
        }
    }
}

private func snapshot(_ state: PullPending) throws -> Data {
    if let buffer = state.buffer {
        return buffer
    }
    if let path = state.path {
        try state.handle?.close()
        state.handle = nil
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }
    return Data()
}

private func verify(offer: ClipOffer, data: Data, maxBytes: Int) throws {
    if offer.size > 0, Int64(data.count) != offer.size {
        throw OfferPullError.failed("size")
    }
    if offer.kind == ProtocolConst.clipKindFiles || offer.mime == ProtocolConst.mimeClipboardFiles {
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("macbridge-verify-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dest) }
        let unpacked = try ClipboardFiles.unpack(tar: data, to: dest, maxBytes: maxBytes)
        if unpacked.sha256 != offer.sha256 {
            throw OfferPullError.hashMismatch
        }
        return
    }
    if KeyDerivation.sha256Hex(data) != offer.sha256 {
        throw OfferPullError.hashMismatch
    }
}
