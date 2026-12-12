import Darwin
import Foundation

/// 监听数据库所在目录的写入事件。取消时在 `setCancelHandler` 里关闭 `O_EVTONLY` 描述符。
final class DirectoryWriteWatch: @unchecked Sendable {
    private let queue: DispatchQueue
    private let handler: @Sendable () -> Void
    private let debounceNanos: UInt64 = 100_000_000
    private let stateLock = NSLock()
    private var source: DispatchSourceFileSystemObject?
    private var debounceItem: DispatchWorkItem?

    init(queue: DispatchQueue, handler: @escaping @Sendable () -> Void) {
        self.queue = queue
        self.handler = handler
    }

    deinit {
        stop()
    }

    func start(directory: String) {
        stateLock.lock()
        if source != nil {
            stateLock.unlock()
            return
        }
        guard !directory.isEmpty else {
            stateLock.unlock()
            return
        }
        let fd = directory.withCString { Darwin.open($0, O_EVTONLY) }
        guard fd >= 0 else {
            stateLock.unlock()
            return
        }
        let mask: DispatchSource.FileSystemEvent = [.write, .extend, .rename, .delete]
        let opened = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: mask,
            queue: queue
        )
        opened.setEventHandler { [weak self] in
            self?.scheduleDebounced()
        }
        opened.setCancelHandler {
            Darwin.close(fd)
        }
        source = opened
        stateLock.unlock()
        opened.resume()
    }

    func stop() {
        stateLock.lock()
        debounceItem?.cancel()
        debounceItem = nil
        let opened = source
        source = nil
        stateLock.unlock()
        opened?.cancel()
    }

    private func scheduleDebounced() {
        stateLock.lock()
        debounceItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.handler()
        }
        debounceItem = item
        stateLock.unlock()
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(debounceNanos)), execute: item)
    }
}
