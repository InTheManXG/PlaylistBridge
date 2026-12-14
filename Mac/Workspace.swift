import SwiftUI
import UniformTypeIdentifiers

enum Destination: String, CaseIterable {
    case cache = "网易云本地", links = "分享链接", cloud = "网易云账号", files = "本地文件", history = "同步记录", review = "核对歌曲"
    var symbol: String {
        switch self {
        case .cache: return "internaldrive"
        case .links: return "link"
        case .cloud: return "person.crop.circle"
        case .files: return "folder"
        case .history: return "clock.arrow.circlepath"
        case .review: return "checklist"
        }
    }
}

enum ImportItem {
    case link(String,String? = nil), file(URL), cached(SourcePlaylist)
    var label: String {
        switch self {
        case .link(_,let name): return name ?? "分享链接"
        case .cached(let list): return list.name
        case .file(let url): return url.lastPathComponent
        }
    }
}

struct MatchRow: Identifiable {
    var id: Int
    var source: Song
    var key: String
    var options: [Candidate] = []
    var automatic: String?
    var selected: String?
    var issue: String?
    var locked: String?
    var display: Candidate? { options.first { $0.id == selected } ?? options.first }
    var status: String {
        if let locked { return locked }
        if let selected { return selected == automatic ? "已匹配" : "手动选择" }
        if automatic != nil { return "已跳过" }
        return options.isEmpty ? "未匹配" : "待确认"
    }
}

struct ReviewList: Identifiable {
    var id: String
    var name: String
    var target: String?
    var rows: [MatchRow]
    var total: Int
    var warnings: [String]
    var selectedCount: Int { Set(rows.compactMap(\.selected)).count }
    var items: [SyncItem] {
        rows.compactMap { row in row.selected.map { SyncItem(key: row.key, id: $0) } }
    }
}

struct HistoryItem: Identifiable {
    var id: String
    var record: SyncRecord
    var usesLocal: Bool { record.target?.hasPrefix("local.") == true }
    var isFile: Bool { id.hasPrefix("file:") }
}

@MainActor final class Workspace: ObservableObject {
    let net: PlatformSession
    let music: PlatformSession
    let catalog: Catalog
    let local: Catalog
    @Published var useLocal = true
    @Published var cached: [SourcePlaylist] = []
    @Published var selectedCache = Set<String>()
    @Published var localSummary = ""
    @Published var localPreview = false
    private var previousSources: [ImportItem] = []
    private var active: Catalog { localPreview ? local : catalog }
    var canRetryOnline: Bool {
        localPreview && !completed && !lists.isEmpty && lists.allSatisfy { $0.target == nil }
    }
    let store: SyncStore?
    @Published var page = Destination.cache
    @Published var links = ""
    @Published var files: [URL] = []
    @Published var account: [CloudList] = []
    @Published var picked = Set<String>()
    @Published var history: [HistoryItem] = []
    @Published var lists: [ReviewList] = []
    @Published var connection: Connection?
    @Published var index = 0
    @Published var errors = [String]()
    @Published var problem: String?
    @Published var result: String?
    @Published var working = ""
    @Published var progress: Double?
    @Published var canStop = false
    @Published var confirm = false
    @Published var completed = false
    @Published var writing = false
    private var task: Task<Void,Never>?
    private var matchedRegion = ""
    var total: Int { lists.reduce(0) { $0 + $1.selectedCount } }
    var busy: Bool { !working.isEmpty }
    var chosen: [CloudList] { account.filter { picked.contains($0.id) } }

    init(folder: URL? = nil, isolated: Bool = false, testCatalog: Catalog? = nil, testLocal: Catalog? = nil) {
        let cloud = PlatformSession(.netease, isolated: isolated)
        let apple = PlatformSession(.apple, isolated: isolated)
        net = cloud
        music = apple
        catalog = testCatalog ?? AppleCatalog(apple)
        local = testLocal ?? LocalApple()
        useLocal = testCatalog == nil || testLocal != nil
        let base = folder ?? URL.applicationSupportDirectory.appending(path: "PlaylistBridge")
        do { store = try SyncStore(folder: base) }
        catch { store = nil; problem = error.localizedDescription }
        refreshHistory()
    }

