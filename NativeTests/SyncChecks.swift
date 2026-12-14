import Foundation

// 用数组记录远端实际追加顺序和重复项，不能用 Set 把重复写入的问题隐藏掉。
@MainActor private final class TestLibrary: LibraryAPI {
    var remote = [String]()
    var created = [String]()
    var writes = [[String]]()
    var reads = 0
    var failCreate = false
    var failReads = Set<Int>()
    var staleReads = Set<Int>()
    var acceptedCount: Int?
    var beforeAppend: (() throws -> Void)?

    func create(_ name: String) async throws -> String {
        created.append(name)
        if failCreate { throw BridgeError("创建超时") }
        return "p.test"
    }

    func read(_ id: String) async throws -> Set<String> {
        precondition(id == "p.test")
        reads += 1
        if failReads.contains(reads) { throw BridgeError("无法连接") }
        return staleReads.contains(reads) ? [] : Set(remote)
    }

    func append(_ id: String, _ ids: [String]) async throws {
        precondition(id == "p.test")
        try beforeAppend?()
        writes.append(ids)
        if let acceptedCount {
            remote.append(contentsOf: ids.prefix(acceptedCount))
            throw BridgeError("连接中断")
        }
        remote.append(contentsOf: ids)
    }
}

@MainActor func syncChecks() async throws {
    let manager = FileManager.default
    let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let path = folder.appendingPathComponent("playlists.json")
    defer { try? manager.removeItem(at: folder) }
    let ignore: (Int, Int) -> Void = { _, _ in }
    func selection(_ ids: [String]) -> [SyncItem] { ids.map { SyncItem(key: "id:" + $0, id: $0) } }
    func reopen() throws -> SyncStore { try SyncStore(folder: folder, readDelays: [0, 0, 0]) }

    // 这两个摘要来自旧版 trackKey，覆盖全角、斜杠、换行及中英文混排。
    var song = Song(id: "905", title: "ＡＢＣ", artist: "甲", album: "专辑", durationMs: 1000)
    precondition(sourceKey(song) == "id:905")
    song.id = ""
    precondition(sourceKey(song) == "meta:99519db4b0e24dedef66b63ea34dab02bebf20bffebbcb3bdf02cf14a4a1bcdf")
    song.title = " ＡＢＣ/音\n乐"
    precondition(sourceKey(song) == "meta:bda636a8e626a3bdacc7629ececd8923ce2e29e0f945e361308a50d3dccbe492")

    let apple = TestLibrary()
    let ids = (1...103).map { String(104 - $0) }
    var progress = [Int]()
    var store = try reopen()
    let first = try await store.sync(id: "42", name: "歌单", target: nil, items: selection(ids), apple: apple) {
        precondition($1 == 103)
        progress.append($0)
    }
    precondition(first.added == 103 && first.skipped == 0 && apple.remote == ids)
    precondition(apple.writes.map(\.count) == [50, 50, 3] && progress == [50, 100, 103])
    let attributes = try manager.attributesOfItem(atPath: path.path)
    precondition(attributes[.posixPermissions] as? Int == 0o600)

    // 重启后再次同步。已删歌曲不补回，手动加的歌曲不重加，两个来源命中同一歌曲只写一次。
    apple.remote = ["2", "99", "104"]
    store = try reopen()
    let extra = selection(["1", "2", "104", "105"]) + [SyncItem(key: "other", id: "105")]
    let next = try await store.sync(id: "42", name: "改名", target: "p.test", items: extra,
                                    apple: apple, progress: ignore)
    precondition(next.added == 1 && next.skipped == 4 && apple.created == ["歌单"])
    precondition(apple.remote == ["2", "99", "104", "105"])
    precondition(store.records["42"]?.done["other"] == "105")
    do {
        _ = try await store.sync(id: "42", name: "歌单", target: nil, items: selection(["106"]),
                                 apple: apple, progress: ignore)
        preconditionFailure("绑定变化必须拒绝旧预览")
    } catch let error as BridgeError { precondition(error.localizedDescription.contains("绑定")) }

    // 服务端已接受但网络断开。前两次回读分别出现超时和旧列表，不能重复提交。
    let delayed = TestLibrary()
    delayed.acceptedCount = 2
    delayed.failReads = [2]
    delayed.staleReads = [3]
    delayed.beforeAppend = {
        let pending = try reopen().records["43"]?.pending.map(\.id)
        precondition(pending == ["1", "2"])
    }
    let recovered = try await store.sync(id: "43", name: "断线", target: nil, items: selection(["1", "2"]),
                                         apple: delayed, progress: ignore)
    precondition(recovered.added == 2 && delayed.reads == 4 && delayed.writes.count == 1)
    precondition(store.records["43"]?.pending.isEmpty == true)

    let partial = TestLibrary()
    partial.acceptedCount = 49
    do {
        _ = try await store.sync(id: "44", name: "部分", target: nil, items: selection(ids),
                                 apple: partial, progress: ignore)
        preconditionFailure("部分确认后不能继续提交下一批")
    } catch let error as BridgeError { precondition(error.localizedDescription.contains("新增 49 首")) }
    store = try reopen()
    precondition(store.records["44"]?.pending.map(\.id) == [ids[49]])
    precondition(store.records["44"]?.done.count == 49 && partial.writes.count == 1)
    partial.remote.append(ids[49])
    let retried = try await store.sync(id: "44", name: "部分", target: "p.test", items: selection([ids[49]]),
                                       apple: partial, progress: ignore)
    precondition(retried.skipped == 1 && partial.writes.count == 1 && store.records["44"]?.pending.isEmpty == true)

    let uncertain = TestLibrary()
    uncertain.failCreate = true
    do {
        _ = try await store.sync(id: "45", name: "创建失败", target: nil, items: selection(["1"]),
                                 apple: uncertain, progress: ignore)
        preconditionFailure("创建超时必须保留未知状态")
    } catch let error as BridgeError { precondition(error.localizedDescription.contains("超时")) }
    store = try reopen()
    precondition(store.records["45"]?.creating == true && uncertain.writes.isEmpty)
    uncertain.failCreate = false
    uncertain.failReads = [1, 2, 3]
    do {
        _ = try await store.sync(id: "45", name: "创建重试", target: nil, items: selection(["1"]),
                                 apple: uncertain, progress: ignore)
        preconditionFailure("不能向无法读取的歌单追加")
    } catch let error as BridgeError { precondition(error.localizedDescription.contains("目标歌单")) }
    precondition(store.records["45"]?.target == "p.test" && uncertain.writes.isEmpty)

    let legacy = #"{"version":1,"records":{"file:0123456789abcdef01234567":{"name":"旧歌单","target":"p.test","done":{"id:1":"111"},"pending":[],"updated":1700000000000}}}"#
    try Data(legacy.utf8).write(to: path)
    store = try reopen()
    precondition(store.records["file:0123456789abcdef01234567"]?.done["id:1"] == "111")
    for text in ["{", #"{"version":2,"records":{}}"#, legacy.replacingOccurrences(of: "p.test", with: "")] {
        try Data(text.utf8).write(to: path)
        do {
            _ = try reopen()
            preconditionFailure("损坏或版本不支持的文件不能当作新记录")
        } catch let error as BridgeError { precondition(error.localizedDescription.contains("同步记录")) }
        let preserved = try Data(contentsOf: path)
        precondition(preserved == Data(text.utf8))
    }
}
