import Foundation
import iTunesLibrary
import OSAKit

// 歌名和歌手只有检索意义。写入时只认资料库、来源歌单、曲目和目标歌单的 persistent ID。
struct LocalIndex {
    private(set) var library: String
    var playlists: Set<String>
    private var songs = [Song]()
    private var source = [String: String]()
    private var titles = [String: [Int]]()
    private var searchable = [String]()
    var count: Int { songs.count }

    init(library: String, playlists: Set<String>) {
        self.library = library
        self.playlists = playlists
    }

    static func valid(_ id: String) -> Bool {
        id.utf8.count == 16 && id != "0000000000000000" &&
            id.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) }
    }

    static func target(_ id: String) throws -> String {
        let key = String(id.dropFirst(6))
        guard id.hasPrefix("local."), valid(key) else { throw BridgeError("本机歌单编号无效，请重新匹配。") }
        return key
    }

    private static func normalize(_ text: String) -> String {
        let value = text.precomposedStringWithCompatibilityMapping.lowercased()
        let converted = value.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false)
        return (converted ?? value).filter { !$0.isPunctuation && !$0.isWhitespace }
    }

    private static func titleKey(_ title: String) -> String {
        // 只在召回时合并版本，自动勾选仍由 Matcher 根据完整标题、歌手和时长决定。
        let base = title.replacingOccurrences(of: #"\s*(?:[(（\[【]|\s[-–—]\s|\s(?:feat(?:uring)?|ft)\.?\s).*$"#,
                                             with: "", options: [.regularExpression, .caseInsensitive])
        return normalize(base.isEmpty ? title : base)
    }

    mutating func add(_ song: Song, from list: String) {
        guard Self.valid(song.id), source[song.id] == nil, !song.title.isEmpty else { return }
        source[song.id] = list
        titles[Self.titleKey(song.title), default: []].append(songs.count)
        searchable.append(Self.normalize([song.title, song.artist, song.album].joined(separator: " ")))
        songs.append(song)
    }

    func candidates(_ song: Song) -> [Song] {
        (titles[Self.titleKey(song.title)] ?? []).map { songs[$0] }
    }

    func search(_ term: String) -> [Song] {
        let words = term.split(whereSeparator: \.isWhitespace).map { Self.normalize(String($0)) }.filter { !$0.isEmpty }
        guard !words.isEmpty else { return [] }
        return searchable.indices.lazy.filter { i in words.allSatisfy(self.searchable[i].contains) }
            .prefix(60).map { songs[$0] }
    }

    // iTunesLibrary 的“音乐”歌单不一定等同于脚本的 library playlist 1。
    // 只有在脚本侧逐一确认相同的曲目编号后才允许绑定写入资料库。
    mutating func bind(_ actual: String, sources: [String: String]) throws {
        guard Self.valid(actual), library.isEmpty || library == actual else { throw MusicCommands.failure(-27001) }
        library = actual
        for (id, list) in sources {
            guard source[id] != nil, Self.valid(list) else { throw MusicCommands.failure(-27004) }
            source[id] = list
        }
    }

    func selection(_ ids: [String]) throws -> [String] {
        var seen = Set<String>()
        return try ids.filter { seen.insert($0).inserted }.map { id in
            guard let list = source[id], Self.valid(list) else { throw BridgeError("所选歌曲不在本机资料库中，请重新读取。") }
            return list + id
        }
    }
}

