import AppKit
import Combine
import CoreServices
import CryptoKit
import Foundation

// 只比较稳定版本。GitHub 的 v 前缀和 SemVer 构建元数据不改变版本优先级。
struct UpdateVersion: Comparable {
    let number: String

    init?(_ tag: String) {
        let value = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let pattern = #"\A(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\z"#
        guard value.utf8.count <= 96, value.range(of: pattern, options: .regularExpression) != nil else { return nil }
        number = String(value.prefix { $0 != "+" })
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        // 按段比较数字长度和字典序，不让超长版本号在转为整数时溢出。
        for (a, b) in zip(lhs.number.split(separator: "."), rhs.number.split(separator: ".")) where a != b {
            return a.count == b.count ? a < b : a.count < b.count
        }
        return false
    }
}

struct UpdateRelease: Decodable {
    struct Asset: Decodable {
        let name: String
        let size: Int
        let digest: String?
        let browser_download_url: String
    }

    let tag_name: String
    let prerelease: Bool
    let draft: Bool
    let body: String?
    let assets: [Asset]
    var version: UpdateVersion? { draft || prerelease ? nil : UpdateVersion(tag_name) }
}

struct UpdateFeed {
    static let repository = "InTheManXG/PlaylistBridge"
    let latest: URL
    let page: URL

    init?(repository: String?) {
        guard repository == Self.repository,
              let latest = URL(string: "https://api.github.com/repos/\(Self.repository)/releases/latest"),
              let page = URL(string: "https://github.com/\(Self.repository)/releases/latest") else { return nil }
        self.latest = latest
        self.page = page
    }

    func currentRelease() async throws -> UpdateRelease {
        let data = try await UpdateRequest.fetch(latest, maximum: 1_048_576)
        return try JSONDecoder().decode(UpdateRelease.self, from: data)
    }

    // 只接受本仓库、本标签的固定文件名。缺少 GitHub 提供的摘要时仅展示发布页。
    func installer(_ release: UpdateRelease) -> UpdateInstaller? {
        guard let version = release.version else { return nil }
        let name = "PlaylistBridge-\(version.number)-arm64.dmg"
        let matches = release.assets.filter { $0.name == name }
        let expected = "https://github.com/\(Self.repository)/releases/download/\(release.tag_name)/\(name)"
        guard matches.count == 1, let asset = matches.first,
              asset.browser_download_url == expected, let url = URL(string: expected),
              (513...67_108_864).contains(asset.size), let digest = asset.digest,
              digest.range(of: #"\Asha256:[a-fA-F0-9]{64}\z"#, options: .regularExpression) != nil
        else { return nil }
        return UpdateInstaller(url: url, size: asset.size, hash: String(digest.dropFirst(7)).lowercased())
    }
}

struct UpdateInstaller {
    let url: URL
    let size: Int
    let hash: String

    func verify(_ data: Data) throws {
        guard data.count == size, data.count > 512 else { throw BridgeError("安装包大小不符，已停止打开。") }
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard actual == hash else { throw BridgeError("安装包的 SHA-256 校验失败，已停止打开。") }
        // 构建流程生成的是 UDIF 镜像，尾部 512 字节应包含 koly 标识、版本和头部长度。
        guard data.suffix(512).starts(with: [0x6B, 0x6F, 0x6C, 0x79, 0, 0, 0, 4, 0, 0, 2, 0]) else {
            throw BridgeError("文件不是预期的 macOS 磁盘映像，已停止打开。")
        }
    }

    func verifiedBytes() async throws -> Data {
        let bytes = try await UpdateRequest.fetch(url, maximum: size, allowAssets: true)
        try verify(bytes)
        return bytes
    }

    func download(origin: URL) async throws -> URL {
        let data = try await verifiedBytes()
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: directory) }
        var file = directory.appendingPathComponent(url.lastPathComponent)
        try data.write(to: file, options: .withoutOverwriting)

        // 自己写入的网络数据不会自动继承浏览器隔离信息。先标记并检查，再移入下载目录。
        var flags = URLResourceValues()
        flags.quarantineProperties = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload,
            kLSQuarantineOriginURLKey as String: origin,
            kLSQuarantineDataURLKey as String: url
        ]
        try file.setResourceValues(flags)
        let downloads = try fm.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var destination = downloads.appendingPathComponent(url.lastPathComponent)
        if fm.fileExists(atPath: destination.path) {
            let base = url.deletingPathExtension().lastPathComponent
            destination = downloads.appendingPathComponent("\(base)-\(UUID().uuidString.prefix(8)).dmg")
        }
        try fm.moveItem(at: file, to: destination)
        guard try destination.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil else {
            throw BridgeError("无法确认 macOS 的下载隔离标记，已停止打开。")
        }
        return destination
    }
}

