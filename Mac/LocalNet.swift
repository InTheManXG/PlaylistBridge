import Foundation
import SQLite3
import CryptoKit

enum LocalNet {
    private typealias Object = [String: Any]
    private static let unavailable = BridgeError("找不到网易云音乐缓存。请先在 Mac 客户端打开歌单，等待曲目加载后再刷新。")
    private static let busy = BridgeError("网易云缓存正在更新。请等待歌单加载完成，按 ⌘Q 退出网易云音乐后再刷新。")
    private static let unreadable = BridgeError("无法读取网易云音乐的缓存结构，请尝试通过分享链接或账号导入。")

    // 不使用常规 WAL 连接，确保浏览歌单时不会在网易云目录创建或改写日志和共享内存。
    // immutable 无法保证读取正在更新的数据，因此前后都检查日志、文件身份和更新时间。
    private struct Snapshot: Equatable {
        let inode: UInt64
        let size: UInt64
        let modified: Date
        init(_ file: URL) throws {
            let manager = FileManager.default
            guard let attrs = try? manager.attributesOfItem(atPath: file.path),
                  let inode = attrs[.systemFileNumber] as? NSNumber, let size = attrs[.size] as? NSNumber,
                  let modified = attrs[.modificationDate] as? Date else { throw unavailable }
            for suffix in ["-wal", "-journal"] {
                let path = file.path + suffix
                if manager.fileExists(atPath: path) {
                    let attr = try? manager.attributesOfItem(atPath: path)
                    guard (attr?[.size] as? NSNumber)?.uint64Value == 0 else { throw busy }
                }
            }
            self.inode = inode.uint64Value
            self.size = size.uint64Value
            self.modified = modified
        }
    }

    private static func string(_ value: Any?) -> String {
        if let text = value as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.stringValue }
        return ""
    }

    private static func sourceID(_ key: String) -> String {
        // 纯数字保留与账号、分享链接相同的绑定。客户端合成的标识不可当作云端编号。
        if key.first != "0", key.utf8.allSatisfy({ (48...57).contains($0) }) { return key }
        let digest = SHA256.hash(data: Data(key.utf8))
        return "local:" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private static func object(_ stmt: OpaquePointer, _ column: Int32, _ expectedID: String) -> Object? {
        guard let raw = sqlite3_column_blob(stmt, column) else { return nil }
        let data = Data(bytes: raw, count: Int(sqlite3_column_bytes(stmt, column)))
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? Object,
              obj["id"] == nil || string(obj["id"]) == expectedID else { return nil }
        return obj
    }

    static func read(url: URL? = nil) throws -> [SourcePlaylist] {
        let file = url ?? URL.applicationSupportDirectory
            .appending(path: "com.netease.163music/Documents/storage/sqlite_storage.sqlite3")
        guard file.isFileURL else { throw unavailable }
        let snapshot = try Snapshot(file)
        var pointer: OpaquePointer?
        let uri = URL(fileURLWithPath: file.path).absoluteString + "?mode=ro&immutable=1"
        let result = sqlite3_open_v2(uri, &pointer, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        defer { sqlite3_close(pointer) }
        guard result == SQLITE_OK, let db = pointer, sqlite3_db_readonly(db, "main") == 1 else { throw unavailable }
        guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { throw busy }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }

        func prepare(_ sql: String) throws -> OpaquePointer {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw unreadable }
            return stmt
        }

        // 只读索引及与其编号相同的歌单标题和曲目详情，不查询账号、请求或登录缓存。
        let indexed = """
            SELECT p.id, p.jsonStr, h.jsonStr FROM playlistTrackIds AS p
            LEFT JOIN historyPlaylists AS h ON h.id = p.id ORDER BY p.rowid
            """
        let lists: OpaquePointer
        if let joined = try? prepare(indexed) {
            lists = joined
        } else {
            lists = try prepare("SELECT id, jsonStr, NULL FROM playlistTrackIds ORDER BY rowid")
        }
        defer { sqlite3_finalize(lists) }
        let lookup = try prepare("SELECT jsonStr FROM dbTrack WHERE id = ?1")
        defer { sqlite3_finalize(lookup) }

        var songs: [String: Song] = [:]
        func find(_ id: String) throws -> Song? {
            if let cached = songs[id] { return cached }
            guard !id.isEmpty, !id.utf8.contains(0) else { return nil }
            // SQLite 复制参数，Swift 的临时 C 字符串只在绑定调用期间有效。
            let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_bind_text(lookup, 1, id, -1, copy) == SQLITE_OK else { throw unreadable }
            defer { sqlite3_reset(lookup) }
            let status = sqlite3_step(lookup)
            if status == SQLITE_DONE { return nil }
            guard status == SQLITE_ROW else { throw unreadable }
            guard let data = object(lookup, 0, id) else { return nil }
            var song = NetSource.song(data)
            guard !song.title.isEmpty else { return nil }
            song.id = id
            songs[id] = song
            return song
        }

        var playlists: [SourcePlaylist] = []
        var skipped = 0
        while true {
            try Task.checkCancellation()
            let status = sqlite3_step(lists)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW, let rawKey = sqlite3_column_text(lists, 0) else { throw unreadable }
            let key = String(cString: rawKey)
            guard !key.isEmpty, let list = object(lists, 1, key),
                  let entries = list["trackIds"] as? [Any] else { skipped += 1; continue }
            if entries.isEmpty { continue }
            let tracks = try entries.compactMap { entry -> Song? in
                let id = string((entry as? Object)?["id"] ?? entry)
                return try find(id)
            }
            guard !tracks.isEmpty else { skipped += 1; continue }
            var warnings: [String] = []
            var name = string(list["name"])
            if name.isEmpty { name = string(object(lists, 2, key)?["name"]) }
            if name.isEmpty {
                name = "本地歌单 \(playlists.count + 1)"
                warnings.append("缓存未提供歌单名称，已用临时名称。请核对歌曲后再导入。")
            }
            let total = max(entries.count, Int(string(list["trackCount"])) ?? 0)
            if tracks.count < total {
                warnings.append("本地仅有 \(tracks.count) / \(total) 首的曲目信息。可先在网易云加载完整歌单后再刷新。")
            }
            playlists.append(SourcePlaylist(id: sourceID(key), name: name, tracks: tracks, total: total, warnings: warnings))
        }
        guard try Snapshot(file) == snapshot else { throw busy }
        if playlists.isEmpty {
            throw BridgeError("没有找到含可用曲目的缓存歌单。请在 Mac 版网易云打开目标歌单，等待歌曲加载后再刷新。")
        }
        if skipped > 0 { playlists[0].warnings.append("有 \(skipped) 张缓存歌单缺少有效曲目信息，未能载入。") }
        return playlists
    }
}
