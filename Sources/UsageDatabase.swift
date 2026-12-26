import Darwin
import Foundation
import SQLite3

/// 与扫描缓存共用，mtime 和 ctime 保留纳秒，以识别原位改写与同路径换库。
struct UsageFileFingerprint: Codable, Equatable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let modifiedSeconds, modifiedNanoseconds, changedSeconds, changedNanoseconds: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
    }
}

enum UsageDatabase {
    /// 未写完的请求可能没有数值。只允许 NULL 沿用原来的零值约定，避免 SQLite 把损坏的
    /// 文本静默转成 0，并在 Hermes 下次读取时将已有用量重新算作增量。
    static func tokenCount(_ statement: OpaquePointer?, _ column: Int32) -> Double? {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_NULL: return 0
        case SQLITE_INTEGER, SQLITE_FLOAT:
            let value = sqlite3_column_double(statement, column)
            return value >= 0 && value <= Double(Int64.max) ? value : nil
        default: return nil
        }
    }

    /// 只返回通过检查的结果。调用方在返回后再提交快照，读取闭包不修改已保存的用量。
    static func read<Value>(at path: String, timeout: Int32 = 0,
                            _ query: (OpaquePointer) -> Value?) -> Value? {
        var handle: OpaquePointer?
        defer { if let handle { sqlite3_close(handle) } }
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let db = handle else { return nil }
        sqlite3_busy_timeout(db, timeout)
        // macOS 系统 SQLite 可成功打开已关闭的 WAL 库，直到首次访问页时才因缺少辅助文件报 14。
        let rc = sqlite3_exec(db, "PRAGMA schema_version", nil, nil, nil)
        if rc == SQLITE_OK { return query(db) }
        guard rc == SQLITE_CANTOPEN else { return nil }
        sqlite3_close(db)
        handle = nil
        return readClosedWAL(at: path, query)
    }

    /// immutable 会绕过 SQLite 锁和 WAL。仅在主库是 WAL 格式且没有任何日志时使用，
    /// 若读后检测到辅助文件、路径重定向或主库变更，丢弃本轮结果。
    static func readClosedWAL<Value>(at original: String, _ query: (OpaquePointer) -> Value?) -> Value? {
        let path = TokenAggregator.realPath(original)
        guard let before = standaloneFile(at: path), hasWALHeader(at: path) else { return nil }
        let uri = URL(fileURLWithPath: path).absoluteString + "?mode=ro&immutable=1"
        var handle: OpaquePointer?
        defer { if let handle { sqlite3_close(handle) } }
        guard sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let db = handle, let result = query(db),
              TokenAggregator.realPath(original) == path, standaloneFile(at: path) == before else { return nil }
        return result
    }

    private static func standaloneFile(at path: String) -> UsageFileFingerprint? {
        var info = stat()
        for suffix in ["-wal", "-shm", "-journal"] {
            guard lstat(path + suffix, &info) == -1, errno == ENOENT else { return nil }
        }
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1 else { return nil }
        return UsageFileFingerprint(info)
    }

    private static func hasWALHeader(at path: String) -> Bool {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var header = [UInt8](repeating: 0, count: 20)
        // SQLite 文件头偏移 18、19 分别为写入和读取格式，2 表示 WAL。
        return Darwin.read(fd, &header, 20) == 20 && header.starts(with: "SQLite format 3\0".utf8)
            && header[18] == 2 && header[19] == 2
    }
}
