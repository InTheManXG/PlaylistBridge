import Foundation
import OSAKit

@MainActor func localAppleChecks() throws {
    // 仅编译真实脚本，绝不在测试中调用“音乐”或请求用户授权。
    let language = OSALanguage(forName: "AppleScript")
    let compiled = OSAScript(source: MusicCommands.source, language: language)
    guard compiled.compileAndReturnError(nil) else { throw BridgeError("无法编译本机音乐脚本。") }
    let local = LocalApple()
    precondition(local.songCount == 0 && local.playlistCount == 0)

    typealias Descriptor = NSAppleEventDescriptor
    func list(_ items: [Descriptor]) -> Descriptor {
        let result = Descriptor.list()
        for item in items { result.insert(item, at: 0) }
        return result
    }
    func texts(_ input: [String]) -> Descriptor { list(input.map(Descriptor.init(string:))) }

    let lib = "0102030405060708", other = "01020304050607AB"
    let first = "AA00000000000123", second = "AA00000000000456", video = "AA00000000000789"
    let song = Descriptor(enumCode: 0x6B4D6453)
    let rows = list([
        texts([first.lowercased(), second, video]), texts(["遇見", "遇见 (Live)", "遇见 MV"]),
        texts(["孫燕姿", "孙燕姿", "孙燕姿"]), texts(["The Moment", "现场", "视频"]),
        list([Descriptor(double: 234.123), Descriptor(double: 300), Descriptor(double: 180)]),
        list([song, song, Descriptor(enumCode: 0x6B566456)])
    ])
    var index = LocalIndex(library: lib, playlists: [other])
    try MusicCommands.parse(rows, list: lib, index: &index)
    try MusicCommands.parse(rows, list: other, index: &index)
    precondition(index.count == 2)
    let source = Song(id: "1", title: "遇见", artist: "孙燕姿", album: "", durationMs: 234123)
    let results = index.candidates(source)
    precondition(results.map(\.id) == [first, second] && results[0].durationMs == source.durationMs)
    precondition(index.search("遇见 燕姿").count == 2 && index.search("  ").isEmpty)
    precondition(index.search("现场").first?.id == second && index.search("MV").isEmpty)
    let pairs = try index.selection([second, first, first])
    precondition(pairs == [lib + second, lib + first])
    let dest = try LocalIndex.target("local." + other)
    precondition(dest == other)
    precondition((try? LocalIndex.target("local." + other + "\n")) == nil)
    precondition((try? LocalIndex.target("local.0000000000000000")) == nil)
    precondition((try? LocalIndex.target("p.test")) == nil)
    precondition((try? index.selection([video])) == nil)
    precondition((try? MusicCommands.keys(texts(["bad"]))) == nil)
    precondition(MusicCommands.failure(-1743).localizedDescription.contains("自动化"))
    let empty = list((0..<6).map { _ in list([]) })
    try MusicCommands.parse(empty, list: lib, index: &index)
    let mixed = list([texts([first])] + (0..<5).map { _ in list([]) })
    do {
        try MusicCommands.parse(mixed, list: lib, index: &index)
        preconditionFailure("元数据列长度不同必须停止")
    } catch let error as BridgeError { precondition(error.localizedDescription.contains("变化")) }

    // 以无副作用的处理函数验证中文、引号、换行和批量 ID 的参数传递及顺序。
    let title = "引号\"\\\n我的音乐🎧"
    let echo = OSAScript(source: """
    on checkargs(arg1, arg2)
        return {arg1, arg2}
    end checkargs
    """, language: language)
    let args = [Descriptor(string: title), texts(pairs)]
    guard let reply = echo.executeHandler(withName: "checkargs", arguments: args, error: nil),
          reply.atIndex(1)?.stringValue == title, reply.atIndex(2)?.atIndex(1)?.stringValue == pairs[0],
          reply.atIndex(2)?.atIndex(2)?.stringValue == pairs[1] else {
        throw BridgeError("本机脚本的参数传递或顺序异常。")
    }
}