private final class UpdateRequest: NSObject, URLSessionTaskDelegate {
    let allowAssets: Bool
    init(allowAssets: Bool) { self.allowAssets = allowAssets }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let allowed = allowAssets && request.url.map(UpdateFeed.isAssetRedirect) == true
        completionHandler(allowed ? request : nil)
    }

    static func fetch(_ url: URL, maximum: Int, allowAssets: Bool = false) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = allowAssets ? 180 : 30
        let session = URLSession(configuration: config, delegate: UpdateRequest(allowAssets: allowAssets), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("PlaylistBridge-macOS", forHTTPHeaderField: "User-Agent")
        request.setValue(allowAssets ? "application/octet-stream" : "application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, let actual = http.url,
              actual == url || (allowAssets && UpdateFeed.isAssetRedirect(actual)) else {
            throw BridgeError("GitHub 没有返回可用的发布信息或安装包，请稍后重试。")
        }
        // 不依赖 Content-Length，分块传输和自动解压后的实际字节也要受限。
        var result = Data()
        for try await byte in bytes {
            guard result.count < maximum else { throw BridgeError("下载内容超出预期大小，已停止。") }
            result.append(byte)
        }
        return result
    }
}

extension UpdateFeed {
    static func isAssetRedirect(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
              let host = url.host, ["release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(host)
        else { return false }
        return url.path.hasPrefix("/github-production-release-asset/") ||
               url.path.hasPrefix("/github-production-release-asset-2e65be/")
    }
}

@MainActor final class UpdateCenter: ObservableObject {
    @Published private(set) var checking = false
    private let checkedAtKey = "lastUpdateCheck"

    func checkIfDue() {
        let settings = UserDefaults.standard
        guard settings.bool(forKey: "automaticUpdateCheck") else { return }
        if let last = settings.object(forKey: checkedAtKey) as? Date,
           (0..<86_400).contains(Date().timeIntervalSince(last)) { return }
        check(silent: true)
    }

    func check(silent: Bool = false) {
        guard !checking else { return }
        checking = true
        UserDefaults.standard.set(Date(), forKey: checkedAtKey)
        Task {
            defer { checking = false }
            var downloading = false
            do {
                let info = Bundle.main.infoDictionary
                guard let feed = UpdateFeed(repository: info?["UpdateRepository"] as? String),
                      let number = info?["CFBundleShortVersionString"] as? String,
                      let current = UpdateVersion(number) else { throw BridgeError("未配置有效的更新仓库或应用版本。") }
                let release = try await feed.currentRelease()
                guard let latest = release.version else { throw BridgeError("没有可识别的稳定版本。") }
                guard current < latest else {
                    if !silent { alert("已是最新版本", "当前版本为 \(current.number)。") }
                    return
                }
                let title = "歌单桥 \(latest.number) 已发布"
                let notes = (release.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let summary = "当前版本为 \(current.number)。" + (notes.isEmpty ? "" : "\n\n" + String(notes.prefix(800)))
                guard let installer = feed.installer(release) else {
                    if alert(title, summary + "\n\n缺少可校验的安装包，请到 GitHub 查看。", action: "查看发布页") {
                        NSWorkspace.shared.open(feed.page)
                    }
                    return
                }
                let size = ByteCountFormatter.string(fromByteCount: Int64(installer.size), countStyle: .file)
                let prompt = summary + "\n\n安装包会保存到“下载”。校验通过后打开磁盘映像，请手动安装。"
                guard alert(title, prompt, action: "下载并打开（\(size)）") else { return }
                downloading = true
                let file = try await installer.download(origin: feed.page)
                if !NSWorkspace.shared.open(file) { alert("无法打开磁盘映像", "请在“下载”中打开 \(file.lastPathComponent)。") }
            } catch {
                // 自动检查失败时保持安静。用户一旦确认下载，就必须能看到失败原因。
                guard !silent || downloading else { return }
                let message = (error as? BridgeError)?.errorDescription ?? "请检查网络连接和下载目录权限后重试。"
                alert(downloading ? "无法安装更新" : "无法检查更新", message)
            }
        }
    }

    @discardableResult private func alert(_ title: String, _ text: String, action: String? = nil) -> Bool {
        let panel = NSAlert()
        panel.messageText = title
        panel.informativeText = text
        panel.addButton(withTitle: action ?? "好")
        if action != nil { panel.addButton(withTitle: "稍后").keyEquivalent = "\u{1b}" }
        return panel.runModal() == .alertFirstButtonReturn
    }
}
