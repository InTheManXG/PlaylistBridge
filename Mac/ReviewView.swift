import SwiftUI

struct ReviewView: View {
    @ObservedObject var vm: Workspace
    @State private var switchOnline = false
    @State private var filter = 0
    @State private var search = ""
    @State private var editing: MatchRow?

    var body: some View {
        if vm.lists.indices.contains(vm.index) {
            let list = vm.lists[vm.index]
            VStack(spacing:14) {
                HStack {
                    Picker("歌单",selection:$vm.index) {
                        ForEach(vm.lists.indices,id:\.self) { i in
                            Text("\(vm.lists[i].name) · \(vm.lists[i].target == nil ? "新建" : "追加")").tag(i)
                        }
                    }.labelsHidden().frame(maxWidth:360)
                    Spacer()
                    Text("已读取 \(list.rows.count) / \(list.total)　已选 \(list.selectedCount) 首")
                        .foregroundStyle(.secondary)
                }
                if vm.localPreview {
                    HStack {
                        Text("当前只匹配本机“音乐”已有歌曲。").foregroundStyle(.secondary)
                        Spacer()
                        if vm.canRetryOnline {
                            Button("改用在线曲库重新匹配…") { switchOnline = true }
                        }
                    }.confirmationDialog("重新匹配会替换当前选曲，并向 Apple Music 发送歌名和艺人。",isPresented:$switchOnline,titleVisibility:.visible) {
                        Button("联网重新匹配") { vm.retryOnline() }
                        Button("取消", role:.cancel) {}
                    }
                } else if vm.connection?.authorized != true {
                    HStack {
                        Text("当前使用公开曲库预览，写入前请登录。").foregroundStyle(.secondary)
                        Spacer()
                        Button("登录 Apple Music…") { vm.login(true) }
                    }
                }
                if !(list.warnings + vm.errors).isEmpty {
                    DisclosureGroup("有 \(list.warnings.count+vm.errors.count) 条导入提示") {
                        ScrollView { Text((list.warnings+vm.errors).joined(separator:"\n")).textSelection(.enabled) }
                            .frame(maxHeight:76)
                    }.foregroundStyle(.orange)
                }
                HStack {
                    Picker("筛选",selection:$filter) {
                        Text("全部").tag(0)
                        Text("已选").tag(1)
                        Text("待处理").tag(2)
                        Text("已同步或重复").tag(3)
                    }.pickerStyle(.segmented).labelsHidden().frame(width:340)
                    Spacer()
                    TextField("歌名或歌手",text:$search).textFieldStyle(.roundedBorder).frame(maxWidth:190)
                    Menu("选择") {
                        Button("恢复本单自动选择") { reset(true) }
                        Button("取消本单选择") { reset(false) }
                    }.fixedSize().disabled(vm.completed)
                }
                results(list)
                HStack {
                    Text("\(vm.lists.filter { $0.selectedCount > 0 }.count) 张歌单 · 共选 \(vm.total) 首").fontWeight(.medium)
                    Spacer()
                    if vm.completed {
                        Button("查看同步记录") { vm.page = .history }
                    } else {
                        Button("检查并写入…") {vm.prepare()}.disabled(vm.total == 0)
                            .buttonStyle(.borderedProminent).controlSize(.large)
                    }
                }
            }.padding(20)
            .onChange(of:vm.index) { _,_ in filter = 0; search = "" }
            .sheet(item:$editing) { row in
                CandidateView(vm:vm,row:row) { selection in
                    if let option = selection, !vm.lists[vm.index].rows[row.id].options.contains(where:{$0.id == option.id}) {
                        vm.lists[vm.index].rows[row.id].options.insert(option,at:0)
                    }
                    vm.lists[vm.index].rows[row.id].selected = selection?.id
                }
            }
        }
    }

    func reset(_ useAuto: Bool) {
        var current = vm.lists[vm.index]
        for i in current.rows.indices { current.rows[i].selected = useAuto ? current.rows[i].automatic : nil }
        vm.lists[vm.index] = current
    }

