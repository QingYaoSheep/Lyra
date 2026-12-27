import Foundation

/// The display clock interpolates between samples. MediaPlayer properties can
/// synchronously cross processes, so only read the fields we need on each tick.
enum AppleMusicSampling {
    static func intervalMS(playing: Bool, foreground: Bool, needsPreciseClock: Bool, seeking: Bool) -> Int {
        if seeking { return 250 }
        if !foreground { return playing ? 1500 : 3000 }
        return playing && needsPreciseClock ? 250 : 1000
    }

    static func needsMetadata(previous: PlaybackSnapshot?, lastRead: TimeInterval, now: TimeInterval) -> Bool {
        guard let previous, previous.item != nil, now >= lastRead else { return true }
        // Late metadata and missing notifications still need a fallback.
        return now - lastRead >= (previous.item?.artworkURL == nil ? 2 : 3)
    }

    static func needsResync(_ previous: PlaybackSnapshot, time: TimeInterval, now: TimeInterval) -> Bool {
        guard time.isFinite, time >= 0, previous.duration > 0 else { return true }
        let predicted = PlayerClock(anchor: previous).position(at: now)
        return abs(predicted - time) > 0.12 || (previous.isPlaying && predicted >= previous.duration)
    }
}
