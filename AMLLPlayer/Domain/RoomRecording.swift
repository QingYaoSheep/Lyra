import Foundation

enum RoomPlaybackIssue: LocalizedError, Equatable {
    case permission, unknown, ambiguous, denied(MusicServiceID), device, changed
    case subscription(MusicServiceID), appleVerification, appleRegion, netEaseVerification
    var errorDescription: String? {
        switch self {
        case .permission: "当前未开启跨平台同步。请前往「设置 → 播放」开启实验性跨平台同步，或切换至网易云音乐使用一起听。"
        case .unknown: "暂时无法确认两边都能播放全曲，稍后重试。"
        case .ambiguous: "没有找到唯一匹配的录音版本。"
        case .denied(let service): "\(service.title) 无法播放这首歌的完整版。"
        case .device: "请先在所选平台连接可控制的播放设备。"
        case .subscription(let service): "请确认 \(service.title) 账号有全曲播放权限。房间队列已保留。"
        case .appleVerification: "暂时无法确认系统音乐的播放权限或地区，请检查 Apple Music 授权和网络。"
        case .appleRegion: "Apple Music 登录地区与系统音乐账号不一致，请核对账号和地区。"
        case .netEaseVerification: "网易云音乐暂未返回可用的完整音源，稍后重试。"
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
    private static let artistAliases: [String: String] = [
        "周杰伦": "jaychou", "林俊杰": "jjlin", "陈奕迅": "easonchan", "邓紫棋": "gem",
        "王力宏": "leehomwang", "陶喆": "davidtao", "蔡依林": "jolintsai", "五月天": "mayday",
        "孙燕姿": "stefaniesun", "张学友": "jackycheung", "张惠妹": "amei", "王菲": "fayewong",
        "莫文蔚": "karenmok", "方大同": "khalilfong", "李荣浩": "ronghaoli", "薛之谦": "jokerxue",
        "毛不易": "buyimao", "告五人": "accusefive", "米津玄师": "kenshiyonezu",
        "宇多田光": "hikaruutada", "坂本龙一": "ryuichisakamoto", "久石让": "joehisaishi",
        "泰勒斯威夫特": "taylorswift", "威肯": "theweeknd", "碧梨": "billieeilish",
        "火星哥": "brunomars", "艾德希兰": "edsheeran", "酷玩乐队": "coldplay",
        "防弹少年团": "bts",
    ]

    private static let cjkVersionTokens: [(String, String)] = [
        ("现场", "live"), ("伴奏", "instrumental"), ("纯音乐", "instrumental"),
        ("翻唱", "cover"), ("国语", "mandarin"), ("中文版", "mandarin"),
        ("粤语", "cantonese"), ("日语", "japanese"), ("英文版", "english"),
        ("韩语", "korean"), ("重混", "remix"), ("不插电", "acoustic"),
        ("钢琴版", "piano"), ("吉他版", "guitar"),
    ]

    private static let latinVersionTokens: [String: String] = [
        "live": "live", "remix": "remix", "instrumental": "instrumental", "cover": "cover",
        "acoustic": "acoustic", "unplugged": "acoustic", "remastered": "remastered",
        "remaster": "remastered", "demo": "demo", "edit": "edit", "karaoke": "karaoke",
        "english": "english", "japanese": "japanese", "korean": "korean",
        "chinese": "mandarin", "mandarin": "mandarin", "cantonese": "cantonese",
        "explicit": "explicit", "clean": "clean", "piano": "piano", "guitar": "guitar",
        "orchestral": "orchestral", "extended": "extended", "slowed": "slowed",
    ]

    private static func normalized(_ value: String) -> String {
        let folded = value.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                                   locale: Locale(identifier: "en_US_POSIX"))
        let simplified = folded.applyingTransform(.init("Traditional-Simplified"), reverse: false) ?? folded
        return String(simplified.unicodeScalars.filter(CharacterSet.alphanumerics.contains))
    }

    private static func isPureVersionSegment(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        let simplified = lower.applyingTransform(.init("Traditional-Simplified"), reverse: false) ?? lower
        var residual = simplified
        var recognized = false
        for phrase in ["sped up", "tv size", "radio edit"] where residual.contains(phrase) {
            residual = residual.replacingOccurrences(of: phrase, with: " ")
            recognized = true
        }
        for (token, _) in cjkVersionTokens where residual.contains(token) {
            residual = residual.replacingOccurrences(of: token, with: " ")
            recognized = true
        }
        let words = residual.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard !words.isEmpty || recognized else { return false }
        let modifiers: Set<String> = ["ver", "version", "mix", "edition", "audio", "track", "single", "live"]
        for word in words {
            if latinVersionTokens[word] != nil {
                recognized = true
            } else if !modifiers.contains(word) {
                return false
            }
        }
        return recognized
    }

    private static func strippedTitle(_ title: String) -> String {
        var result = title.replacingOccurrences(
            of: #"\s*[\(\[（【]\s*(?:feat\.?|ft\.?|featuring|with)\b[^\)\]）】]*[\)\]）】]"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        result = result.replacingOccurrences(
            of: #"\s+(?:feat\.?|ft\.?|featuring)\s+.+$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        if let regex = try? NSRegularExpression(pattern: #"\s*[\(\[（【]([^\)\]）】]+)[\)\]）】]"#) {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..<result.endIndex, in: result))
            for match in matches.reversed() {
                guard match.numberOfRanges > 1,
                      let innerRange = Range(match.range(at: 1), in: result),
                      let fullRange = Range(match.range, in: result) else { continue }
                if isPureVersionSegment(String(result[innerRange])) {
                    result.removeSubrange(fullRange)
                }
            }
        }
        if let dashRange = result.range(of: " - ", options: .backwards) {
            let suffix = String(result[dashRange.upperBound...])
            if isPureVersionSegment(suffix) {
                result = String(result[..<dashRange.lowerBound])
            }
        }
        return result
    }

    private static func versionSegments(in title: String) -> [String] {
        var segments: [String] = []
        if let regex = try? NSRegularExpression(pattern: #"[\(\[（【]([^\)\]）】]+)[\)\]）】]"#) {
            let range = NSRange(title.startIndex..<title.endIndex, in: title)
            for match in regex.matches(in: title, range: range) {
                if match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: title) {
                    segments.append(String(title[r]))
                }
            }
        }
        if let dashRange = title.range(of: " - ", options: .backwards) {
            segments.append(String(title[dashRange.upperBound...]))
        }
        return segments
    }