// 固定脚本只声明处理函数。歌单名、编号全部作为 Apple Event 参数传递，不能改变脚本内容。
enum MusicCommands {
    static let source = """
    on librarykey()
        with timeout of 15 seconds
            tell application id "com.apple.Music" to return persistent ID of library playlist 1
        end timeout
    end librarykey

    on verifylibrary(libKey)
        if my librarykey() is not libKey then error number -27001
    end verifylibrary

    on playlistkeys(libKey)
        my verifylibrary(libKey)
        tell application id "com.apple.Music" to return persistent ID of (every user playlist whose special kind is not folder)
    end playlistkeys

    on sourcelist(libKey, listKey)
        tell application id "com.apple.Music"
            if listKey is libKey then return library playlist 1
            return (get first user playlist whose persistent ID is listKey)
        end tell
    end sourcelist

    on trackkeys(libKey, listKey)
        my verifylibrary(libKey)
        set originList to my sourcelist(libKey, listKey)
        tell application id "com.apple.Music" to return persistent ID of every track of originList
    end trackkeys

    on columnsfor(libKey, listKey)
        my verifylibrary(libKey)
        set originList to my sourcelist(libKey, listKey)
        with timeout of 120 seconds
            tell application id "com.apple.Music"
                tell originList
                    set idsBefore to persistent ID of every track
                    set trackTitles to name of every track
                    set trackArtists to artist of every track
                    set trackAlbums to album of every track
                    set trackSeconds to duration of every track
                    set trackKinds to media kind of every track
                    if idsBefore is not equal to (persistent ID of every track) then error number -27002
                end tell
            end tell
        end timeout
        return {idsBefore, trackTitles, trackArtists, trackAlbums, trackSeconds, trackKinds}
    end columnsfor

    on createplain(libKey, newTitle)
        my verifylibrary(libKey)
        tell application id "com.apple.Music"
            set newList to (make new user playlist with properties {name:newTitle})
            return persistent ID of newList
        end tell
    end createplain

    on writablelist(libKey, destKey)
        my verifylibrary(libKey)
        tell application id "com.apple.Music"
            set destList to (get first user playlist whose persistent ID is destKey)
            if (persistent ID of destList) is not destKey then error number -27003
            if (smart of destList) or ((special kind of destList) is not none) then error number -27003
            return destList
        end tell
    end writablelist

    on readkeys(libKey, destKey)
        set destList to my writablelist(libKey, destKey)
        tell application id "com.apple.Music" to return persistent ID of every track of destList
    end readkeys

    on addselected(libKey, destKey, requests)
        set destList to my writablelist(libKey, destKey)
        set picked to {}
        with timeout of 120 seconds
            tell application id "com.apple.Music"
                set existingKeys to persistent ID of every track of destList
                repeat with pairText in requests
                    set listKey to text 1 thru 16 of pairText
                    set songKey to text 17 thru 32 of pairText
                    if existingKeys does not contain songKey then
                        set originList to my sourcelist(libKey, listKey)
                        set sourceItem to (get first track of originList whose persistent ID is songKey)
                        if (persistent ID of sourceItem) is not songKey then error number -27004
                        set end of picked to sourceItem
                    end if
                end repeat
                repeat with pickedItem in picked
                    duplicate (contents of pickedItem) to destList
                end repeat
            end tell
        end timeout
        return count of picked
    end addselected
    """

    static func failure(_ number: Int?) -> BridgeError {
        switch number {
        case -1743, -1744: return BridgeError("请在“系统设置 → 隐私与安全性 → 自动化”中允许歌单桥控制“音乐”。")
        case -27001: return BridgeError("当前音乐资料库已变化，请重新读取并匹配。")
        case -27002: return BridgeError("读取时曲目发生变化，请稍后重新读取。")
        case -27003: return BridgeError("目标不是可写入的普通歌单，请核对本机歌单。")
        case -1728, -27004: return BridgeError("没有找到对应的本机歌单或曲目，请重新读取资料库。")
        case -1712: return BridgeError("“音乐”响应超时，请先核对目标歌单再重试。")
        default: return BridgeError("未能完成本机音乐操作，请检查“音乐”App 和自动化权限。")
        }
    }

    static func keys(_ result: NSAppleEventDescriptor) throws -> [String] {
        guard result.descriptorType == typeAEList else { throw failure(nil) }
        return try (0..<result.numberOfItems).map { n in
            guard let key = result.atIndex(n + 1)?.stringValue?.uppercased(), LocalIndex.valid(key) else {
                throw failure(nil)
            }
            return key
        }
    }

