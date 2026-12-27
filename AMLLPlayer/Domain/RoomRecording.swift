import Foundation

enum RoomPlaybackIssue: LocalizedError, Equatable {
    case permission, unknown, ambiguous, denied(MusicServiceID), device, changed
    var errorDescription: String? {
        switch self {
        case .permission: "当前版本尚未获准跨平台同步。请切换至网易云音乐使用一起听。"
        case .unknown: "暂时无法确认两边都能播放全曲，稍后重试。"
        case .ambiguous: "没有找到唯一匹配的录音版本。"
        case .denied(let service): "\(service.title) 无法播放这首歌的完整版。"
        case .device: "请先在所选平台连接可控制的播放设备。"
        case .changed: "房间队列已更新，正在重新核对。"
        }
    }
}

extension PlaybackItem {
    var roomItem: MusicCatalogItem? {
        guard !isEpisode, !isAdvertisement, let id, duration.isFinite, duration > 0, duration < 86400 else { return nil }
        let credits = artists.map { MusicArtist(id: "", name: $0) }
        return .init(spotifyID: id, kind: .track, name: title, subtitle: artistLine, artworkURL: artworkURL,
                     availability: .available, track: .init(durationMS: Int((duration * 1000).rounded()),
                     artists: credits, album: nil, isrc: isrc), artists: credits, service: service,
                     scope: resourceScope, catalogID: catalogID)
    }
}

enum RoomRecording {
    private static func normalized(_ value: String) -> String {
        let folded = value.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let simplified = folded.applyingTransform(.init("Traditional-Simplified"), reverse: false) ?? folded
        return String(simplified.unicodeScalars.filter(CharacterSet.alphanumerics.contains))
    }

    private static func versions(_ title: String) -> Set<String> {
        let value = title.lowercased().applyingTransform(.init("Traditional-Simplified"), reverse: false) ?? title.lowercased()
        let words = Set(value.split(whereSeparator: { !$0.isLetter }).map(String.init))
        return words.intersection(["live", "remix", "instrumental", "cover", "acoustic", "remastered",
                                   "demo", "edit", "karaoke", "english", "japanese", "explicit", "clean"])
            .union(["现场", "伴奏", "翻唱", "国语", "粤语", "日语", "中文版", "英文版", "韩语", "重混", "不插电"].filter { value.contains($0) })
    }

    private static func credits(_ item: MusicCatalogItem) -> [String] {
        let artists = item.track?.artists.map(\.name) ?? []
        let aliases = ["周杰伦": "jaychou", "林俊杰": "jjlin", "陈奕迅": "easonchan", "邓紫棋": "gem"]
        return (artists.isEmpty ? [item.subtitle] : artists).map {
            let key = normalized($0)
            return aliases[key] ?? key
        }.filter { !$0.isEmpty }.sorted()
    }

    static func match(_ source: MusicCatalogItem, among items: [MusicCatalogItem]) throws -> MusicCatalogItem {
        guard source.kind == .track, let track = source.track, track.durationMS > 0 else { throw RoomPlaybackIssue.unknown }
        let title = normalized(source.name)
        let artist = credits(source)
        let code = normalized(track.isrc ?? "")
        let version = versions(source.name)
        var exact = [String: MusicCatalogItem]()
        var possible = [String: MusicCatalogItem]()
        for item in items where item.kind == .track && !item.spotifyID.isEmpty {
            guard let other = item.track, other.durationMS > 0,
                  abs(track.durationMS - other.durationMS) <= 2000, version == versions(item.name) else { continue }
            let otherCode = normalized(other.isrc ?? "")
            if !code.isEmpty && !otherCode.isEmpty {
                if code == otherCode { exact[item.id] = item }
            } else if !title.isEmpty, !artist.isEmpty, normalized(item.name) == title,
                      credits(item) == artist {
                possible[item.id] = item
            }
        }
        let matches = exact.isEmpty ? possible : exact
        guard matches.count == 1, let item = matches.values.first else { throw RoomPlaybackIssue.ambiguous }
        return item
    }

    /// The duet API replaces the entire list. Reject incomplete snapshots and concurrent edits.
    static func removal(_ id: String, room: NetEaseListeningRoom, fresh: NetEaseListeningRoom) -> [String]? {
        guard id != room.clock?.track.id, room.isHost, fresh.isHost, room.kind == .duet, fresh.kind == room.kind, room.id == fresh.id,
              room.hasQueue, fresh.hasQueue, room.tracks == fresh.tracks, room.tracks.count < 300,
              room.clock?.version != nil, room.clock?.version == fresh.clock?.version, room.clock?.track == fresh.clock?.track,
              room.tracks.filter({ $0.id == id }).count == 1 else { return nil }
        return fresh.tracks.map(\.id).filter { $0 != id }
    }
}

/// Rotate through long queues even when the first page's entitlement leases expire.
struct RoomQueueAudit {
    private var visited = Set<String>()
    private(set) var blocked = Set<String>()

    mutating func batch(_ room: NetEaseListeningRoom, limit: Int = 3) -> [String] {
        let ids = room.tracks.map(\.id).filter { $0 != room.clock?.track.id }
        let live = Set(ids)
        blocked.formIntersection(live)
        visited.formIntersection(live)
        if visited == live { visited.removeAll(keepingCapacity: true) }
        var result = [String]()
        for id in ids where result.count < limit && visited.insert(id).inserted {
            result.append(id)
        }
        return result
    }

    mutating func record(_ id: String, accepted: Bool) {
        if accepted { blocked.remove(id) } else { blocked.insert(id) }
    }
}
