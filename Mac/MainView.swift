import SwiftUI

extension Color {
    static let pine = Color(red:0.10,green:0.48,blue:0.43)
}

struct MainView: View {
    @ObservedObject var vm: Workspace

    var body: some View {
        NavigationSplitView {
            VStack(spacing:0) {
                HStack(spacing:9) {
                    Image(nsImage:NSApplication.shared.applicationIconImage).resizable().frame(width:44,height:44)
                    Text("歌单桥").font(.title2.bold())
                    Spacer()
                }.padding(.horizontal,14).padding(.vertical,14)
                List(selection:Binding<Destination?>(get:{vm.page},set:{ if let value = $0 { vm.page = value } })) {
                    Section("导入歌单") {
                        nav(.cache)
                        nav(.links)
                        nav(.cloud)
                        nav(.files)
                    }
                    Section("资料库") {
                        if !vm.lists.isEmpty { nav(.review) }
                        nav(.history)
                    }
                }.listStyle(.sidebar)
                Divider()
                Button { vm.login(true) } label: {
                    HStack(spacing:10) {
                        Image(systemName:"music.note").font(.title3.bold()).foregroundStyle(.white)
                            .frame(width:30,height:30).background(.pink.gradient,in:RoundedRectangle(cornerRadius:8))
                        VStack(alignment:.leading,spacing:2) {
                            Text("在线 Apple Music").fontWeight(.semibold)
                            Text(vm.connection?.authorized == true ? "已连接 · " + (vm.connection?.region.uppercased() ?? "") : "登录账号")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName:"chevron.right").foregroundStyle(.secondary).font(.caption)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).padding(18)
            }.navigationSplitViewColumnWidth(min:185,ideal:212,max:265)
        } detail: {
            Group {
                switch vm.page {
                case .history: HistoryView(vm:vm)
                case .review: ReviewView(vm:vm)
                default: ImportView(vm:vm)
                }
            }
            .navigationTitle(vm.page.rawValue)
            .toolbar {
                if !vm.lists.isEmpty {
                    Button { vm.exportReport() } label:{Label("导出匹配报告",systemImage:"square.and.arrow.up")}
                        .help("导出匹配报告")
                }
                Button { vm.checkApple() } label: {Label("检查 Apple Music 连接",systemImage:"arrow.clockwise")}
                    .help("检查 Apple Music 连接")
            }
        }
        .tint(.pine)
        .disabled(vm.busy)
        .overlay {
            if vm.busy {
                ZStack {
                    Color.black.opacity(0.15).ignoresSafeArea()
                    VStack(spacing:18) {
                        if let progress = vm.progress {
                            ProgressView(value:progress).progressViewStyle(.linear)
                        } else { ProgressView().controlSize(.small) }
                        Text(vm.working).font(.headline).lineLimit(3)
                        if vm.canStop { Button("取消匹配") { vm.cancel() }.keyboardShortcut(.cancelAction) }
                    }.padding(30).frame(width:360).background(.regularMaterial,in:RoundedRectangle(cornerRadius:20))
                        .shadow(color:.black.opacity(0.1),radius:20,y:6)
                }
            }
        }
        .alert("歌单桥",isPresented:Binding(get:{vm.problem != nil},set:{if !$0 {vm.problem=nil}})) {
            Button("好",role:.cancel) {}
        } message:{Text(vm.problem ?? "")}
        .sheet(isPresented:$vm.confirm) { Confirmation(vm:vm) }
        .sheet(isPresented:Binding(get:{vm.result != nil},set:{if !$0 {vm.result=nil}})) {
            VStack(alignment:.leading,spacing:18) {
                Text("同步结果").font(.title2.bold())
                ScrollView { Text(vm.result ?? "").textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading) }
                HStack {
                    Button("导出匹配报告…") { vm.exportReport() }
                    Spacer()
                    Button("查看同步记录") {vm.page = .history; vm.result = nil}.keyboardShortcut(.defaultAction)
                }
            }.padding(24).frame(width:520,height:320)
        }
    }

    private func nav(_ item:Destination) -> some View {
        Label(item.rawValue,systemImage:item.symbol).tag(item).padding(.vertical,5)
    }
}

