import CryptoKit
import Foundation

public enum ClipboardFileError: Error, Equatable, Sendable {
    case tooLarge
    case symlinkEscape
    case unsafePath
    case empty
    case hashMismatch
}

/// 纯 Swift ustar/pax。文件摘要不含 tar 时间戳，避免和 Linux archive/tar 的头差异造成回环。
public enum ClipboardFiles {
    public struct Packed: Sendable, Equatable {
        public let tar: Data
        public let names: [String]
        public let sha256: String
    }

    private struct Item {
        var name: String
        var dir: Bool
        var data: Data
    }

    public static func pack(urls: [URL], maxBytes: Int) throws -> Packed {
        var items: [Item] = []
        var names: [String] = []
        var seen = Set<String>()
        var total = 0
        let limit = maxBytes > 0 ? maxBytes : ProtocolConst.maxClipboardBytes
        for url in urls {
            let src = try resolvedTopLevel(url)
            let base = url.lastPathComponent
            guard validTopName(base) else { throw ClipboardFileError.unsafePath }
            guard seen.insert(base).inserted else { throw ClipboardFileError.unsafePath }
            names.append(base)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: src.path, isDirectory: &isDir) else {
                throw ClipboardFileError.unsafePath
            }
            if isDir.boolValue {
                if limit - total < 0 { throw ClipboardFileError.tooLarge }
                let collected = try collectDirectory(src, name: base, budget: limit - total)
                total += collected.reduce(0) { $0 + $1.data.count }
                items.append(contentsOf: collected)
            } else {
                let data = try Data(contentsOf: src)
                if data.count > limit - total { throw ClipboardFileError.tooLarge }
                total += data.count
                items.append(Item(name: base, dir: false, data: data))
            }
        }
        guard !items.isEmpty else { throw ClipboardFileError.empty }
        items.sort { utf8Less($0.name, $1.name) }
        let sum = canonicalHash(items)
        let tar = try writeTar(items)
        return Packed(tar: tar, names: names, sha256: sum)
    }

    /// 解到目录并返回顶层 URL。expectedSHA256 非空时必须等于规范化摘要。
    public static func materialize(tar: Data, maxBytes: Int, expectedSHA256: String = "") throws -> [URL] {
        let root = try cacheRoot()
        let dest = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            let unpacked = try unpack(tar: tar, to: dest, maxBytes: maxBytes)
            if !expectedSHA256.isEmpty, unpacked.sha256 != expectedSHA256 {
                throw ClipboardFileError.hashMismatch
            }
            try prune(root: root, keep: 5, maxAge: 30 * 60)
            return unpacked.topLevel
        } catch {
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
    }

    public static func unpack(tar: Data, to dest: URL, maxBytes: Int) throws -> (topLevel: [URL], sha256: String) {
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let items = try readTar(tar, maxBytes: maxBytes)
        let limit = maxBytes > 0 ? maxBytes : ProtocolConst.maxClipboardBytes
        var total = 0
        for item in items where !item.dir {
            total += item.data.count
            if total > limit { throw ClipboardFileError.tooLarge }
        }
        for item in items {
            let url = try urlForRelative(item.name, under: dest)
            if item.dir {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            } else {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try item.data.write(to: url, options: .atomic)
            }
        }
        let top = try FileManager.default.contentsOfDirectory(at: dest, includingPropertiesForKeys: nil)
            .sorted { utf8Less($0.lastPathComponent, $1.lastPathComponent) }
        return (top, canonicalHash(items))
    }

    public static func prune(root: URL, keep: Int, maxAge: TimeInterval, now: Date = Date()) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return }
        let kids = try fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]
        )
        let dirs = kids.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        let sorted = dirs.sorted { lhs, rhs in
            let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return l > r
        }
        for (index, url) in sorted.enumerated() {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if index >= keep || now.timeIntervalSince(modified) > maxAge {
                try? fm.removeItem(at: url)
            }
        }
    }

    public static func canonicalHash(namesAndBodies: [(name: String, dir: Bool, data: Data)]) -> String {
        canonicalHash(namesAndBodies.map { Item(name: $0.name, dir: $0.dir, data: $0.data) })
    }

    private static func cacheRoot() throws -> URL {
        let base = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = base.appendingPathComponent("MacBridge/clipboard", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func resolvedTopLevel(_ url: URL) throws -> URL {
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
        if values.isSymbolicLink == true {
            let resolved = url.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
                throw ClipboardFileError.symlinkEscape
            }
            return resolved
        }
        return url
    }

    private static func collectDirectory(_ root: URL, name: String, budget: Int) throws -> [Item] {
        var items: [Item] = []
        var total = 0
        try walk(root, name: name, treeRoot: root, budget: budget, total: &total, items: &items)
        return items
    }

    /// contentsOfDirectory 不会跟着符号链接走下去。链接如果指向这棵目录外面，整批拒绝。
    private static func walk(_ dir: URL, name: String, treeRoot: URL, budget: Int, total: inout Int, items: inout [Item]) throws {
        items.append(Item(name: name, dir: true, data: Data()))
        let children = try FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey],
            options: []
        ).sorted { utf8Less($0.lastPathComponent, $1.lastPathComponent) }
        for url in children {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey])
            let itemName = name + "/" + url.lastPathComponent
            if values.isSymbolicLink == true {
                if !isInside(root: treeRoot, candidate: url.resolvingSymlinksInPath()) {
                    throw ClipboardFileError.symlinkEscape
                }
                continue
            }
            if values.isDirectory == true {
                try walk(url, name: itemName, treeRoot: treeRoot, budget: budget, total: &total, items: &items)
                continue
            }
            guard values.isRegularFile == true else { continue }
            let data = try Data(contentsOf: url)
            if budget >= 0, data.count > budget - total { throw ClipboardFileError.tooLarge }
            total += data.count
            items.append(Item(name: itemName, dir: false, data: data))
        }
    }

    private static func isInside(root: URL, candidate: URL) -> Bool {
        let rootPath = root.resolvingSymlinksInPath().path
        let path = candidate.resolvingSymlinksInPath().path
        if path == rootPath { return true }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return path.hasPrefix(prefix)
    }

    private static func validTopName(_ name: String) -> Bool {
        name != "" && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }

    private static func safeRelative(_ name: String) -> String? {
        let trimmed = name.hasSuffix("/") ? String(name.dropLast()) : name
        if trimmed.isEmpty || trimmed.hasPrefix("/") || trimmed.contains("\\") || trimmed.contains("\0") {
            return nil
        }
        var parts: [String] = []
        for part in trimmed.split(separator: "/", omittingEmptySubsequences: false) {
            if part.isEmpty || part == "." || part == ".." { return nil }
            parts.append(String(part))
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: "/")
    }

    private static func urlForRelative(_ name: String, under dest: URL) throws -> URL {
        guard let rel = safeRelative(name) else { throw ClipboardFileError.unsafePath }
        var url = dest
        for part in rel.split(separator: "/") {
            url.append(component: String(part))
        }
        let destPath = dest.standardizedFileURL.path
        let out = url.standardizedFileURL.path
        let prefix = destPath.hasSuffix("/") ? destPath : destPath + "/"
        guard out == destPath || out.hasPrefix(prefix) else { throw ClipboardFileError.unsafePath }
        return url
    }

    private static func utf8Less(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    private static func canonicalHash(_ items: [Item]) -> String {
        let sorted = items.sorted { utf8Less($0.name, $1.name) }
        var hasher = SHA256()
        for item in sorted {
            let name = item.name.hasSuffix("/") ? String(item.name.dropLast()) : item.name
            hasher.update(data: Data(name.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: Data([item.dir ? 1 : 0]))
            if !item.dir {
                hasher.update(data: item.data)
            }
            hasher.update(data: Data([0]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func writeTar(_ items: [Item]) throws -> Data {
        var out = Data()
        for item in items {
            guard safeRelative(item.name) != nil else { throw ClipboardFileError.unsafePath }
            let storedName = item.dir ? item.name + "/" : item.name
            if needsPAX(storedName) {
                let record = paxRecord("path", storedName)
                out.append(header(name: "./PaxHeaders.0/item", size: record.count, type: UInt8(ascii: "x")))
                out.append(record)
                out.append(Data(count: padding(record.count)))
            }
            let headerName = ustarName(storedName)
            let type: UInt8 = item.dir ? UInt8(ascii: "5") : UInt8(ascii: "0")
            out.append(header(name: headerName, size: item.dir ? 0 : item.data.count, type: type))
            if !item.dir {
                out.append(item.data)
                out.append(Data(count: padding(item.data.count)))
            }
        }
        out.append(Data(count: 1024))
        return out
    }

    private static func needsPAX(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        if bytes.contains(where: { $0 >= 128 }) { return true }
        return bytes.count > 100
    }

    private static func ustarName(_ name: String) -> String {
        let ascii = name.utf8.filter { $0 < 128 }
        let text = String(bytes: ascii, encoding: .utf8) ?? "file"
        if text.utf8.count <= 100, !text.isEmpty { return text }
        return "file"
    }

    private static func paxRecord(_ key: String, _ value: String) -> Data {
        let suffix = " \(key)=\(value)\n"
        var n = suffix.utf8.count + 1
        while true {
            let record = "\(n)\(suffix)"
            if record.utf8.count == n { return Data(record.utf8) }
            n = record.utf8.count
        }
    }

    private static func padding(_ count: Int) -> Int {
        let rem = count % 512
        return rem == 0 ? 0 : 512 - rem
    }

    private static func header(name: String, size: Int, type: UInt8) -> Data {
        var bytes = [UInt8](repeating: 0, count: 512)
        let nameBytes = Array(name.utf8.prefix(100))
        for (i, b) in nameBytes.enumerated() { bytes[i] = b }
        writeOctal(type == UInt8(ascii: "5") ? 0o755 : 0o644, into: &bytes, offset: 100, width: 8)
        writeOctal(0, into: &bytes, offset: 108, width: 8)
        writeOctal(0, into: &bytes, offset: 116, width: 8)
        writeOctal(size, into: &bytes, offset: 124, width: 12)
        writeOctal(0, into: &bytes, offset: 136, width: 12)
        bytes[156] = type
        let magic: [UInt8] = Array("ustar".utf8) + [0]
        for (i, b) in magic.enumerated() { bytes[257 + i] = b }
        bytes[263] = UInt8(ascii: "0")
        bytes[264] = UInt8(ascii: "0")
        writeOctal(0, into: &bytes, offset: 329, width: 8)
        writeOctal(0, into: &bytes, offset: 337, width: 8)
        let sum = checksum(bytes)
        let text = String(format: "%06o", sum)
        let sumBytes = Array(text.utf8)
        for i in 0..<6 { bytes[148 + i] = sumBytes[i] }
        bytes[154] = 0
        bytes[155] = 0x20
        return Data(bytes)
    }

    private static func writeOctal(_ value: Int, into bytes: inout [UInt8], offset: Int, width: Int) {
        let digits = width - 1
        let text = String(format: "%0\(digits)o", value)
        let raw = Array(text.utf8.prefix(digits))
        for (i, b) in raw.enumerated() { bytes[offset + i] = b }
    }

    private static func checksum(_ bytes: [UInt8]) -> Int {
        var sum = 0
        for i in 0..<512 {
            if (148..<156).contains(i) {
                sum += 0x20
            } else {
                sum += Int(bytes[i])
            }
        }
        return sum
    }

    private static func readTar(_ data: Data, maxBytes: Int) throws -> [Item] {
        var offset = 0
        var pax: [String: String] = [:]
        var items: [Item] = []
        let raw = [UInt8](data)
        while offset + 512 <= raw.count {
            let block = Array(raw[offset..<(offset + 512)])
            offset += 512
            if block.allSatisfy({ $0 == 0 }) { break }
            guard checksumMatches(block) else { throw ClipboardFileError.unsafePath }
            let type = block[156]
            var name = readString(block, offset: 0, length: 100)
            let prefix = readString(block, offset: 345, length: 155)
            if !prefix.isEmpty {
                name = prefix + "/" + name
            }
            var size = readOctal(block, offset: 124, length: 12)
            if let path = pax["path"] { name = path }
            if let text = pax["size"], let value = Int(text) { size = value }
            pax = [:]
            if type == UInt8(ascii: "x") || type == UInt8(ascii: "g") {
                let body = try take(raw, offset: &offset, size: size)
                if type == UInt8(ascii: "x") {
                    pax = try parsePax(body)
                }
                continue
            }
            if type == UInt8(ascii: "2") || type == UInt8(ascii: "1") {
                throw ClipboardFileError.unsafePath
            }
            guard let rel = safeRelative(name) else { throw ClipboardFileError.unsafePath }
            if type == UInt8(ascii: "5") {
                items.append(Item(name: rel, dir: true, data: Data()))
                _ = try take(raw, offset: &offset, size: size)
                continue
            }
            guard type == UInt8(ascii: "0") || type == 0 else { throw ClipboardFileError.unsafePath }
            if size < 0 || (maxBytes >= 0 && size > maxBytes) { throw ClipboardFileError.tooLarge }
            let file = try take(raw, offset: &offset, size: size)
            if maxBytes >= 0 && items.filter({ !$0.dir }).reduce(0, { $0 + $1.data.count }) + file.count > maxBytes {
                throw ClipboardFileError.tooLarge
            }
            if items.count > 10000 { throw ClipboardFileError.tooLarge }
            items.append(Item(name: rel, dir: false, data: file))
        }
        guard !items.isEmpty else { throw ClipboardFileError.empty }
        return items
    }

    private static func take(_ raw: [UInt8], offset: inout Int, size: Int) throws -> Data {
        guard size >= 0, offset + size <= raw.count else { throw ClipboardFileError.unsafePath }
        let data = Data(raw[offset..<(offset + size)])
        offset += size + padding(size)
        guard offset <= raw.count else { throw ClipboardFileError.unsafePath }
        return data
    }

    private static func parsePax(_ data: Data) throws -> [String: String] {
        let bytes = [UInt8](data)
        var i = 0
        var out: [String: String] = [:]
        while i < bytes.count {
            var j = i
            while j < bytes.count, bytes[j] != 0x20 { j += 1 }
            guard j < bytes.count, let len = Int(String(bytes: bytes[i..<j], encoding: .utf8) ?? ""), len > 0, i + len <= bytes.count else {
                throw ClipboardFileError.unsafePath
            }
            let body = bytes[(j + 1)..<(i + len)]
            if body.last == 0x0a, let eq = body.firstIndex(of: 0x3d) {
                let key = String(bytes: body[body.startIndex..<eq], encoding: .utf8) ?? ""
                let value = String(bytes: body[(eq + 1)..<(body.index(before: body.endIndex))], encoding: .utf8) ?? ""
                if key == "linkpath" { throw ClipboardFileError.unsafePath }
                out[key] = value
            }
            i += len
        }
        return out
    }

    private static func checksumMatches(_ block: [UInt8]) -> Bool {
        let stored = readOctal(block, offset: 148, length: 8)
        return stored == checksum(block)
    }

    private static func readOctal(_ block: [UInt8], offset: Int, length: Int) -> Int {
        let slice = block[offset..<(offset + length)]
        let text = String(bytes: slice.filter { $0 != 0 && $0 != 0x20 }, encoding: .utf8) ?? ""
        return Int(text, radix: 8) ?? 0
    }

    private static func readString(_ block: [UInt8], offset: Int, length: Int) -> String {
        let slice = block[offset..<(offset + length)].prefix { $0 != 0 }
        return String(bytes: slice, encoding: .utf8) ?? ""
    }
}