    static func versions(_ title: String) -> Set<String> {
        let simplified = title.lowercased().applyingTransform(.init("Traditional-Simplified"), reverse: false) ?? title.lowercased()
        var markers = Set<String>()
        for (token, canonical) in cjkVersionTokens where simplified.contains(token) {
            markers.insert(canonical)
        }
        for segment in versionSegments(in: simplified) {
            if segment.contains("sped up") { markers.insert("spedup") }
            if segment.contains("tv size") { markers.insert("tvsize") }
            if segment.contains("radio edit") { markers.insert("edit") }
            let words = segment.split(whereSeparator: { !$0.isLetter }).map(String.init)
            for word in words {
                if let canonical = latinVersionTokens[word] {
                    markers.insert(canonical)
                }
            }
        }
        return markers
    }

    private static func splitArtists(_ raw: String) -> [String] {
        let normalizedSeparators = raw.replacingOccurrences(
            of: #"\s*(?:&|、|/|×|,|，|;|\bfeat\.?\b|\bft\.?\b|\bfeaturing\b|\bwith\b)\s*"#,
            with: "\n",
            options: [.regularExpression, .caseInsensitive]
        )
        return normalizedSeparators.split(separator: "\n").map(String.init)
    }

    private static func credits(_ item: MusicCatalogItem) -> [String] {
        let artists = item.track?.artists.map(\.name) ?? []
        let source = artists.isEmpty ? [item.subtitle] : artists
        let tokens = source.flatMap(splitArtists).compactMap { name -> String? in
            let key = normalized(name)
            guard !key.isEmpty else { return nil }
            return artistAliases[key] ?? key
        }
        return Array(Set(tokens)).sorted()
    }

