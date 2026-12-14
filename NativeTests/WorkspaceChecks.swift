import SwiftUI

@MainActor private final class MemoryCatalog: Catalog {
    var ids = [String]()
    var region = "cn"
    func connect() async throws -> Connection { Connection(region:region,authorized:true) }
    func search(_ region:String,_ term:String) async throws -> [Song] {
        let titles = ["遇见","绿光","天黑黑","风筝"]
        return titles.enumerated().compactMap { offset,title -> Song? in
            guard term.contains(title) else { return nil }
            return Song(id:String(offset+1),title:title,artist:"孙燕姿",album:"测试专辑",durationMs:180000)
        }
    }
    func create(_ name:String) async throws -> String { "p.sample" }
    func read(_ id:String) async throws -> Set<String> { Set(ids) }
    func append(_ id:String,_ values:[String]) async throws { ids += values }
}

@MainActor func workspaceChecks() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let api = MemoryCatalog()
    let model = Workspace(folder:folder,isolated:true,testCatalog:api)
    let screen = NSHostingView(rootView:MainView(vm:model))
    let window = NSWindow(contentRect:NSRect(x:0,y:0,width:1070,height:690),
                          styleMask:[.titled,.resizable,.closable],backing:.buffered,defer:false)
    window.isReleasedWhenClosed = false
    window.contentView = screen
    window.setContentSize(NSSize(width:1070,height:690))
    window.center()
    window.orderFront(nil)
    defer { window.close() }
    func waitForView(_ title:String) async throws {
        for _ in 0..<100 where model.busy { try await Task.sleep(for:.milliseconds(25)) }
        try await Task.sleep(for:.milliseconds(400))
        precondition(!model.busy && model.problem == nil,model.problem ?? "任务超时")
        if let path = ProcessInfo.processInfo.environment["BRIDGE_RENDER"] {
            let view = window.attachedSheet?.contentView ?? screen
            let bounds = view.bounds
            if let bitmap = view.bitmapImageRepForCachingDisplay(in:bounds) {
                view.cacheDisplay(in:bounds,to:bitmap)
                try bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:path).appendingPathComponent(title+".png"))
            }
        }
    }
    try await waitForView("main")
    let file = folder.appendingPathComponent("测试歌单.txt")
    let text = "遇见 - 孙燕姿\n绿光 - 孙燕姿\n天黑黑 - 孙燕姿\n风筝 - 未知"
    try Data(text.utf8).write(to:file)
    model.files = [file]
    model.page = .files
    try await waitForView("files")
    model.preview([.file(file)])
    try await waitForView("review")
    precondition(model.total == 3 && model.page == .review)
    precondition(String(decoding:model.reportData(),as:UTF8.self).contains("风筝"))
    model.prepare()
    try await waitForView("confirm")
    precondition(model.confirm && api.ids.isEmpty && window.attachedSheet != nil)
    model.commit()
    try await waitForView("result")
    precondition(api.ids == ["1","2","3"] && model.completed && model.history.count == 1)
    model.result = nil
    model.preview([.file(file)])
    try await waitForView("repeat")
    precondition(model.total == 0 && api.ids == ["1","2","3"])
    api.region = "us"
    do { try await model.verifyAccount(); preconditionFailure("跨区时必须重新匹配") }
    catch let error as BridgeError { precondition(error.localizedDescription.contains("地区")) }
}

// 在同一次测试中切换两个曲库，确认缓存读取不会隐式发起网络请求或改绑。
@MainActor private final class SampleLocalCatalog: Catalog {
    let localLibrary = true
    var writes = [String]()
    func connect() async throws -> Connection { Connection(region:"local",authorized:true) }
    func search(_ region:String, _ term:String) async throws -> [Song] {
        precondition(region == "local")
        return [Song(id:"1234567890ABCDEF",title:"测试单曲",artist:"测试艺人",album:"",durationMs:0)]
    }
    func create(_ name:String) async throws -> String { "local.ABCDEF1234567890" }
    func read(_ id:String) async throws -> Set<String> { Set(writes) }
    func append(_ id:String, _ ids:[String]) async throws { writes += ids }
}

@MainActor func localWorkspaceChecks() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let apple = SampleLocalCatalog(), remote = MemoryCatalog()
    let model = Workspace(folder:folder,isolated:true,testCatalog:remote,testLocal:apple)
    let record = SourcePlaylist(id:"42",name:"示例",tracks:[
        Song(id:"51",title:"测试单曲",artist:"测试艺人",album:"",durationMs:0)
    ],total:1,warnings:[])
    let items: [ImportItem] = [.cached(record)]
    func waitForTask() async throws {
        for _ in 0..<500 where model.busy { try await Task.sleep(for:.milliseconds(10)) }
        guard !model.busy, model.problem == nil else { throw BridgeError(model.problem ?? "模拟同步超时") }
    }
    model.preview(items)
    try await waitForTask()
    precondition(model.localPreview && model.canRetryOnline && model.total == 1)
    model.prepare()
    try await waitForTask()
    precondition(model.confirm && apple.writes.isEmpty)
    model.commit()
    try await waitForTask()
    precondition(apple.writes == ["1234567890ABCDEF"] && remote.ids.isEmpty)
    let reopened = Workspace(folder:folder,isolated:true,testCatalog:remote,testLocal:apple)
    let second = try await reopened.match(items)
    precondition(second.first?.selectedCount == 0 && reopened.history.first?.usesLocal == true)
    reopened.useLocal = false
    do { _ = try await reopened.match(items); preconditionFailure("已绑定的本机歌单不能误写到云端") }
    catch let error as BridgeError { precondition(error.localizedDescription.contains("本机资料库")) }
}
