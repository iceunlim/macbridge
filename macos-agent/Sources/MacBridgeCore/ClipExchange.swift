import Foundation

/// 持有本机 offer，并在多台 Linux 之间转发 clip_pull / clip_chunk。
/// 分片在网络回调线程处理，不经过主线程。
public final class ClipExchange: @unchecked Sendable {
    public let store: OfferStore
    public let puller: OfferPuller
    private let send: @Sendable (Payload, Data, String?) -> Void
    private let queue = DispatchQueue(label: "macbridge.clip.exchange", qos: .utility)
    private let lock = NSLock()
    private var origins: [String: String] = [:]
    private var offers: [String: ClipOffer] = [:]
    private var waiters: [String: Set<String>] = [:]

    public init(
        directory: URL,
        maxBytes: @escaping @Sendable () -> Int,
        send: @escaping @Sendable (Payload, Data, String?) -> Void
    ) {
        self.store = OfferStore(directory: directory)
        self.puller = OfferPuller(maxBytes: maxBytes)
        self.send = send
    }

    public func rememberRemote(_ offer: ClipOffer, from deviceID: String) {
        lock.lock()
        offers[offer.offer_id] = offer
        if !deviceID.isEmpty {
            origins[offer.offer_id] = deviceID
        }
        lock.unlock()
    }

    public func offer(id: String) -> ClipOffer? {
        lock.lock()
        defer { lock.unlock() }
        return offers[id]
    }

    /// 处理分片、拉取和错误。返回 true 表示调用方不用再把这帧送到主线程。
    public func ingest(payload: Payload, body: Data, from: String) -> Bool {
        switch payload.type {
        case ProtocolConst.msgTypeClipChunk:
            guard let chunk = payload.clip_chunk else { return true }
            puller.acceptChunk(
                offerID: chunk.offer_id,
                seq: chunk.seq,
                totalSize: chunk.total_size,
                eof: chunk.eof,
                body: body
            )
            forward(payload, body: body, offerID: chunk.offer_id, eof: chunk.eof, except: from)
            return true
        case ProtocolConst.msgTypeClipPullErr:
            guard let err = payload.clip_pull_err else { return true }
            puller.fail(offerID: err.offer_id, reason: err.reason)
            forward(payload, body: Data(), offerID: err.offer_id, eof: true, except: from)
            return true
        case ProtocolConst.msgTypeClipPull:
            guard let pull = payload.clip_pull else { return true }
            handlePull(pull, from: from)
            return true
        default:
            return false
        }
    }

    /// 阻塞当前线程直到分片收齐或超时。给 NSPasteboardItemDataProvider 用。
    public func pull(_ offerID: String) -> Result<Data, Error> {
        lock.lock()
        let offer = offers[offerID]
        let origin = origins[offerID]
        lock.unlock()
        guard let offer, let origin, !origin.isEmpty else {
            return .failure(OfferPullError.failed("missing"))
        }
        return puller.wait(for: offer) { [send] in
            send(Payload(
                type: ProtocolConst.msgTypeClipPull,
                clip_pull: ClipPull(offer_id: offerID, requester_device_id: nil)
            ), Data(), origin)
        }
    }

    private func handlePull(_ pull: ClipPull, from: String) {
        if store.contains(pull.offer_id) {
            let requester = from
            queue.async { [store, send] in
                do {
                    try store.stream(id: pull.offer_id) { seq, chunk, eof, total in
                        send(Payload(
                            type: ProtocolConst.msgTypeClipChunk,
                            clip_chunk: ClipChunk(offer_id: pull.offer_id, seq: seq, total_size: total, eof: eof)
                        ), chunk, requester)
                    }
                } catch {
                    send(Payload(
                        type: ProtocolConst.msgTypeClipPullErr,
                        clip_pull_err: ClipPullErr(offer_id: pull.offer_id, reason: "missing")
                    ), Data(), requester)
                }
            }
            return
        }
        lock.lock()
        let origin = origins[pull.offer_id]
        var first = false
        if let origin, origin != from {
            var set = waiters[pull.offer_id] ?? []
            first = set.isEmpty
            set.insert(from)
            waiters[pull.offer_id] = set
        }
        lock.unlock()
        if let origin, origin != from {
            if first {
                send(Payload(
                    type: ProtocolConst.msgTypeClipPull,
                    clip_pull: ClipPull(offer_id: pull.offer_id, requester_device_id: from)
                ), Data(), origin)
            }
            return
        }
        if !from.isEmpty {
            send(Payload(
                type: ProtocolConst.msgTypeClipPullErr,
                clip_pull_err: ClipPullErr(offer_id: pull.offer_id, reason: "missing")
            ), Data(), from)
        }
    }

    private func forward(_ payload: Payload, body: Data, offerID: String, eof: Bool, except: String) {
        lock.lock()
        let targets = waiters[offerID] ?? []
        if eof {
            waiters[offerID] = nil
        }
        lock.unlock()
        for target in targets where target != except {
            send(payload, body, target)
        }
    }
}