struct ImportView: View {
    @ObservedObject var vm: Workspace
    @State private var search = ""
    var inputs: [ImportItem] {
        switch vm.page {
        case .cache: return vm.cached.filter { vm.selectedCache.contains($0.id) }.map { .cached($0) }
        case .cloud: return vm.chosen.map { .link($0.id,$0.name) }
        case .files: return vm.files.map { .file($0) }
        default: return vm.links.split(whereSeparator:\.isNewline).map { $0.trimmingCharacters(in:.whitespaces) }
            .filter { !$0.isEmpty }.map { .link($0) }
        }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:20) {
            HStack(spacing:16) {
                Image(systemName:"music.note.list").font(.system(size:26,weight:.medium))
                    .foregroundStyle(.white).frame(width:56,height:56)
                    .background(Color.pine.gradient,in:RoundedRectangle(cornerRadius:15))
                VStack(alignment:.leading,spacing:6) {
                    Text("网易云音乐  →  Apple Music").font(.system(size:23,weight:.bold))
                    Text("首次迁移会新建歌单。之后检查更新时，只追加新歌。").foregroundStyle(.secondary)
                }
            }
            Divider()
            switch vm.page {
            case .cache: localCache
            case .cloud: account
            case .files: files
            default: links
            }
            Divider()
            VStack(alignment:.leading,spacing:7) {
                HStack {
                    Picker("目标曲库", selection:$vm.useLocal) {
                        Text("本机资料库").tag(true)
                        Text("在线 Apple Music").tag(false)
                    }.pickerStyle(.segmented).frame(maxWidth:360)
                    Spacer()
                    if vm.useLocal {
                        Button(vm.localSummary.isEmpty ? "读取本机音乐…" : "刷新本机音乐") { vm.readLocalMusic() }
                    } else {
                        Button("登录 Apple Music…") { vm.login(true) }
                    }
                }
                Text(vm.useLocal ? (vm.localSummary.isEmpty ? "仅匹配“音乐”已有歌曲。首次使用需要允许自动化控制。" : vm.localSummary) :
                     "将歌名和艺人发给 Apple Music 检索，可匹配尚未收藏的歌曲。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Text("已选 \(inputs.count) 张歌单").foregroundStyle(.secondary)
                Spacer()
                Button {vm.preview(inputs)} label: {
                    HStack {Text("匹配歌曲"); Image(systemName:"arrow.right")}
                        .padding(.horizontal,10)
                }.buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
                    .disabled(inputs.isEmpty || vm.store == nil)
            }
        }.padding(30)
    }

