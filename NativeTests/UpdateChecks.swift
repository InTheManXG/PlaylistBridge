import CryptoKit
import Foundation

// 仅检查本地生成的发布元数据和镜像样本，不联网，不打开安装包，不修改用户的偏好设置。
@MainActor func updateChecks() throws {
    precondition(UpdateVersion("v1.10.0")! > UpdateVersion("1.9.9")!)
    precondition(UpdateVersion("2.0.0")! > UpdateVersion("1.999.999")!)
    precondition(UpdateVersion("v1.2.0+build.7") == UpdateVersion("1.2.0"))
    precondition(UpdateVersion("0.0.0") != nil)
    for value in ["", "1.2", "01.2.3", "v.1.0.0", "v1.2.0-beta.1", "1.2.0+", "1.2.0\n", "1.2.3/../../"] {
        precondition(UpdateVersion(value) == nil)
    }
    precondition(UpdateFeed(repository: nil) == nil)
    precondition(UpdateFeed(repository: "someone/PlaylistBridge") == nil)
    precondition(UpdateFeed(repository: "InTheManXG/PlaylistBridge?other") == nil)
    let feed = UpdateFeed(repository: "InTheManXG/PlaylistBridge")!
    precondition(feed.latest.absoluteString == "https://api.github.com/repos/InTheManXG/PlaylistBridge/releases/latest")
    precondition(feed.page.absoluteString == "https://github.com/InTheManXG/PlaylistBridge/releases/latest")
    let cdn = "release-assets.githubusercontent.com"
    let path = "/github-production-release-asset/12345/example"
    precondition(UpdateFeed.isAssetRedirect(URL(string: "https://\(cdn)\(path)?temporary=1")!))
    for url in ["http://\(cdn)\(path)", "https://\(cdn).example.com\(path)", "https://\(cdn)@example.com\(path)",
                "https://user@\(cdn)\(path)", "https://\(cdn):8443\(path)", "https://\(cdn)/other"] {
        precondition(!UpdateFeed.isAssetRedirect(URL(string: url)!))
    }

    let name = "PlaylistBridge-1.2.0-arm64.dmg"
    let assetURL = "https://github.com/InTheManXG/PlaylistBridge/releases/download/v1.2.0/" + name
    let footer: [UInt8] = [0x6B, 0x6F, 0x6C, 0x79, 0, 0, 0, 4, 0, 0, 2, 0]
    var image = Data(repeating: 0, count: 1024)
    image.replaceSubrange(512..<(512 + footer.count), with: footer)
    func digest(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    let sha = digest(image)
    func release(digest: String?, url: String? = nil, size: Int = 1024, draft: Bool = false,
                 prerelease: Bool = false, copies: Int = 1) -> UpdateRelease {
        let asset = UpdateRelease.Asset(name: name, size: size, digest: digest, browser_download_url: url ?? assetURL)
        return UpdateRelease(tag_name: "v1.2.0", prerelease: prerelease, draft: draft, body: nil,
                             assets: Array(repeating: asset, count: copies))
    }
    for invalid in [
        release(digest: nil), release(digest: "sha256:1234"), release(digest: sha, draft: true),
        release(digest: sha, prerelease: true), release(digest: sha, copies: 0), release(digest: sha, copies: 2),
        release(digest: sha, url: assetURL + "?redirect=1"), release(digest: sha, size: 0),
        release(digest: sha, size: 67_108_865),
        release(digest: sha, url: assetURL.replacingOccurrences(of: "github.com", with: "github.com.example.org"))
    ] {
        precondition(feed.installer(invalid) == nil)
    }
    let installer = feed.installer(release(digest: sha))!
    try installer.verify(image)
    precondition((try? installer.verify(image.dropLast())) == nil)
    image[0] = 1
    precondition((try? installer.verify(image)) == nil, "同长度内容被改动时必须拒绝")
    image[512] = 0
    let wrongType = feed.installer(release(digest: digest(image)))!
    precondition((try? wrongType.verify(image)) == nil, "即使摘要匹配，非预期的镜像格式也要拒绝")
}
