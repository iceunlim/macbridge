import Darwin
import Foundation

/// Swift 里 `stat` 同时是结构体名，直接调用会解析成无参初始化。这里绑定 C 函数。
@_silgen_name("stat")
private func systemStat(_ path: UnsafePointer<CChar>, _ buf: UnsafeMutablePointer<stat>) -> Int32

/// 区分「路径不存在」和「TCC 拒绝查询」。
/// 无完全磁盘访问时，`stat` 可能返回 `EPERM`/`EACCES`，`FileManager.fileExists` 会把这种情况误报成文件不存在。
enum DatabasePathProbe {
    enum Status: Equatable, Sendable {
        case present
        case missing
        case unauthorized
    }

    static func status(of path: String) -> Status {
        if path.isEmpty {
            return .missing
        }
        var info = stat()
        let rc = path.withCString { systemStat($0, &info) }
        if rc == 0 {
            return .present
        }
        let err = errno
        if err == EPERM || err == EACCES {
            return .unauthorized
        }
        if err != ENOENT {
            return .unauthorized
        }
        let parent = (path as NSString).deletingLastPathComponent
        if parent.isEmpty || parent == path {
            return .missing
        }
        if parentAccessDenied(parent) {
            return .unauthorized
        }
        return .missing
    }

    /// 文件本身返回 ENOENT 时，再看父目录是否因为权限不可检索。
    private static func parentAccessDenied(_ parent: String) -> Bool {
        var info = stat()
        let rc = parent.withCString { systemStat($0, &info) }
        if rc != 0 {
            let err = errno
            return err == EPERM || err == EACCES
        }
        let accessRC = parent.withCString { Darwin.access($0, R_OK | X_OK) }
        if accessRC != 0 {
            let err = errno
            return err == EPERM || err == EACCES
        }
        return false
    }
}
