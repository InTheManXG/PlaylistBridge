import CryptoKit
import Darwin
import Foundation

func sourceKey(_ song: Song) -> String {
    if !song.id.isEmpty { return "id:" + song.id }
    // 保留旧版的 JS trim 规则和无空格 JSON 数组格式，文件重新排序不会失去同步记录。
    let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
        .subtracting(CharacterSet(charactersIn: "\u{0085}"))
    let fields = [song.title, song.artist, song.album].map {
        $0.precomposedStringWithCompatibilityMapping.lowercased().trimmingCharacters(in: trim)
    }
    // 输入固定为三个 String，无无法编码的 JSON 类型。斜杠不能转义，否则多歌手曲目的摘要会变化。
    let bytes = try! JSONSerialization.data(withJSONObject: fields, options: [.withoutEscapingSlashes])
    return "meta:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

struct SyncRecord: Codable {
    var name: String
    var target: String?
    var done: [String: String] = [:]
    var pending: [SyncItem] = []
    var updated: Double?
    var creating: Bool?
}

private struct SyncFile: Codable {
    var version: Int
    var records: [String: SyncRecord]
}

private func validSource(_ id: String) -> Bool {
    id.range(of: #"^(?:[1-9][0-9]*|(?:file|local):[a-f0-9]{24})\z"#, options: .regularExpression) != nil
}

private func validTarget(_ id: String) -> Bool {
    if id.hasPrefix("local.") { return (try? LocalIndex.target(id)) != nil }
    return id.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9._-]*\z"#, options: .regularExpression) != nil
}

private func validPair(_ key: String, _ id: String, local: Bool) -> Bool {
    if local { return !key.isEmpty && LocalIndex.valid(id) }
    return !key.isEmpty && !id.isEmpty && id.utf8.allSatisfy { (48...57).contains($0) }
}

@MainActor final class SyncStore {
    private let file: URL
    private let readDelays: [UInt64]
    private var syncing = Set<String>()
    private(set) var records: [String: SyncRecord] = [:]

    init(folder: URL, readDelays: [UInt64] = [0, 1200, 2500, 5000, 8000]) throws {
        file = folder.appendingPathComponent("playlists.json")
        self.readDelays = readDelays
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let damaged = BridgeError("无法读取同步记录，为避免重复迁移，已保留原文件并停止。")
        do {
            let data = try Data(contentsOf: file)
            let decoded = try JSONDecoder().decode(SyncFile.self, from: data)
            guard decoded.version == 1 else { throw damaged }
            for (id, record) in decoded.records {
                let validBinding = record.target.map(validTarget) ?? (record.creating == true)
                let local = record.target?.hasPrefix("local.") == true
                guard validSource(id), validBinding,
                      record.done.allSatisfy({ validPair($0.key, $0.value, local: local) }),
                      record.pending.allSatisfy({ validPair($0.key, $0.id, local: local) }) else { throw damaged }
            }
            records = decoded.records
        } catch CocoaError.fileReadNoSuchFile {
            // 只有文件确实不存在才视作首次启动。损坏或无权读取不能触发重复建单。
        } catch {
            throw damaged
        }
    }

    private func save(_ id: String, _ record: SyncRecord) throws {
        var snapshot = records
        snapshot[id] = record
        snapshot[id]?.updated = (Date().timeIntervalSince1970 * 1000).rounded(.down)
        let data = try JSONEncoder().encode(SyncFile(version: 1, records: snapshot))
        let temp = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let error = BridgeError("无法保存同步进度，请检查磁盘空间和目录权限。")
        guard FileManager.default.createFile(atPath: temp.path, contents: nil,
                                              attributes: [.posixPermissions: 0o600]) else { throw error }
        // 先把临时文件刷盘，再在同一目录原子替换。失败时内存和磁盘都保留上一次可恢复的状态。
        defer { try? FileManager.default.removeItem(at: temp) }
        let handle = try FileHandle(forWritingTo: temp)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        guard rename(temp.path, file.path) == 0 else { throw error }
        records = snapshot
    }

    private func readBack(_ apple: LibraryAPI, _ target: String, expected: [String]) async throws -> Set<String>? {
        // Apple Music 可能延迟显示刚创建的歌单或刚追加的曲目。此处仅重试读取，不重发写请求。
        var found: Set<String>?
        for delay in readDelays {
            try Task.checkCancellation()
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            do {
                let current = try await apple.read(target)
                found = current
                if current.isSuperset(of: expected) { break }
            } catch {
                try Task.checkCancellation()
            }
        }
        return found
    }

    func sync(id: String, name: String, target: String?, items: [SyncItem], apple: LibraryAPI,
              progress: (Int, Int) -> Void) async throws -> (added: Int, skipped: Int) {
        try Task.checkCancellation()
        // 云端数字编号与本地十六进制编号不能混用，即使后者恰好全是数字。
        let local = apple.localLibrary
        if let target, target.hasPrefix("local.") != local { throw BridgeError("请使用这张歌单原来的写入方式。") }
        guard validSource(id), !items.isEmpty, items.allSatisfy({ validPair($0.key, $0.id, local: local) }) else {
            throw BridgeError("请选择有效的歌单和曲目。")
        }
        guard (records[id]?.target ?? "") == (target ?? "") else {
            throw BridgeError("歌单绑定已变化，请重新匹配。")
        }
        // await 期间主线程仍能响应另一次确认，禁止同一来源并发建单或重复追加。
        guard syncing.insert(id).inserted else { throw BridgeError("这张歌单正在同步，请勿重复提交。") }
        defer { syncing.remove(id) }
        var record = records[id] ?? SyncRecord(name: name)
        if record.target == nil {
            // 先记录创建意图。若服务端成功而客户端断线，下一次预览可以提示用户先检查资料库。
            record.creating = true
            try save(id, record)
            let created = try await apple.create(name)
            guard validTarget(created), created.hasPrefix("local.") == local else { throw BridgeError("未能确认新歌单编号，请先检查 Apple Music。") }
            record.target = created
            record.creating = nil
            try save(id, record)
        }
        guard let destination = record.target,
              let remote = try await readBack(apple, destination, expected: []) else {
            throw BridgeError("无法读取目标歌单，已停止追加。请检查登录账号，稍后重新匹配。")
        }
        for item in record.pending where remote.contains(item.id) { record.done[item.key] = item.id }
        // 远端已有的歌不用追加，历史已写入的歌被用户删除后也不会自动补回。
        let known = remote.union(record.done.values)
        var seen = Set<String>()
        var queue = [String]()
        var byID = [String: [SyncItem]]()
        for item in items where record.done[item.key] == nil && seen.insert(item.key).inserted {
            if known.contains(item.id) {
                record.done[item.key] = item.id
            } else {
                if byID[item.id] == nil { queue.append(item.id) }
                byID[item.id, default: []].append(item)
            }
        }
        record.pending = record.pending.filter { record.done[$0.key] == nil }
        try save(id, record)
        var added = 0
        for start in stride(from: 0, to: queue.count, by: 50) {
            try Task.checkCancellation()
            let ids = Array(queue[start..<min(start + 50, queue.count)])
            let batch = ids.flatMap { byID[$0] ?? [] }
            let keys = Set(batch.map(\.key))
            record.pending.removeAll { keys.contains($0.key) }
            record.pending.append(contentsOf: batch)
            try save(id, record)
            var message = "部分写入尚未核实。"
            do {
                try await apple.append(destination, ids)
            } catch {
                message = error.localizedDescription
            }
            let checked = try await readBack(apple, destination, expected: ids) ?? []
            // 多个来源可能对应同一首 Apple 曲目。全部关联项须等回读成功后才能标为已完成。
            for item in batch where checked.contains(item.id) { record.done[item.key] = item.id }
            record.pending = record.pending.filter { record.done[$0.key] == nil }
            added += ids.filter(checked.contains).count
            try save(id, record)
            progress(added, queue.count)
            if !checked.isSuperset(of: ids) {
                throw BridgeError("\(message) 已核实新增 \(added) 首，已暂停。请先核对目标歌单，再重新匹配。")
            }
        }
        return (added, items.count - added)
    }
}