    static func parse(_ data: NSAppleEventDescriptor, list: String, index: inout LocalIndex) throws {
        guard data.numberOfItems == 6 else { throw failure(nil) }
        let columns = (1...6).compactMap { data.atIndex($0) }
        guard columns.count == 6, columns.allSatisfy({
            $0.descriptorType == typeAEList && $0.numberOfItems == columns[0].numberOfItems
        }) else { throw failure(-27002) }
        for n in 0..<columns[0].numberOfItems {
            let row = n + 1
            // Music.sdef 的 kMdS（歌曲）和 kUnk（未知，如导入的音频文件）。不把 MV 当作音轨。
            let kind = columns[5].atIndex(row)?.enumCodeValue
            guard kind == 0x6B4D6453 || kind == 0x6B556E6B else { continue }
            let seconds = columns[4].atIndex(row)?.doubleValue ?? 0
            let length = seconds.isFinite && seconds > 0 && seconds < 1e9 ? Int((seconds * 1000).rounded()) : 0
            let song = Song(id: columns[0].atIndex(row)?.stringValue?.uppercased() ?? "",
                            title: columns[1].atIndex(row)?.stringValue ?? "",
                            artist: columns[2].atIndex(row)?.stringValue ?? "",
                            album: columns[3].atIndex(row)?.stringValue ?? "", durationMs: length)
            index.add(song, from: list)
        }
    }
}

// 串行执行系统自动化，避免大资料库的批量读取和建索引阻塞 SwiftUI 主线程。
private actor MusicAutomation {
    private var script: OSAScript?

    private func run(_ handler: String, _ args: [String] = [], pairs: [String]? = nil) throws -> NSAppleEventDescriptor {
        try Task.checkCancellation()
        if script == nil { script = OSAScript(source: MusicCommands.source, language: OSALanguage(forName: "AppleScript")) }
        var values = args.map { NSAppleEventDescriptor(string: $0) }
        if let pairs {
            let array = NSAppleEventDescriptor.list()
            for pair in pairs { array.insert(NSAppleEventDescriptor(string: pair), at: 0) }
            values.append(array)
        }
        var error: NSDictionary?
        guard let output = script?.executeHandler(withName: handler, arguments: values, error: &error) else {
            // 系统原始错误可能携带曲目、歌单和本机路径，只传递经过映射的提示。
            throw MusicCommands.failure((error?[OSAScriptErrorNumber] as? NSNumber)?.intValue)
        }
        return output
    }

    func current() throws -> String {
        let key = try run("librarykey").stringValue?.uppercased() ?? ""
        guard LocalIndex.valid(key) else { throw MusicCommands.failure(-27001) }
        return key
    }

    // 使用系统只读快照预览。系统框架无法初始化时，才回退到 Music 自动化接口。
    func readSnapshot() throws -> LocalIndex {
        let library: ITLibrary
        do { library = try ITLibrary(apiVersion: "1.0") }
        catch { return try load() }
        func key(_ number: NSNumber) -> String { String(format: "%016llX",number.uint64Value) }
        let lists = library.allPlaylists.filter { $0.distinguishedKind.rawValue == 0 && $0.kind != .folder }
        var index = LocalIndex(library:"", playlists:Set(lists.map { key($0.persistentID) }))
        func add(_ items: [ITLibMediaItem], playlist: String) throws {
            for item in items {
                try Task.checkCancellation()
                // ITLibMediaItemMediaKind 中 1 为旧版未知音频，2 为歌曲。
                guard [1,2].contains(item.mediaKind.rawValue) else { continue }
                let song = Song(id:key(item.persistentID),title:item.title,artist:item.artist?.name ?? "",
                                album:item.album.title ?? "",durationMs:Int(item.totalTime))
                index.add(song,from:playlist)
            }
        }
        try add(library.allMediaItems,playlist:"")
        for list in lists { try add(list.items,playlist:key(list.persistentID)) }
        return index
    }

    func verifySelection(_ ids: Set<String>, in currentIndex: LocalIndex) throws -> LocalIndex {
        let lib = try current()
        var need = ids
        var verified = [String:String]()
        let sources = [lib] + Array(currentIndex.playlists)
        for origin in sources where !need.isEmpty {
            let available = try MusicCommands.keys(run("trackkeys", [lib,origin]))
            for song in available where need.remove(song) != nil { verified[song] = origin }
        }
        guard need.isEmpty else { throw MusicCommands.failure(-27004) }
        var updated = currentIndex
        try updated.bind(lib,sources:verified)
        return updated
    }

    func load() throws -> LocalIndex {
        let key = try current()
        let lists = try MusicCommands.keys(run("playlistkeys", [key]))
        var index = LocalIndex(library: key, playlists: Set(lists))
        // 优先保留主资料库引用。未开启“添加播放列表歌曲”时，少部分曲目只存在于某张歌单中。
        for list in [key] + lists {
            try autoreleasepool {
                let data = try run("columnsfor", [key, list])
                try MusicCommands.parse(data, list: list, index: &index)
            }
        }
        guard try current() == key else { throw MusicCommands.failure(-27001) }
        return index
    }

    func create(_ key: String, _ name: String) throws -> String {
        let uid = try run("createplain", [key, name]).stringValue?.uppercased() ?? ""
        guard LocalIndex.valid(uid) else { throw BridgeError("未能确认新歌单编号，请先检查“音乐”。") }
        return uid
    }

    func read(_ key: String, _ dest: String) throws -> Set<String> {
        try Set(MusicCommands.keys(run("readkeys", [key, dest])))
    }

    func append(_ key: String, _ dest: String, _ pairs: [String]) throws {
        _ = try run("addselected", [key, dest], pairs: pairs)
    }
}

