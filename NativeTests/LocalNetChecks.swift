import Foundation
import SQLite3

func localNetChecks() throws {
    // 测试只创建独立样本，不打开用户的网易云数据库。
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appending(path: "本地缓存 # " + UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let file = dir.appending(path: "test.sqlite3")
    do {
        _ = try LocalNet.read(url: file)
        preconditionFailure("读取不存在的数据库应失败")
    } catch is BridgeError {}
    precondition(!fm.fileExists(atPath: file.path))

    func populate(_ sql: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(file.path, &db) == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw BridgeError("创建 SQLite 测试样本失败。")
        }
    }

    try populate("""
        CREATE TABLE playlistTrackIds (id TEXT PRIMARY KEY, jsonStr TEXT);
        CREATE TABLE dbTrack (id TEXT PRIMARY KEY, jsonStr TEXT);
        CREATE TABLE historyPlaylists (id TEXT PRIMARY KEY, jsonStr TEXT);
        INSERT INTO dbTrack VALUES
          ('1','{"id":1,"name":"海","album":{"name":"风"},"artists":[{"name":"甲"},{"name":"乙"}],"duration":12000}'),
          ('2','{"id":"2","name":"星","ar":[{"name":"甲"}],"dt":222000}'),
          ('x','{"name":"山"}'),
          ('3','{"id":200,"name":"编号不一致"}'),
          ('4','损坏的曲目缓存');
        INSERT INTO playlistTrackIds VALUES
          ('15','{"id":15,"trackIds":[{"id":2,"v":1},{"id":"1"},{"id":2}]}'),
          ('mix:abc','{"id":"mix:abc","trackIds":["x",3,4,5,null]}'),
          ('99','{"id":99,"name":"自定义名称","trackIds":[1]}'),
          ('100','{"trackIds":[]}');
        INSERT INTO historyPlaylists VALUES
          ('15','{"id":15,"name":"通勤"}'),
          ('mix:abc','{"id":"其他编号","name":"不可使用的名称"}'),
          ('99','{"id":99,"name":"旧名称"}');
        """)

    let initial = try Data(contentsOf: file)
    let lists = try LocalNet.read(url: file)
    precondition(lists.count == 3)
    precondition(lists[0].id == "15" && lists[0].name == "通勤" && lists[0].warnings.isEmpty)
    precondition(lists[0].tracks.map(\.id) == ["2", "1", "2"])
    precondition(lists[0].tracks[1] == Song(id: "1", title: "海", artist: "甲 / 乙", album: "风", durationMs: 12000))
    precondition(lists[1].id.range(of: #"^local:[a-f0-9]{24}$"#, options: .regularExpression) != nil)
    precondition(lists[1].name.hasPrefix("本地歌单") && lists[1].warnings.count == 2)
    precondition(lists[1].total == 5 && lists[1].tracks.map(\.id) == ["x"])
    precondition(lists[2].name == "自定义名称")
    let final = try Data(contentsOf: file)
    let files = try fm.contentsOfDirectory(atPath: dir.path)
    precondition(initial == final && files == [file.lastPathComponent])

    // 某些版本没有歌单历史表。允许读取有曲目索引的歌单，不推断标题。
    try populate("DROP TABLE historyPlaylists;")
    let withoutHistory = try LocalNet.read(url: file)
    precondition(withoutHistory.map(\.id) == lists.map(\.id))
    precondition(withoutHistory[0].name.hasPrefix("本地歌单"))

    let wal = URL(fileURLWithPath: file.path + "-wal")
    try Data([1, 2, 3]).write(to: wal)
    do {
        _ = try LocalNet.read(url: file)
        preconditionFailure("有活动日志时不能静默返回旧数据")
    } catch let error as BridgeError {
        precondition(error.localizedDescription.contains("刷新"))
    }
    let untouched = try Data(contentsOf: wal)
    precondition(untouched == Data([1, 2, 3]) && !fm.fileExists(atPath: file.path + "-shm"))
}