    func refreshHistory() {
        history = store?.records.map { HistoryItem(id: $0.key,record: $0.value) }
            .sorted { ($0.record.updated ?? 0) > ($1.record.updated ?? 0) } ?? []
    }

    func readCached() {
        run("读取网易云本机缓存") {
            self.page = .cache
            self.cached = []
            self.selectedCache = []
            let result = try await Task.detached(priority:.userInitiated) { try LocalNet.read() }.value
            self.cached = result
        }
    }

    func readLocalMusic() {
        run("读取本机“音乐”资料库", canCancel:true) {
            guard let library = self.local as? LocalApple else { return }
            self.localSummary = ""
            _ = try await library.refresh()
            self.showLibraryCount()
        }
    }

    private func showLibraryCount() {
        if let library = local as? LocalApple {
            localSummary = "已读取 \(library.songCount) 首歌曲、\(library.playlistCount) 张歌单"
        }
    }

    func retryOnline() {
        guard canRetryOnline else { return }
        useLocal = false
        preview(previousSources)
    }

    func reviewHistory(_ item: HistoryItem) {
        useLocal = item.usesLocal
        if item.isFile { selectFiles(); return }
        if item.usesLocal || item.id.hasPrefix("local:") {
            run("刷新网易云缓存",canCancel:true) {
                let source = try? await Task.detached { try LocalNet.read().first { $0.id == item.id } }.value
                guard let source else {
                    throw BridgeError("未在最新缓存中找到原歌单。请在网易云中打开它并重新读取，或使用同一歌单的分享链接。")
                }
                try await self.process([.cached(source)])
            }
        } else { preview([.link(item.id,item.record.name)]) }
    }

    func login(_ apple: Bool) {
        let session = apple ? music : net
        session.show { [weak self] in
            guard let self, !self.busy else { return }
            if apple { self.checkApple() } else { self.readAccount() }
        }
    }

    func checkApple() {
        run("检查 Apple Music 连接") {
            self.connection = try await self.catalog.connect()
            if self.connection?.authorized != true { throw BridgeError("尚未登录，请在 Apple Music 账号窗口完成登录。") }
        }
    }

    func readAccount() {
        run("读取网易云歌单") {
            self.picked.removeAll()
            self.account = []
            self.account = try await NetSource.account(fetch: self.net.netease)
            if self.account.isEmpty { throw BridgeError("没有读到歌单，请检查登录账号。") }
        }
    }

    func selectFiles() {
        let picker = NSOpenPanel()
        picker.title = "选择歌单文件"
        picker.allowedContentTypes = [.commaSeparatedText,.tabSeparatedText,.plainText,.json]
        picker.allowsMultipleSelection = true
        picker.canChooseDirectories = false
        if picker.runModal() == .OK { files = picker.urls; page = .files }
    }

    func run(_ text: String, canCancel: Bool = false, _ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        working = text
        progress = nil
        problem = nil
        canStop = canCancel
        task = Task {
            defer { self.working = ""; self.canStop = false; self.task = nil; self.progress = nil }
            do { try await action() }
            catch is CancellationError { }
            catch { if !Task.isCancelled { self.problem = error.localizedDescription } }
        }
    }

    func cancel() {
        guard canStop else { return }
        canStop = false
        working = "正在停止匹配…"
        task?.cancel()
    }