    func results(_ list: ReviewList) -> some View {
        let matches = list.rows.filter { row in
            if filter == 1 && row.selected == nil { return false }
            if filter == 2 && (row.selected != nil || row.locked != nil) { return false }
            if filter == 3 && row.locked == nil { return false }
            return search.isEmpty || (row.source.title + " " + row.source.artist).localizedCaseInsensitiveContains(search)
        }
        return Table(matches) {
            TableColumn("选用") { row in
                Toggle("选用",isOn:Binding(get:{row.selected != nil},set:{ yes in
                    vm.lists[vm.index].rows[row.id].selected = yes ? row.display?.id : nil
                })).labelsHidden().toggleStyle(.checkbox).disabled(row.display == nil || row.locked != nil || vm.completed)
            }.width(36)
            TableColumn("网易云音乐") { row in SongLabel(song:row.source) }
            TableColumn("Apple Music") { row in
                if let song = row.display?.song { SongLabel(song:song) } else { Text("—").foregroundStyle(.secondary) }
            }
            TableColumn("匹配情况") { row in
                VStack(alignment:.leading,spacing:3) {
                    Text(row.status).foregroundStyle(row.selected != nil ? Color.pine : .secondary)
                    if let reason = row.issue ?? row.display?.reason, row.selected == nil {
                        Text(reason).lineLimit(1).font(.caption).foregroundStyle(.secondary).help(reason)
                    }
                }
            }.width(min:90,ideal:125,max:160)
            TableColumn("版本") { row in
                Button("选择…") {editing = row}.buttonStyle(.link).disabled(row.locked != nil || vm.completed)
            }.width(55)
        }.id(vm.index)
    }
}

struct SongLabel: View {
    let song: Song
    var body: some View {
        VStack(alignment:.leading,spacing:3) {
            Text(song.title).fontWeight(.medium)
            Text(song.subtitle).foregroundStyle(.secondary).font(.caption)
        }.lineLimit(1).padding(.vertical,5).help(song.title + "\n" + song.subtitle)
    }
}

struct CandidateView: View {
    @ObservedObject var vm: Workspace
    let row: MatchRow
    let choose: (Candidate?) -> Void
    @Environment(\.dismiss) var dismiss
    @State private var term = ""
    @State private var candidates = [Candidate]()
    @State private var note = ""
    @State private var loading = false

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Text(vm.localPreview ? "选择本机歌曲" : "选择 Apple Music 版本").font(.title2.bold())
            SongLabel(song:row.source)
            HStack {
                TextField("更换歌名或艺人",text:$term).textFieldStyle(.roundedBorder).onSubmit { find() }
                Button("重新搜索") { find() }.disabled(term.isEmpty || loading)
            }
            if loading { ProgressView().controlSize(.small) }
            if !note.isEmpty {Text(note).foregroundStyle(.secondary)}
            List(candidates) { item in
                HStack {
                    VStack(alignment:.leading) {
                        SongLabel(song:item.song)
                        Text(item.reason).foregroundStyle(.secondary).font(.caption)
                    }
                    Spacer()
                    Button(item.id == row.selected ? "已选择" : "选用") { choose(item); dismiss() }
                }.padding(.vertical,5)
            }
            HStack {
                Button("跳过这首") {choose(nil); dismiss()}
                Spacer()
                Button("取消") {dismiss()}.keyboardShortcut(.cancelAction)
            }
        }.padding(24).frame(width:580,height:510)
            .onAppear {term = row.source.title + " " + row.source.artist; candidates = row.options; note = row.issue ?? ""}
    }

    func find() {
        guard !loading,!term.trimmingCharacters(in:.whitespaces).isEmpty else { return }
        loading = true
        Task {
            defer { loading = false }
            do {
                candidates = try await vm.find(term,source:row.source)
                note = candidates.isEmpty ? "没有找到版本，请更换关键词。" : ""
            } catch { note = error.localizedDescription }
        }
    }
}

struct Confirmation: View {
    @ObservedObject var vm: Workspace
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            Text(vm.localPreview ? "确认写入本机“音乐”？" : "确认写入 Apple Music？").font(.title2.bold())
            Text(vm.localPreview ? "将在本机资料库写入，已开启同步资料库时可能同步至其他设备。" : "当前账号地区 \(vm.connection?.region.uppercased() ?? "") · 本次选择 \(vm.total) 首")
            List(vm.lists.filter { $0.selectedCount > 0 }) { list in
                VStack(alignment:.leading) {
                    HStack {
                        Text(list.name).fontWeight(.medium)
                        Spacer()
                        Text("\(list.target == nil ? "新建" : "追加") · \(list.selectedCount) 首")
                    }
                    ForEach(list.warnings,id:\.self) { warning in Text(warning).foregroundStyle(.orange) }
                }.padding(.vertical,5)
            }
            Text("仅追加选中的歌曲，已存在的版本会跳过。请保持应用打开，等待写入结果核实。")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("返回检查") { vm.confirm = false }.keyboardShortcut(.cancelAction)
                Button("确认写入") { vm.commit() }.buttonStyle(.borderedProminent)
            }
        }.padding(24).frame(width:520,height:390)
    }
}