    private var localCache: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text("网易云本地歌单").font(.headline)
                Spacer()
                if !vm.cached.isEmpty {
                    Button("全选") { vm.selectedCache = Set(vm.cached.map(\.id)) }
                    Button("清空") { vm.selectedCache = [] }
                }
                Button(vm.cached.isEmpty ? "读取本地歌单" : "刷新缓存") { vm.readCached() }
            }
            if vm.cached.isEmpty {
                ContentUnavailableView("读取 Mac 上的网易云歌单",systemImage:"internaldrive",
                    description:Text("先在网易云音乐中打开要迁移的歌单，再点「读取本地歌单」。\n只读本机已有缓存，无需重新登录。"))
            } else {
                List($vm.cached) { $list in
                    HStack {
                        Toggle("选择",isOn:Binding(get:{vm.selectedCache.contains(list.id)}, set:{ checked in
                            if checked { vm.selectedCache.insert(list.id) } else { vm.selectedCache.remove(list.id) }
                        })).toggleStyle(.checkbox).labelsHidden()
                        VStack(alignment:.leading,spacing:3) {
                            TextField("新建歌单名称",text:$list.name).textFieldStyle(.plain).fontWeight(.medium)
                            Text(list.tracks.prefix(3).map(\.title).joined(separator:" · "))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if let warning = list.warnings.first {
                            Image(systemName:"info.circle").foregroundStyle(.orange).help(warning)
                        }
                        Text("\(list.tracks.count) / \(list.total) 首").monospacedDigit()
                    }.padding(.vertical,5)
                }.listStyle(.inset)
                Text("缓存可能不完整，歌单名可编辑。缺少的歌单可通过分享链接或网易云账号读取。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var links: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text("歌单分享链接或 ID").font(.headline)
                Spacer()
                Button("清空") { vm.links = "" }.buttonStyle(.link).disabled(vm.links.isEmpty)
                Button { if let s = NSPasteboard.general.string(forType:.string) {
                    vm.links += (vm.links.isEmpty || vm.links.hasSuffix("\n") ? "" : "\n") + s
                }} label: {Label("粘贴",systemImage:"doc.on.clipboard")}
            }
            ZStack(alignment:.topLeading) {
                TextEditor(text:$vm.links).scrollContentBackground(.hidden).font(.body).padding(10)
                    .accessibilityLabel("网易云歌单链接")
                if vm.links.isEmpty {
                    Text("在这里粘贴网易云分享内容，每行一张歌单").foregroundStyle(.tertiary)
                        .padding(.horizontal,15).padding(.vertical,11).allowsHitTesting(false)
                }
            }.background(Color(nsColor:.textBackgroundColor),in:RoundedRectangle(cornerRadius:12))
                .overlay(RoundedRectangle(cornerRadius:12).stroke(.quaternary))
            Label("在网易云歌单中选择「分享 → 复制链接」。私密歌单请通过左侧的网易云账号读取。",systemImage:"info.circle")
                .foregroundStyle(.secondary).font(.callout)
        }
    }

    private var account: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Button("登录网易云音乐…") {vm.login(false)}
                Button("读取我的歌单") {vm.readAccount()}
                Spacer()
                if !vm.account.isEmpty {
                    Button("全选") {vm.picked = Set(vm.account.filter{$0.total > 0}.map(\.id))}
                    Button("清空") {vm.picked = []}
                }
            }
            if vm.account.isEmpty {
                ContentUnavailableView("从网易云账号导入",systemImage:"person.crop.circle",
                    description:Text("在网易云官网扫码登录，再选择「我喜欢的音乐」、创建或收藏的歌单。"))
            } else {
                TextField("搜索歌单",text:$search).textFieldStyle(.roundedBorder)
                List(vm.account.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { list in
                    HStack {
                        Toggle(list.name,isOn:Binding(get:{vm.picked.contains(list.id)},set:{ yes in
                            if yes { vm.picked.insert(list.id) } else { vm.picked.remove(list.id) }
                        })).toggleStyle(.checkbox).disabled(list.total == 0)
                        Spacer()
                        Text(list.group).foregroundStyle(.secondary)
                        Text("\(list.total) 首").monospacedDigit().frame(width:80,alignment:.trailing)
                    }.padding(.vertical,5)
                }.listStyle(.inset)
            }
        }
    }

    private var files: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text("本地歌单").font(.headline)
                Spacer()
                Button("选择文件…") {vm.selectFiles()}
            }
            if vm.files.isEmpty {
                ContentUnavailableView("将歌单文件拖到这里",systemImage:"square.and.arrow.down",
                    description:Text("支持 CSV、TSV、TXT 和 JSON。纯文本每行填写「歌名 - 歌手」。"))
            } else {
                List(vm.files,id:\.self) { url in
                    HStack {
                        Label(url.lastPathComponent,systemImage:"doc.text")
                        Spacer()
                        Button("移除") {vm.files.removeAll{$0 == url}}.buttonStyle(.link)
                    }.padding(.vertical,5)
                }
            }
            Text("重新导入同名文件会沿用原歌单。不同歌单请使用不同的文件名。").foregroundStyle(.secondary)
        }.dropDestination(for:URL.self) { urls,_ in
            let valid = urls.filter { $0.isFileURL && ["csv","txt","json","tsv"].contains($0.pathExtension.lowercased()) }
            guard !valid.isEmpty else { return false }
            vm.files = valid
            return true
        }
    }
}

struct HistoryView: View {
    @ObservedObject var vm: Workspace
    var body: some View {
        if vm.history.isEmpty {
            ContentUnavailableView("还没有同步记录",systemImage:"clock.arrow.circlepath",
                description:Text("迁移完成后，你可以在这里检查哪些歌单有新歌。"))
        } else {
            VStack(alignment:.leading,spacing:16) {
                HStack {
                    Text("已迁移歌单").font(.title2.bold())
                    Spacer()
                    let online = vm.history.filter { !$0.isFile && !$0.usesLocal && !$0.id.hasPrefix("local:") }
                    Button("检查全部在线歌单") {vm.useLocal = false; vm.preview(online.map { .link($0.id,$0.record.name) })}.disabled(online.isEmpty)
                }
                List(vm.history) { item in
                    HStack(spacing:12) {
                        Image(systemName:item.isFile ? "doc.text":"music.note.list").font(.title2).foregroundStyle(Color.pine)
                        VStack(alignment:.leading,spacing:4) {
                            Text(item.record.name).fontWeight(.medium)
                            Text("\(Set(item.record.done.values).count) 首已记录").foregroundStyle(.secondary)
                        }
                        Text(item.usesLocal ? "本机" : "在线").foregroundStyle(.secondary)
                        if item.record.creating == true || !item.record.pending.isEmpty {
                            Text("待核实").foregroundStyle(.orange)
                        }
                        Spacer()
                        Button(item.isFile ? "选择同名文件…" : "检查更新") {
                            vm.reviewHistory(item)
                        }
                    }.padding(.vertical,8)
                }
                Text("手动添加的曲目会保留，已同步后手动删除的歌曲不会自动补回。").foregroundStyle(.secondary)
            }.padding(24)
        }
    }
}
