import Foundation

/// 监听专注断言文件。只在静音布尔值变化时回调，文件被反复保存但模式没变时不回调。
public final class FocusWatcher: @unchecked Sendable {
    private let path: String
    private let pollInterval: TimeInterval
    private let onChange: @Sendable (Bool) -> Void
    private let queue = DispatchQueue(label: "macbridge.focus", qos: .utility)
    private var directoryWatch: DirectoryWriteWatch?
    private var timer: DispatchSourceTimer?
    private var silenced: Bool?
    private var started = false

    public init(
        path: String = FocusWatcher.defaultAssertionsPath(),
        pollInterval: TimeInterval = 15,
        onChange: @escaping @Sendable (Bool) -> Void
    ) {
        self.path = path
        self.pollInterval = max(0.05, pollInterval)
        self.onChange = onChange
    }

    public static func defaultAssertionsPath() -> String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/DoNotDisturb/DB/Assertions.json")
            .path
    }

    /// 最近一次成功解析的静音值。还没读到有效文件时为 nil。
    public func current() -> Bool? {
        queue.sync { silenced }
    }

    public func start() {
        queue.sync {
            guard !started else { return }
            started = true
            let watch = DirectoryWriteWatch(queue: queue) { [weak self] in
                self?.poll()
            }
            directoryWatch = watch
            watch.start(directory: (path as NSString).deletingLastPathComponent)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval)
            timer.setEventHandler { [weak self] in
                self?.poll()
            }
            self.timer = timer
            timer.resume()
            poll()
        }
    }

    public func stop() {
        queue.sync {
            started = false
            directoryWatch?.stop()
            directoryWatch = nil
            timer?.cancel()
            timer = nil
        }
    }

    private func poll() {
        guard started else { return }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let value = FocusSilence.silenced(from: data) else {
            return
        }
        guard value != silenced else { return }
        silenced = value
        onChange(value)
    }
}