@MainActor final class LocalApple: Catalog {
    let localLibrary = true
    private let automation = MusicAutomation()
    private var index: LocalIndex?
    var playlistCount: Int { index?.playlists.count ?? 0 }
    var songCount: Int { index?.count ?? 0 }

    private func snapshot() throws -> LocalIndex {
        guard let index else { throw BridgeError("请先连接本机“音乐”资料库。") }
        return index
    }

    func refresh() async throws -> Connection {
        index = nil
        index = try await automation.readSnapshot()
        return Connection(region: "local", authorized: true)
    }

    func connect() async throws -> Connection {
        guard let index else { return try await refresh() }
        if !index.library.isEmpty {
            guard try await automation.current() == index.library else { throw MusicCommands.failure(-27001) }
        }
        return Connection(region: "local", authorized: true)
    }

    func search(_ region: String, _ term: String) async throws -> [Song] {
        guard region == "local" else { throw BridgeError("当前不是本机曲库，请重新选择来源。") }
        return try snapshot().search(term)
    }

    func preflight(_ ids: Set<String>) async throws {
        index = try await automation.verifySelection(ids, in: snapshot())
    }

    func candidates(_ source: Song) -> [Song] { index?.candidates(source) ?? [] }

    func create(_ name: String) async throws -> String {
        let key = try snapshot().library
        let uid = try await automation.create(key, name)
        index?.playlists.insert(uid)
        return "local." + uid
    }

    func read(_ id: String) async throws -> Set<String> {
        try await automation.read(snapshot().library, LocalIndex.target(id))
    }

    func append(_ id: String, _ ids: [String]) async throws {
        let current = try snapshot()
        let dest = try LocalIndex.target(id)
        guard current.playlists.contains(dest) else { throw MusicCommands.failure(-27003) }
        // 预先核对整批，写入途中失败由 SyncStore 回读已落地的曲目，不直接重发。
        let pairs = try current.selection(ids)
        if !pairs.isEmpty { try await automation.append(current.library, dest, pairs) }
    }
}