    static func match(_ source: MusicCatalogItem, among items: [MusicCatalogItem]) throws -> MusicCatalogItem {
        guard source.kind == .track, let track = source.track, track.durationMS > 0 else { throw RoomPlaybackIssue.unknown }
        let title = normalized(strippedTitle(source.name))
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
            } else if !title.isEmpty, !artist.isEmpty, normalized(strippedTitle(item.name)) == title,
                      credits(item) == artist {
                possible[item.id] = item
            }
        }
        let matches = exact.isEmpty ? possible : exact
        guard matches.count == 1, let item = matches.values.first else { throw RoomPlaybackIssue.ambiguous }
        return item
    }

    /// Only append when the observed queue is an exact prefix, including repeated tracks.
    static func missingTail(saved: [String], current: [String]) throws -> [String] {
        guard saved.starts(with: current) else { throw RoomPlaybackIssue.changed }
        return Array(saved.dropFirst(current.count))
    }

    /// The duet API replaces the entire list. Reject incomplete snapshots, duplicates, and concurrent edits.
    static func batchRemoval(
        _ targets: Set<String>,
        room: NetEaseListeningRoom,
        fresh: NetEaseListeningRoom
    ) -> (remaining: [String], removed: [String])? {
        guard !targets.isEmpty, room.isHost, fresh.isHost, room.kind == .duet, fresh.kind == room.kind,
              room.id == fresh.id, room.hasQueue, fresh.hasQueue, room.tracks == fresh.tracks,
              room.queueRevision == fresh.queueRevision,
              room.tracks.count < 300, room.clock?.version != nil,
              room.clock?.version == fresh.clock?.version, room.clock?.track == fresh.clock?.track else { return nil }
        for target in targets {
            guard target != room.clock?.track.id,
                  room.tracks.filter({ $0.id == target }).count == 1 else { return nil }
        }
        let ids = fresh.tracks.map(\.id)
        let remaining = ids.filter { !targets.contains($0) }
        let removed = ids.filter { targets.contains($0) }
        guard !removed.isEmpty else { return nil }
        return (remaining, removed)
    }

    static func removal(_ id: String, room: NetEaseListeningRoom, fresh: NetEaseListeningRoom) -> [String]? {
        batchRemoval([id], room: room, fresh: fresh)?.remaining
    }
}

/// Rotate through long queues while prioritizing newly added tracks.
struct RoomQueueAudit {
    private var visited = Set<String>()
    private var priority = [String]()
    private(set) var blocked = Set<String>()

    mutating func prioritize(_ ids: [String]) {
        for id in ids where !id.isEmpty && !priority.contains(id) {
            priority.append(id)
            visited.remove(id)
        }
    }

    mutating func resetBlocksForNewTrack() {
        blocked.removeAll()
    }

    mutating func batch(_ room: NetEaseListeningRoom, limit: Int = 3) -> [String] {
        guard room.hasQueue else { return [] }
        let ids = room.tracks.map(\.id).filter { $0 != room.clock?.track.id }
        let live = Set(ids)
        blocked.formIntersection(live)
        visited.formIntersection(live)
        priority.removeAll { !live.contains($0) }
        if visited == live && priority.isEmpty { visited.removeAll(keepingCapacity: true) }
        var result = [String]()
        var seen = Set<String>()
        while result.count < limit, !priority.isEmpty {
            let next = priority.removeFirst()
            if seen.insert(next).inserted {
                visited.insert(next)
                result.append(next)
            }
        }
        for id in ids where result.count < limit && !seen.contains(id) && visited.insert(id).inserted {
            seen.insert(id)
            result.append(id)
        }
        return result
    }

    mutating func record(_ id: String, accepted: Bool) {
        if accepted { blocked.remove(id) } else { blocked.insert(id) }
    }
}