    private func load(_ item: ImportItem) async throws -> SourcePlaylist {
        switch item {
        case .cached(let list):
            guard !list.name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
                throw BridgeError("请填写歌单名。")
            }
            return list
        case .link(let input,let label):
            var list = try await NetSource.load(input, fetch: net.netease)
            if let label { list.name = label }
            return list
        case .file(let url):
            let length = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard length <= 20 * 1024 * 1024 else { throw BridgeError("单个歌单文件不能超过 20 MB。") }
            return try NetSource.parse(String(contentsOf:url, encoding:.utf8), filename:url.lastPathComponent)
        }
    }

    func preview(_ sources: [ImportItem]) {
        guard !sources.isEmpty else { problem = "请先选择歌单。"; return }
        run("正在读取歌单", canCancel:true) {
            try await self.process(sources)
        }
    }

    private func process(_ sources: [ImportItem]) async throws {
        let loaded = try await match(sources)
        try Task.checkCancellation()
        previousSources = sources
        lists = loaded
        index = 0
        completed = false
        page = .review
    }

    func match(_ inputs: [ImportItem]) async throws -> [ReviewList] {
        guard let store else { throw BridgeError("同步记录不可用，请先检查本地文件。") }
        var previews = [ReviewList](), issues = [String]()
        let useLibrary = useLocal
        let selected = useLibrary ? local : catalog
        var region: String?
        for (position, input) in inputs.enumerated() {
            try Task.checkCancellation()
            working = "读取第 \(position+1) / \(inputs.count) 张歌单"
            progress = nil
            let list: SourcePlaylist
            do {
                list = try await load(input)
                if previews.contains(where: { $0.id == list.id }) { throw BridgeError("来源重复，已跳过。") }
            } catch {
                try Task.checkCancellation()
                issues.append("\(input.label) · \(error.localizedDescription)")
                continue
            }
            let saved = store.records[list.id]
            if let target = saved?.target, target.hasPrefix("local.") != useLibrary {
                let mode = target.hasPrefix("local.") ? "本机资料库" : "在线曲库"
                issues.append("\(list.name) 已绑定到\(mode)，请切换到原曲库后同步。")
                continue
            }
            if region == nil {
                working = useLibrary ? "读取本机“音乐”资料库" : "连接 Apple Music 曲库"
                let info = try await selected.connect()
                if useLibrary { showLibraryCount() } else { connection = info }
                region = info.region
            }
            guard let region else { throw BridgeError("未能确定曲库地区。") }
            var warnings = list.warnings
            if saved?.creating == true { warnings.append("上次创建结果未知，请核对是否已有同名歌单，再决定是否新建。") }
            if saved?.pending.isEmpty == false { warnings.append("上次有未核实的写入，请核对后手动选择。") }
            let rows = try await buildRows(list, region:region, saved:saved)
            previews.append(ReviewList(id:list.id,name:saved?.name ?? list.name,target:saved?.target,
                                       rows:rows,total:list.total,warnings:warnings))
        }
        guard !previews.isEmpty, let region else { throw BridgeError(issues.joined(separator:"\n")) }
        try Task.checkCancellation()
        localPreview = useLibrary
        errors = issues
        matchedRegion = region
        return previews
    }

    private func matchSong(_ source: Song, region:String) async throws -> ([Candidate],Bool) {
        if region == "local" {
            let songs: [Song]
            if let library = local as? LocalApple { songs = library.candidates(source) }
            else { songs = try await local.search(region,source.title) }
            let ranked = Matcher.rank(source,songs)
            return (Array(ranked.candidates.prefix(20)),ranked.automatic)
        }
        var songs = [Song]()
        for term in Matcher.terms(source).prefix(3) {
            try Task.checkCancellation()
            songs += try await catalog.search(region,term)
            let result = Matcher.rank(source,songs)
            if result.automatic { return (Array(result.candidates.prefix(12)),true) }
        }
        return (Array(Matcher.rank(source,songs).candidates.prefix(12)),false)
    }

    private func buildRows(_ source: SourcePlaylist, region:String, saved:SyncRecord?) async throws -> [MatchRow] {
        var rows = [MatchRow](), keys = Set<String>()
        for (index, track) in source.tracks.enumerated() {
            let key = sourceKey(track)
            var row = MatchRow(id:index,source:track,key:key)
            if saved?.done[key] != nil { row.locked = "已同步" }
            else if !keys.insert(key).inserted { row.locked = "重复" }
            rows.append(row)
        }
        // 每组最多三个并发检索；回填按原始序号，不按网络返回先后排序。
        let positions = rows.filter { $0.locked == nil }.map(\.id)
        for first in stride(from:0,to:positions.count,by:3) {
            try Task.checkCancellation()
            let end = min(first+3, positions.count)
            working = "\(source.name)　\(first) / \(positions.count) 首"
            progress = Double(first) / Double(positions.count)
            let batch = positions[first..<end].map { rows[$0] }
            await withTaskGroup(of:MatchRow.self) { group in
                for row in batch {
                    group.addTask { @MainActor in
                        var value = row
                        do {
                            let (options,auto) = try await self.matchSong(row.source,region:region)
                            value.options = options
                            if auto { value.automatic = options.first?.id }
                        } catch { value.issue = error.localizedDescription }
                        return value
                    }
                }
                for await result in group { rows[result.id] = result }
            }
            try Task.checkCancellation()
            if region != "local" && end < positions.count { try await Task.sleep(for: .milliseconds(100)) }
        }
        var known = Set(saved?.done.values.map { $0 } ?? [])
        for i in rows.indices where rows[i].locked == nil {
            if saved?.pending.contains(where: { $0.key == rows[i].key || $0.id == rows[i].options.first?.id }) == true {
                rows[i].issue = "上次未核实，请手动确认"
                rows[i].automatic = nil
            } else if let id = rows[i].automatic {
                if known.insert(id).inserted { rows[i].selected = id }
                else { rows[i].automatic = nil; rows[i].issue = "与其他曲目重复" }
            }
        }
        return rows
    }

    func find(_ term: String, source: Song) async throws -> [Candidate] {
        let tracks = try await active.search(matchedRegion,term)
        return Matcher.rank(source,tracks).candidates
    }

    func verifyAccount() async throws {
        let info = try await active.connect()
        if !localPreview { connection = info }
        guard info.authorized else { throw BridgeError("请先登录 Apple Music，然后再确认写入。") }
        guard info.region == matchedRegion else { throw BridgeError("当前账号地区和预览曲库不同，请重新匹配。") }
    }

    func prepare() {
        guard !completed, total > 0 else { return }
        run(localPreview ? "核对本机资料库" : "核对 Apple Music 账号") {
            try await self.verifyAccount()
            if let native = self.active as? LocalApple {
                try await native.preflight(Set(self.lists.flatMap { $0.items.map(\.id) }))
            }
            self.confirm = true
        }
    }

    func commit() {
        guard confirm, !completed, !busy, let store else { return }
        confirm = false
        let plans = lists.filter { $0.selectedCount > 0 }
        run("正在核对目标歌单") {
            try await self.verifyAccount()
            self.writing = true
            defer { self.writing = false; self.refreshHistory() }
            var lines = [String]()
            for (i,list) in plans.enumerated() {
                self.working = "写入并回读 · \(list.name)"
                self.progress = nil
                do {
                    let outcome = try await store.sync(id:list.id,name:list.name,target:list.target,items:list.items,
                                                       apple:self.active) { done, count in
                        self.progress = Double(done)/Double(max(count,1))
                    }
                    lines.append("\(list.name)　已核实新增 \(outcome.added) 首，跳过 \(outcome.skipped) 首。")
                } catch {
                    lines.append("\(list.name)　\(error.localizedDescription)")
                    if i+1 < plans.count { lines.append("另有 \(plans.count-i-1) 张歌单尚未处理。") }
                    break
                }
            }
            // 已经发起写入的预览不能直接重放，下一次必须重新读取记录。
            self.completed = true
            self.result = lines.joined(separator:"\n")
        }
    }

    func exportReport() {
        let save = NSSavePanel()
        save.nameFieldStringValue = "歌单桥-匹配报告.csv"
        save.allowedContentTypes = [.commaSeparatedText]
        guard save.runModal() == .OK, let url = save.url else { return }
        do { try reportData().write(to:url,options:.atomic) }
        catch { problem = error.localizedDescription }
    }

    func reportData() -> Data {
        func field(_ value: String) -> String {
            let first = value.trimmingCharacters(in:.whitespacesAndNewlines).first
            // 歌名和艺人来自外部，避免表格软件将它们当作公式。
            let prefix = first.map { "=+-@".contains($0) ? "'" : "" } ?? ""
            return "\"" + prefix + value.replacingOccurrences(of:"\"",with:"\"\"") + "\""
        }
        var lines = ["来源歌单,歌名,歌手,专辑,匹配情况,是否选择,Apple 歌名,Apple 歌手,Apple 曲目 ID,说明"]
        for list in lists {
            for row in list.rows {
                let option = row.display
                let fields = [list.name,row.source.title,row.source.artist,row.source.album,row.status,
                              row.selected == nil ? "否":"是",option?.song.title ?? "",option?.song.artist ?? "",
                              option?.id ?? "",row.issue ?? option?.reason ?? ""]
                lines.append(fields.map(field).joined(separator:","))
            }
        }
        return Data(("\u{FEFF}" + lines.joined(separator:"\r\n")).utf8)
    }
}
