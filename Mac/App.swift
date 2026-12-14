import SwiftUI

@MainActor final class Delegate: NSObject, NSApplicationDelegate {
    weak var model: Workspace?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender:NSApplication) -> NSApplication.TerminateReply {
        guard model?.writing == true else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "仍在写入 Apple Music"
        alert.informativeText = "建议等待曲目回读完成。现在退出，下一次同步需要核实上次写入。"
        alert.addButton(withTitle:"继续等待")
        alert.addButton(withTitle:"退出")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }
}

@main struct BridgeApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    @StateObject private var model = Workspace()
    @StateObject private var updates = UpdateCenter()
    @AppStorage("automaticUpdateCheck") private var automaticUpdates = false
    @Environment(\.scenePhase) var phase
    var body: some Scene {
        Window("歌单桥", id:"main") {
            MainView(vm:model)
                .frame(minWidth:930,minHeight:600)
                .onAppear { delegate.model = model; updates.checkIfDue() }
                .onChange(of: phase) { _, value in if value == .active { updates.checkIfDue() } }
        }
        .defaultSize(width:1070,height:690)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button(updates.checking ? "正在检查更新…" : "检查更新…") { updates.check() }
                    .disabled(updates.checking || model.writing)
                Toggle("每天自动检查更新", isOn: $automaticUpdates)
                Divider()
            }
            CommandGroup(replacing:.newItem) {
                Button("导入歌单文件…") { model.selectFiles() }
                    .keyboardShortcut("o").disabled(model.busy)
                Button("导出匹配报告…") { model.exportReport() }
                    .keyboardShortcut("e").disabled(model.busy || model.lists.isEmpty)
            }
            CommandMenu("账号") {
                Button("读取网易云本地歌单") { model.readCached() }.disabled(model.busy)
                Button("读取本机音乐资料库") { model.readLocalMusic() }.disabled(model.busy)
                Divider()
                Button("网易云音乐…") { model.login(false) }
                Button("Apple Music…") { model.login(true) }
                Button("检查 Apple Music 连接") { model.checkApple() }
            }
        }
    }
}
