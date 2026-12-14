import Foundation

@MainActor func matcherChecks() throws {
    let source = Song(id: "1", title: "千里之外", artist: "周杰伦 / 费玉清", album: "依然范特西", durationMs: 256_000)
    let hit = Song(id: "2", title: "千里之外（feat. 費玉清）", artist: "周杰倫", album: "依然范特西", durationMs: 256_600)
    let match = Matcher.rank(source, [hit])
    precondition(match.automatic && match.candidates.first?.score == 100)
    precondition(match.candidates.first?.song == hit, "展示时应保留曲库原始信息")
    var other = source
    other.artist = "費玉清 & 周杰倫"
    precondition(Matcher.rank(source, [other]).automatic)
    for artist in ["周杰伦", "另一位艺人", ""] {
        other.artist = artist
        precondition(!Matcher.rank(source, [other]).automatic)
    }

    // 即使标题和时长完全相同，专辑也可能揭示这是另一录音。
    other = source
    for album in ["巡回演唱会", "Live at Taipei", "2024 Remastered", "翻唱集", "伴奏", "Acoustic", "DJ Remix"] {
        other.album = album
        let result = Matcher.rank(source, [other])
        precondition(!result.automatic && result.candidates.count == 1, "未识别版本 \(album)")
    }
    other = source
    other.title += " (Live)"
    precondition(!Matcher.rank(source, [other]).automatic)
    other = hit
    other.durationMs = 261_000
    precondition(Matcher.rank(source, [other]).automatic)
    other.durationMs = 261_001
    precondition(!Matcher.rank(source, [other]).automatic)
    other.durationMs = 0
    other.album = "精选"
    precondition(!Matcher.rank(source, [other]).automatic)

    // 不同词重复检索出的同一曲目不构成歧义，不同 ID 的相近版本才需要用户确认。
    precondition(Matcher.rank(source, [hit, hit]).candidates.count == 1)
    other = hit
    other.id = "3"
    other.durationMs = 257_100
    let tied = Matcher.rank(source, [other, hit])
    precondition(!tied.automatic && tied.candidates.first?.reason.contains("多个") == true)
    other.album = "精选"
    let best = Matcher.rank(source, [other, hit])
    precondition(best.automatic && best.candidates.first?.id == hit.id)
    other.id = ""
    precondition(Matcher.rank(source, [other]).candidates.isEmpty)

    var query = Song(id: "4", title: "愛在西元前（Live）", artist: "周杰倫 / 嘉宾", album: "", durationMs: 0)
    let terms = Matcher.terms(query)
    precondition(terms.first == "愛在西元前(Live) 周杰倫 / 嘉宾")
    precondition(terms.contains("爱在西元前(Live) 周杰伦") && terms.contains("愛在西元前 周杰倫"))
    query.title = " 晴天  "
    query.artist = "周杰伦"
    precondition(Matcher.terms(query) == ["晴天 周杰伦", "晴天"])
    query.title = "   "
    precondition(Matcher.terms(query).isEmpty)
}
