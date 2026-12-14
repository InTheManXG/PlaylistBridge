import AppKit

// 联网检查只使用临时空会话，不请求个人资料库，不执行实际写入。
@main struct TestRunner {
    @MainActor static func main() async {
        do {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            app.finishLaunching()
            try localNetChecks()
            try localAppleChecks()
            try updateChecks()
            print("本机缓存、音乐脚本模拟和更新安全检查通过")
            if CommandLine.arguments.contains("--music-read") {
                let service = LocalApple()
                _ = try await service.refresh()
                print("本机资料库",service.songCount,"首歌曲",service.playlistCount,"张用户歌单")
                if CommandLine.arguments.contains("--cache") {
                    let lists = try LocalNet.read()
                    let all = lists.flatMap { $0.tracks }
                    let matches = all.filter { Matcher.rank($0,service.candidates($0)).automatic }
                    print("本机匹配",matches.count,"/",all.count)
                }
            }
            if CommandLine.arguments.contains("--cache") {
                let items = try LocalNet.read()
                print("本机缓存歌单数",items.count,"读到的曲目位置",items.reduce(0) { $0 + $1.tracks.count })
            }
            try matcherChecks()
            print("版本与简繁体匹配通过")
            try await sourceChecks()
            print("来源解析、账号分页和文件导入通过")
            try await syncChecks()
            print("追加、断线、回读与兼容性通过")
            try await localWorkspaceChecks()
            try await workspaceChecks()
            print("原生窗口、预览、确认、模拟追加与再次同步通过")
            if CommandLine.arguments.contains("--verify-release") {
                // 复用实际更新逻辑，不写用户下载目录，不启动安装器。
                let feed = UpdateFeed(repository: UpdateFeed.repository)!
                let release = try await feed.currentRelease()
                guard let installer = feed.installer(release) else { throw BridgeError("没有符合规则的安装包") }
                let data = try await installer.verifiedBytes()
                print("已核验公开版本",release.tag_name,"字节",data.count,"SHA256",installer.hash)
            }
            if CommandLine.arguments.contains("--live") {
                let cloud = PlatformSession(.netease, isolated: true)
                let apple = AppleCatalog(PlatformSession(.apple, isolated: true))
                let source = try await NetSource.load("3779629", fetch: cloud.netease)
                print("公开歌单",source.tracks.count,source.total)
                precondition(!source.tracks.isEmpty)
                do {
                    _ = try await NetSource.account(fetch:cloud.netease)
                    preconditionFailure("未登录必须阻止访问账号歌单")
                } catch { print("已阻止未登录读取", error.localizedDescription) }
                let info = try await apple.connect()
                precondition(!info.authorized)
                let hits = try await apple.search(info.region, "遇见 孙燕姿")
                precondition(hits.contains { $0.title == "遇见" })
                print("Apple Music",info.region,hits.count)
                for song in source.tracks.prefix(3) {
                    let results = try await apple.search(info.region, Matcher.terms(song)[0])
                    let result = Matcher.rank(song,results)
                    print(song.title, result.candidates.first?.song.title ?? "无候选",result.automatic)
                }
            }
        } catch {
            print("测试失败",error.localizedDescription)
            exit(1)
        }
    }
}
