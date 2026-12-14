import Foundation
import CryptoKit

// 短链展开与已登录的 WebKit 会话隔离，任何跳转都必须先经过域名和路径校验。
private final class StopRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
enum NetSource {
    private typealias Object = [String: Any]
    private static let linkError = "请粘贴网易云歌单分享链接或纯数字歌单 ID，单曲和个人主页链接无法导入。"
    private static let loginError = "请先在网易云音乐窗口登录，完成后再读取我的歌单。"

    private nonisolated static func clean(_ value: Any?) -> String {
        if let text = value as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.stringValue }
        return ""
    }

    private static func validID(_ id: String) -> Bool {
        (1...18).contains(id.utf8.count) && id.first != "0" && id.utf8.allSatisfy { (48...57).contains($0) }
    }

    private static func expand(_ token: String) async throws -> URLComponents {
        // 只用已校验的短码重建 HTTPS 地址，丢弃原分享文案中的用户参数。
        guard let url = URL(string: "https://163cn.tv/" + token) else { throw BridgeError(linkError) }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 12
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        do {
            let (_, result) = try await session.data(for: URLRequest(url: url), delegate: StopRedirect())
            guard let http = result as? HTTPURLResponse, (300..<400).contains(http.statusCode),
                  let location = http.value(forHTTPHeaderField: "Location"),
                  let next = URL(string: location, relativeTo: url),
                  let parts = URLComponents(url: next, resolvingAgainstBaseURL: true) else {
                throw BridgeError(linkError)
            }
            return parts
        } catch {
            try Task.checkCancellation()
            throw BridgeError("网易云短链打开失败，请重试或粘贴歌单长链接。")
        }
    }

    private static func resolve(_ input: String) async throws -> String {
        let text = clean(input)
        if validID(text) { return text }
        guard let range = text.range(of: #"https?://[^\s<>"'，。、；）】》]+"#, options: [.regularExpression, .caseInsensitive]),
              var url = URLComponents(string: String(text[range])) else { throw BridgeError(linkError) }
        for hop in 0...4 {
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  let host = url.host?.lowercased(), url.port == nil, url.user == nil, url.password == nil else { break }
            if host == "163cn.tv", hop < 4,
               url.path.range(of: #"^/[A-Za-z0-9_-]+/?$"#, options: .regularExpression) != nil {
                url = try await expand(String(url.path.dropFirst()))
                continue
            }
            // 官网长链接仅提取歌单编号。回调只收到固定接口的相对路径。
            guard ["music.163.com", "y.music.163.com", "m.music.163.com"].contains(host) else { break }
            if let fragment = url.percentEncodedFragment, fragment.hasPrefix("/"),
               let route = URLComponents(string: fragment) { url = route }
            guard url.path.range(of: #"^/(?:m/)?(?:playlist|discover/toplist)(?:/[0-9]+)?/?$"#,
                                 options: .regularExpression) != nil else { break }
            let tail = String(url.path.split(separator: "/").last ?? "")
            let id = validID(tail) ? tail : url.queryItems?.first(where: { $0.name == "id" })?.value ?? ""
            if validID(id) { return id }
            break
        }
        throw BridgeError(linkError)
    }

    private static func request(_ path: String, _ fetch: (String) async throws -> Data) async throws -> Object {
        try Task.checkCancellation()
        let data = try await fetch(path)
        try Task.checkCancellation()
        guard let body = try? JSONSerialization.jsonObject(with: data) as? Object else {
            throw BridgeError("网易云返回的数据无法识别，请稍后重试。")
        }
        let code = clean(body["code"])
        if ["301", "302", "401"].contains(code) { throw BridgeError(loginError) }
        guard code == "200" else { throw BridgeError("网易云拒绝读取，请确认歌单可见、登录状态有效，或稍后重试。") }
        return body
    }

    static func account(fetch: @escaping (String) async throws -> Data) async throws -> [CloudList] {
        let account = try await request("/api/nuser/account/get", fetch)
        let uid = clean((account["profile"] as? Object)?["userId"] ?? (account["account"] as? Object)?["id"])
        guard validID(uid) else { throw BridgeError(loginError) }
        var result: [CloudList] = []
        var seen = Set<String>()
        var offset = 0
        while true {
            let path = "/api/user/playlist/?uid=\(uid)&limit=200&offset=\(offset)&includeVideo=true"
            let page = try await request(path, fetch)
            guard let items = page["playlist"] as? [Object] else {
                throw BridgeError("网易云未返回有效的歌单列表，请重新登录或使用分享链接。")
            }
            let count = result.count
            for item in items {
                let id = clean(item["id"])
                guard validID(id), seen.insert(id).inserted else { continue }
                // 收藏的他人红心歌单不属于当前用户的「我喜欢的音乐」。
                let mine = clean(item["userId"] ?? (item["creator"] as? Object)?["userId"]) == uid
                let liked = mine && clean(item["specialType"]) == "5"
                let group = liked ? "我喜欢的音乐" : (mine ? "我创建的歌单" : "我收藏的歌单")
                let name = clean(item["name"])
                result.append(CloudList(id: id, name: liked ? group : (name.isEmpty ? "未命名歌单" : name),
                                        total: Int(clean(item["trackCount"])) ?? 0, group: group))
            }
            guard page["more"] as? Bool == true else { return result }
            // 分页按返回条数推进，重复页必须中止，否则可能反复请求同一页。
            guard result.count > count else { throw BridgeError("网易云分页异常，未能获取完整列表，请重试。") }
            offset += items.count
        }
    }

    static func load(_ input: String, fetch: @escaping (String) async throws -> Data) async throws -> SourcePlaylist {
        let id = try await resolve(input)
        let body = try await request("/api/v6/playlist/detail?id=\(id)&n=1000&s=0", fetch)
        guard let playlist = body["playlist"] as? Object, playlist["id"] == nil || clean(playlist["id"]) == id else {
            throw BridgeError("未找到对应歌单，请检查链接或使用本地文件。")
        }
        let name = clean(playlist["name"])
        var tracks = (playlist["tracks"] as? [Any] ?? []).map(song)
        let ids = (playlist["trackIds"] as? [Any] ?? []).map { clean(($0 as? Object)?["id"] ?? $0) }
        var warnings: [String] = []
        if !ids.isEmpty && ids.count >= tracks.count {
            // 网易云只提供部分歌曲详情。补查去重，最终按完整编号列表复原顺序和重复项。
            var found: [String: Song] = [:]
            for item in tracks where !item.title.isEmpty { found[item.id] = item }
            var seen = Set<String>()
            let missing = ids.filter { validID($0) && found[$0] == nil && seen.insert($0).inserted }
            for start in stride(from: 0, to: missing.count, by: 100) {
                let query = missing[start...].prefix(100).joined(separator: "%2C")
                do {
                    let result = try await request("/api/song/detail?ids=%5B\(query)%5D", fetch)
                    for item in (result["songs"] as? [Any] ?? []).map(song) where !item.title.isEmpty {
                        found[item.id] = item
                    }
                } catch {
                    try Task.checkCancellation()
                    if error is CancellationError { throw error }
                    warnings.append("读取部分歌曲详情失败，请稍后重新读取源歌单。")
                    break
                }
            }
            tracks = ids.compactMap { found[$0] }
        }
        let total = max(Int(clean(playlist["trackCount"])) ?? 0, ids.count)
        return try finish(id, name.isEmpty ? "网易云歌单" : name, tracks, total, warnings)
    }

    private static func finish(_ id: String, _ name: String, _ tracks: [Song], _ expected: Int,
                               _ notes: [String] = []) throws -> SourcePlaylist {
        let total = max(expected, tracks.count)
        let valid = tracks.filter { !$0.title.isEmpty }
        guard !valid.isEmpty else {
            throw BridgeError(total == 0 ? "歌单中没有歌曲。" : "没有读到可用曲目，请检查歌单访问权限或文件格式。")
        }
        var warnings = notes
        if valid.count < total {
            warnings.append("仅载入 \(valid.count) / \(total) 首，请核对后再继续。缺失的曲目不会迁移。")
        }
        return SourcePlaylist(id: id, name: name, tracks: valid, total: total, warnings: warnings)
    }

    // 网易云 dt 和旧版歌曲详情中的 duration 以毫秒计，文本表格一般使用秒或分:秒。
    private nonisolated static func duration(_ raw: String, milliseconds: Bool) -> Int {
        var value: Double
        if raw.contains(":") {
            let parts = raw.split(separator: ":", omittingEmptySubsequences: false).compactMap { Double($0) }
            guard (2...3).contains(parts.count), parts.count == raw.filter({ $0 == ":" }).count + 1,
                  parts.allSatisfy({ $0 >= 0 }), parts.dropFirst().allSatisfy({ $0 < 60 }) else { return 0 }
            value = parts.reduce(0) { $0 * 60 + $1 } * 1000
        } else {
            value = Double(raw) ?? 0
            if !milliseconds && value < 86400 { value *= 1000 }
        }
        guard value.isFinite, value > 0, value < Double(Int.max) else { return 0 }
        return Int(value.rounded())
    }

    nonisolated static func song(_ raw: Any) -> Song {
        var track: Object
        if let text = raw as? String {
            if let divider = text.range(of: " - ") {
                track = ["title": String(text[..<divider.lowerBound]), "artist": String(text[divider.upperBound...])]
            } else {
                track = ["title": text]
            }
        } else if let fields = raw as? [Any] {
            track = Dictionary(uniqueKeysWithValues: zip(["title", "artist", "album", "duration"], fields))
        } else {
            track = raw as? Object ?? [:]
        }
        func first(_ keys: String...) -> Any? {
            for key in keys {
                if let value = track[key], !(value is NSNull) { return value }
            }
            return nil
        }
        let names = first("ar", "artists", "artist", "artistName", "歌手") ?? ""
        let artist = (names as? [Any] ?? [names]).map { clean(($0 as? Object)?["name"] ?? $0) }
            .filter { !$0.isEmpty }.joined(separator: " / ")
        let album = first("al", "album", "albumName", "专辑")
        let ms = first("dt", "durationMs", "trackTimeMillis")
        let length = duration(clean(ms ?? first("duration", "时长")), milliseconds: ms != nil || track["artists"] is [Any])
        return Song(id: clean(first("id", "trackId")), title: clean(first("title", "name", "trackName", "歌名")),
                    artist: artist, album: clean((album as? Object)?["name"] ?? album), durationMs: length)
    }

    private static let columns: [String: Set<String>] = [
        "title": ["title", "name", "song", "songname", "track", "trackname", "歌曲", "歌名", "歌曲名", "歌曲名称", "歌曲标题", "名称", "曲名"],
        "artist": ["artist", "artists", "artistname", "artistname(s)", "歌手", "歌手名", "艺术家", "艺人", "演唱者"],
        "album": ["album", "albumname", "专辑", "专辑名", "专辑名称", "所属专辑"],
        "duration": ["duration", "time", "length", "时长", "时间", "歌曲时长", "时长(秒)"],
        "durationMs": ["durationms", "duration(ms)", "时长(毫秒)", "dt"],
        "id": ["id", "songid", "trackid", "歌曲id"]
    ]

    private static func table(_ text: String, separator: Character) throws -> [Song] {
        // 允许被引号包围的字段包含换行和转义双引号，不按物理行拆开歌曲。
        var result: [Song] = []
        var fields: [String] = []
        var field = ""
        var header: [String: Int]?
        var quoted = false
        var chars = (text + "\n").makeIterator()
        var current = chars.next()
        while let char = current {
            current = chars.next()
            if char == "\"", quoted, current == "\"" {
                field.append("\"")
                current = chars.next()
            } else if char == "\"", quoted || field.isEmpty {
                quoted.toggle()
            } else if !quoted, char == separator || char == "\n" {
                fields.append(clean(field))
                field = ""
                guard char == "\n" else { continue }
                defer { fields.removeAll(keepingCapacity: true) }
                guard fields.contains(where: { !$0.isEmpty }) else { continue }
                if header == nil {
                    let labels = fields.map { $0.precomposedStringWithCompatibilityMapping.lowercased()
                        .filter { !$0.isWhitespace && $0 != "_" && $0 != "-" } }
                    let found = columns.compactMapValues { names in labels.firstIndex(where: names.contains) }
                    header = found["title"] != nil ? found : [:]
                    if found["title"] != nil { continue }
                }
                if let header, !header.isEmpty {
                    let row = header.compactMapValues { fields.indices.contains($0) ? fields[$0] : nil }
                    result.append(song(row))
                } else {
                    result.append(song(fields))
                }
            } else {
                field.append(char)
            }
        }
        guard !quoted else { throw BridgeError("歌单文件存在未闭合的双引号。") }
        return result
    }

    static func parse(_ text: String, filename: String) throws -> SourcePlaylist {
        // 保留开头的制表符，首列为空时不能让其他字段错位。
        var source = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if source.first == "\u{FEFF}" { source.removeFirst() }
        let base = (clean(filename) as NSString).lastPathComponent
        let ext = (base as NSString).pathExtension.lowercased()
        var name = (base as NSString).deletingPathExtension
        let firstLine = source.split(separator: "\n", maxSplits: 1).first ?? ""
        let tracks: [Song]
        var expected = 0
        if ext == "json" || source.range(of: #"^\s*(?:\{|\[\s*["{\[])"#, options: .regularExpression) != nil {
            guard let json = try? JSONSerialization.jsonObject(with: Data(source.utf8)) else {
                throw BridgeError("JSON 文件格式错误，请检查导出的文件。")
            }
            let root = json as? Object
            let list = root?["playlist"] ?? root?["result"] ?? json
            let fields = list as? Object
            guard let rows = (fields?["tracks"] ?? fields?["songs"] ?? list) as? [Any] else {
                throw BridgeError("JSON 中需要歌曲数组或 tracks、songs 列表。")
            }
            let title = clean(fields?["name"])
            if !title.isEmpty { name = title }
            expected = Int(clean(fields?["trackCount"] ?? fields?["total"])) ?? 0
            tracks = rows.map(song)
        } else if ext == "tsv" || firstLine.contains("\t") {
            tracks = try table(source, separator: "\t")
        } else if ext == "csv" || firstLine.range(of: #"^(?:title|name|歌名|歌曲名|歌曲标题),"#,
                                                     options: [.regularExpression, .caseInsensitive]) != nil {
            tracks = try table(source, separator: ",")
        } else {
            tracks = source.split(separator: "\n").map { clean(String($0)) }.filter { !$0.isEmpty }.map(song)
        }
        // 同名文件重新导入可沿用原歌单绑定，文件内容中的 id 不能冒充在线歌单。
        let hash = SHA256.hash(data: Data(base.precomposedStringWithCanonicalMapping.utf8))
        let id = "file:" + hash.prefix(12).map { String(format: "%02x", $0) }.joined()
        return try finish(id, name.isEmpty ? "导入歌单" : name, tracks, expected)
    }
}
