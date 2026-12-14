import Foundation

struct BridgeError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct Song: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    var artist: String
    var album: String
    var durationMs: Int
    var url: String = ""

    var subtitle: String {
        let seconds = Int((Double(durationMs) / 1000).rounded())
        return [artist, album, seconds > 0 ? String(format: "%d:%02d", seconds/60, seconds%60) : ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct SourcePlaylist: Identifiable {
    var id: String
    var name: String
    var tracks: [Song]
    var total: Int
    var warnings: [String]
}

struct CloudList: Identifiable {
    var id: String
    var name: String
    var total: Int
    var group: String
}

struct Candidate: Identifiable, Hashable {
    var song: Song
    var score: Int
    var reason: String
    var id: String { song.id }
}

struct SyncItem: Codable {
    var key: String
    var id: String
}

@MainActor protocol LibraryAPI {
    var localLibrary: Bool { get }
    func create(_ name: String) async throws -> String
    func read(_ id: String) async throws -> Set<String>
    func append(_ id: String, _ ids: [String]) async throws
}

extension LibraryAPI { var localLibrary: Bool { false } }
