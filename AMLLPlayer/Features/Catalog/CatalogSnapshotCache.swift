import CryptoKit
import Foundation

/// Only display data goes here. Never store player URLs, credentials or pagination cursors.
@MainActor
final class CatalogSnapshotCache {
    struct Shelf: Codable, Sendable {
        let rows: [MusicCatalogRow]
        var groups: [MusicHomeSection] = []
        var total: Int?
    }

    enum Key: Codable, Sendable {
        case profile
        case home(MusicHomeQuery)
        case page(MusicCatalogQuery)
        case detail(MusicResourceID)
    }

    nonisolated static func fingerprint(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func diskByteCount(root: URL = URL.cachesDirectory) async -> Int64 {
        await withCheckedContinuation { continuation in
            io.async { continuation.resume(returning: countFiles(root: root)) }
        }
    }

    private nonisolated static func countFiles(root: URL) -> Int64 {
        let manager = FileManager.default
        var total: Int64 = 0
        for folder in ["LyraShelves.v1", "LyraPublic.v1"] {
            let dir = root.appendingPathComponent(folder)
            guard let enumerator = manager.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
                continue
            }
            for case let file as URL in enumerator {
                guard let info = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      info.isRegularFile == true, let size = info.fileSize else { continue }
                total += Int64(size)
            }
        }
        return total
    }

    static func purgeAllDiskSnapshots(root: URL = URL.cachesDirectory) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            io.async {
                do {
                    for folder in ["LyraShelves.v1", "LyraPublic.v1"] {
                        let directory = root.appendingPathComponent(folder)
                        if FileManager.default.fileExists(atPath: directory.path) {
                            try FileManager.default.removeItem(at: directory)
                        }
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static let io = DispatchQueue(label: "lyra.catalog.snapshots", qos: .utility)
    private let base: URL
    private let directory: URL
    private(set) var valid = true
    let historyKey: String

    init(service: MusicServiceID, identity: String, root: URL = URL.cachesDirectory) {
        base = root.appendingPathComponent(identity == "public" ? "LyraPublic.v1" : "LyraShelves.v1").appendingPathComponent(service.rawValue)
        let digest = Self.fingerprint(identity)
        directory = base.appendingPathComponent(digest)
        historyKey = "music.search.history.v2." + service.rawValue + "." + digest
    }

    func invalidate(purge: Bool) {
        valid = false
        if purge {
            let target = base
            Self.io.async { try? FileManager.default.removeItem(at: target) }
        }
    }

    private func file(_ key: Key) -> URL? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(key) else { return nil }
        return directory.appendingPathComponent(Self.fingerprint(data.base64EncodedString()))
    }

    func read<T: Decodable & Sendable>(_ key: Key, as type: T.Type) async -> T? {
        guard valid, let url = file(key) else { return nil }
        let value: T? = await withCheckedContinuation { continuation in
            Self.io.async {
                guard let info = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                      let date = info.contentModificationDate, Date().timeIntervalSince(date) < 86_400,
                      let size = info.fileSize, size <= 2_000_000,
                      let data = try? Data(contentsOf: url) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: try? JSONDecoder().decode(type, from: data))
            }
        }
        return valid && !Task.isCancelled ? value : nil
    }

    func write<T: Encodable & Sendable>(_ value: T, key: Key) {
        guard valid, let url = file(key) else { return }
        let folder = directory
        Self.io.async {
            guard let data = try? JSONEncoder().encode(value), data.count <= 2_000_000 else { return }
            let manager = FileManager.default
            do {
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: url, options: [.atomic, .completeFileProtection])
                let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
                let files = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
                let ordered = files.compactMap { file -> (URL, Date, Int)? in
                    guard let info = try? file.resourceValues(forKeys: keys),
                          let date = info.contentModificationDate, let size = info.fileSize else { return nil }
                    return (file, date, size)
                }.sorted { $0.1 > $1.1 }
                var total = 0
                for (file, date, bytes) in ordered {
                    total += bytes
                    if total > 12_000_000 || Date().timeIntervalSince(date) > 86_400 {
                        try? manager.removeItem(at: file)
                    }
                }
            } catch { /* Cache failures never block playback or fresh requests. */ }
        }
    }
}
