import Foundation

enum Matcher {
    private static let automaticThreshold = 80
    private static let guest = try! NSRegularExpression(
        pattern: #"[(\[【]\s*(?:feat(?:uring)?|ft)[. ]+([^)\]】]+)[)\]】]|\s+(?:feat(?:uring)?|ft)[. ]+(.+)$"#,
        options: .caseInsensitive
    )
    private static let versionMarkers = [
        #"\blive(?:\s+(?:at|from|in|on)\b|$|[)\]])|现场|演唱会"#,
        #"\b(?:remix|mix|bootleg)\b|混音"#,
        #"\b(?:instrumental|karaoke|off vocal)\b|伴奏|纯音乐"#,
        #"\b(?:acoustic|unplugged)\b|不插电"#,
        #"\bcover\b|翻唱"#,
        #"\bremaster(?:ed)?\b|重制|重录"#,
        #"\bdemo\b|小样"#
    ].map { try! NSRegularExpression(pattern: $0) }

    private static func tidy(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func simplified(_ text: String) -> String {
        text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text
    }

    private static func key(_ text: String) -> String {
        text.filter { !$0.isPunctuation && !$0.isWhitespace }
    }

    // 网易云和 Apple Music 可能将合作艺人分别列在歌名和艺人栏中。
    // 仅从歌名提取 feat. 等明确标记的艺人，保留括号中的版本、场次和混音师。
    private static func credits(_ song: Song) -> (title: String, artists: [String]) {
        let title = tidy(song.title)
        let range = NSRange(title.startIndex..., in: title)
        var names = [tidy(song.artist)]
        for match in guest.matches(in: title, range: range) {
            let part = match.range(at: 1).location == NSNotFound ? 2 : 1
            if let name = Range(match.range(at: part), in: title) {
                names.append(String(title[name]))
            }
        }
        let artists = names.joined(separator: "/")
            .replacingOccurrences(of: #"[,、&;/]+|\s+(?:x|feat(?:uring)?\.?|ft\.?|and)\s+"#,
                                  with: "/", options: [.regularExpression, .caseInsensitive])
            .split(separator: "/").map { tidy(String($0)) }.filter { !$0.isEmpty }
        let plain = guest.stringByReplacingMatches(in: title, range: range, withTemplate: "")
        return (tidy(plain), artists)
    }

    static func terms(_ source: Song) -> [String] {
        let (title, artists) = credits(source)
        guard !title.isEmpty else { return [] }
        let full = tidy(title + " " + source.artist)
        let lead = artists.first ?? ""
        let main = tidy(title + " " + lead)
        // 仅在检索候选时尝试缩短歌名。判断能否自动选中始终依据完整的原曲信息。
        let base = title.replacingOccurrences(of: #"\s*(?:[(\[【]|\s[-–—]\s).*$"#,
                                              with: "", options: .regularExpression)
        let alternate = base.isEmpty || lead.isEmpty ? "" : base + " " + lead
        var seen = Set<String>()
        return [full, main, simplified(main), alternate, title].filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private struct Recording {
        let title: String
        let artists: Set<String>
        let album: String
        let duration: Int
        let versions: [Bool]

        init(_ song: Song) {
            let parts = credits(song)
            let title = simplified(parts.title).lowercased()
            let album = simplified(tidy(song.album)).lowercased()
                .replacingOccurrences(of: #"\s+[-–—]\s+(?:single|ep)$"#, with: "", options: .regularExpression)
            self.title = key(title)
            self.album = key(album)
            artists = Set(parts.artists.map { key(simplified($0).lowercased()) }.filter { !$0.isEmpty })
            duration = max(0, song.durationMs)
            // 部分现场、伴奏和重制版只在专辑名里标注，不能只比对标题。
            versions = versionMarkers.map { marker in
                marker.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) != nil ||
                marker.firstMatch(in: album, range: NSRange(album.startIndex..., in: album)) != nil
            }
        }
    }

    private static func evaluate(_ source: Recording, _ song: Song) -> Candidate {
        let item = Recording(song)
        let sameTitle = !source.title.isEmpty && source.title == item.title
        let sameAlbum = !source.album.isEmpty && source.album == item.album
        let hasArtists = !source.artists.isEmpty && !item.artists.isEmpty
        let sameArtists = hasArtists && source.artists == item.artists
        let overlap = !source.artists.isDisjoint(with: item.artists)
        let hasDuration = source.duration > 0 && item.duration > 0
        let delta = abs(source.duration - item.duration)
        // 曲首曲尾的静音和取整可能不同，允许 2% 的时长偏差，限制在 1.5～5 秒。
        let tolerance = min(5_000, max(1_500, source.duration / 50))
        let similarLength = hasDuration && delta <= tolerance
        var issues: [String] = []
        if source.versions != item.versions { issues.append("版本标注不同") }
        if !sameTitle { issues.append("歌名不同") }
        if !sameArtists { issues.append(hasArtists ? "艺人不同" : "缺少艺人") }
        if hasDuration && !similarLength {
            issues.append("时长相差 \(Int((Double(delta) / 1000).rounded())) 秒")
        }
        let bothAlbums = !source.album.isEmpty && !item.album.isEmpty
        if !sameAlbum && !hasDuration && (source.versions.contains(true) || bothAlbums) {
            issues.append("缺少时长，无法核对专辑版本")
        }

        // 版本、艺人、时长等冲突不能被其他条件的加分抵消。保留弱候选供手动选择。
        let partial = !source.title.isEmpty && !item.title.isEmpty &&
            (source.title.contains(item.title) || item.title.contains(source.title))
        var score = sameTitle ? 46 : (partial ? 26 : 0)
        score += sameArtists ? 34 : (overlap ? 16 : 0)
        var evidence = ["歌名和艺人一致"]
        if sameAlbum {
            score += 9
            evidence.append("同专辑")
        }
        if similarLength {
            score += delta <= 1_000 ? 11 : 8
            evidence.append("时长相近")
        }
        if !issues.isEmpty { score = min(automaticThreshold - 1, score) }
        return Candidate(song: song, score: score, reason: (issues.isEmpty ? evidence : issues).joined(separator: "，"))
    }

    static func rank(_ source: Song, _ songs: [Song]) -> (candidates: [Candidate], automatic: Bool) {
        let original = Recording(source)
        var seen = Set<String>()
        var candidates: [Candidate] = []
        for song in songs {
            let id = tidy(song.id)
            guard !id.isEmpty, !tidy(song.title).isEmpty, seen.insert(id).inserted else { continue }
            candidates.append(evaluate(original, song))
        }
        candidates.sort { $0.score > $1.score }
        guard let first = candidates.first, first.score >= automaticThreshold else { return (candidates, false) }
        // 两条高分候选的分差仅来自细微时长差异时，交给用户选定版本。
        if candidates.count > 1, candidates[1].score >= automaticThreshold, first.score - candidates[1].score <= 3 {
            candidates[0].reason += "，有多个相近版本"
            return (candidates, false)
        }
        return (candidates, true)
    }
}
