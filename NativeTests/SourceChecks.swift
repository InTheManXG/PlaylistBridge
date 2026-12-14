import Foundation

@MainActor
func sourceChecks() async throws {
    let sample = Data(#"{"code":200,"playlist":{"id":42,"name":"听歌","tracks":[{"id":1,"name":"海","ar":[{"name":"甲"},{"name":"乙"}],"al":{"name":"风"},"dt":145001}]}}"#.utf8)
    for link in ["42", "分享歌单 https://music.163.com/#/playlist?id=42&userid=12 。",
                 "https://y.music.163.com/m/playlist?id=42，来自网易云音乐", "http://music.163.com/playlist/42",
                 "https://music.163.com/#/discover/toplist?id=42"] {
        let result = try await NetSource.load(link) { path in
            precondition(path == "/api/v6/playlist/detail?id=42&n=1000&s=0")
            return sample
        }
        precondition(result.id == "42" && result.name == "听歌" && result.total == 1)
        precondition(result.tracks == [Song(id: "1", title: "海", artist: "甲 / 乙", album: "风", durationMs: 145001)])
    }
    for input in ["https://music.163.com/song?id=1", "https://music.163.com.evil.example/playlist?id=1",
                  "https://music.163.com:1234/playlist?id=1", "https://u:p@music.163.com/playlist?id=1",
                  "file:///etc/passwd", "https://163cn.tv@evil.example/test"] {
        do {
            _ = try await NetSource.load(input) { _ in preconditionFailure("非法链接不应触发账号请求") }
            preconditionFailure("无效链接被接受")
        } catch is BridgeError {}
    }

    // 模拟首屏缺少 101 首，详情接口反序返回，尾部重复歌曲也需保留。
    let ids = Array(1...102) + [1]
    var batches: [Int] = []
    let full = try await NetSource.load("42") { path in
        if path.contains("/playlist/detail") {
            let list: [String: Any] = ["tracks": [["id": 1, "name": "海"]], "trackIds": ids.map { ["id": $0] }]
            return try JSONSerialization.data(withJSONObject: ["code": 200, "playlist": list])
        }
        let values = URLComponents(string: path)?.queryItems?.first?.value ?? ""
        let numbers = try JSONDecoder().decode([Int].self, from: Data(values.utf8))
        batches.append(numbers.count)
        let songs: [[String: Any]] = numbers.reversed().map {
            ["id": $0, "name": String($0), "artists": [["name": "甲"]], "duration": 13000]
        }
        return try JSONSerialization.data(withJSONObject: ["code": 200, "songs": songs])
    }
    precondition(batches == [100, 1] && full.tracks.map(\.id) == ids.map(String.init))
    precondition(full.warnings.isEmpty && full.tracks[1].durationMs == 13000)
    let partial = try await NetSource.load("42") { path in
        if path.contains("/song/detail") { throw BridgeError("断线") }
        return Data(#"{"code":200,"playlist":{"trackCount":10,"tracks":[{"id":1,"name":"海"}],"trackIds":[1,2]}}"#.utf8)
    }
    precondition(partial.total == 10 && partial.tracks.count == 1 && partial.warnings.count == 2)

    let lists = try await NetSource.account { path in
        if path == "/api/nuser/account/get" { return Data(#"{"code":200,"profile":{"userId":11}}"#.utf8) }
        precondition(path.hasPrefix("/api/user/playlist/?uid=11&limit=200&offset="))
        if path.contains("offset=0&") {
            return Data(#"{"code":200,"playlist":[{"id":21,"userId":11,"specialType":5,"trackCount":8},{"id":22,"creator":{"userId":11},"name":"通勤"}],"more":true}"#.utf8)
        }
        precondition(path.contains("offset=2&"))
        return Data(#"{"code":200,"playlist":[{"id":22},{"id":23,"userId":12,"specialType":5,"name":"他人歌单"}],"more":false}"#.utf8)
    }
    precondition(lists.map(\.id) == ["21", "22", "23"])
    precondition(lists.map(\.group) == ["我喜欢的音乐", "我创建的歌单", "我收藏的歌单"])
    precondition(lists[0].total == 8 && lists[2].name == "他人歌单")
    for response in [#"{"code":301}"#, #"{"code":200}"#, #"{"code":200,"account":{"id":11}}"#] {
        do {
            _ = try await NetSource.account { path in
                if path.contains("/account/get") { return Data(response.utf8) }
                return Data(#"{"code":200,"playlist":[{"id":21}],"more":true}"#.utf8)
            }
            preconditionFailure("应拒绝未登录或分页异常的结果")
        } catch is BridgeError {}
    }

    let csv = try NetSource.parse("\u{FEFF}歌手,歌曲标题,专辑,时长\r\n甲,\"a,\"\"b\"\"\",\"专辑\r\n名称\",3:07\r\n乙,,空,0", filename: "通勤.csv")
    precondition(csv.name == "通勤" && csv.total == 2 && csv.warnings.count == 1)
    precondition(csv.tracks == [Song(id: "", title: "a,\"b\"", artist: "甲", album: "专辑\n名称", durationMs: 187000)])
    let other = try NetSource.parse("海,乙,专辑,1:01:02", filename: "通勤.csv")
    precondition(other.tracks[0].durationMs == 3662000 && other.id == csv.id && csv.id.hasPrefix("file:"))
    let tsv = try NetSource.parse("Track Name\tArtist Name(s)\tDuration (ms)\n海\t星\t12000", filename: "music.tsv")
    precondition(tsv.tracks[0].artist == "星" && tsv.tracks[0].durationMs == 12000)
    let text = try NetSource.parse("海, 是蓝色的 - 甲 - 乙\n\n仅歌名", filename: "歌单.txt")
    precondition(text.tracks.count == 2 && text.tracks[0].artist == "甲 - 乙" && text.tracks[1].artist.isEmpty)
    let json = try NetSource.parse(#"{"playlist":{"id":42,"name":"我的歌单","tracks":[["星","夜"],{"title":"海","artist":"月","durationMs":1234}]}}"#, filename: "a.json")
    precondition(json.id.hasPrefix("file:") && json.name == "我的歌单" && json.tracks.map(\.artist) == ["夜", "月"])
    for (input, file) in [("", "a.txt"), ("{}", "a.json"), ("{", "a.json"), ("a,\"b", "a.csv")] {
        do {
            _ = try NetSource.parse(input, filename: file)
            preconditionFailure("空歌单或损坏文件不应读取成功")
        } catch is BridgeError {}
    }
}
