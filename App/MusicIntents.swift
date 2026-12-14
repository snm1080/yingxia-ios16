#if os(iOS)
import AppIntents
import TVCore

// AudioStartingIntent is the iOS 16 protocol. Its iOS 17 replacement,
// AudioPlaybackIntent, cannot be used unconditionally by this edition.
// Both Siri cold starts and the foreground scene use Store.shared's player.
struct PlayMusicIntent: AudioStartingIntent {
    static let title: LocalizedStringResource = "播放音乐"
    static let description = IntentDescription("继续上次的音乐，或者播放我的音乐。")

    @MainActor func perform() async throws -> some IntentResult {
        _ = MusicRemoteControl.shared
        let store = Store.shared
        let music = store.music
        if music.track != nil {
            store.prepareForMusicIntent()
            // Loading/resolving is already an active play request. toggle() can
            // pause a buffering song even though AVPlayer's rate is still zero.
            if !music.keepsNowPlayingActive { music.toggle() }
        } else if music.library.resumePoint != nil {
            store.prepareForMusicIntent()
            music.resume()
        } else {
            try MusicIntents.playLiked(shuffled: false)
        }
        return .result()
    }
}

struct ShuffleLikedSongsIntent: AudioStartingIntent {
    static let title: LocalizedStringResource = "随机播放我的音乐"
    static let description = IntentDescription("随机播放收藏的歌曲。")

    @MainActor func perform() async throws -> some IntentResult {
        _ = MusicRemoteControl.shared
        try MusicIntents.playLiked(shuffled: true)
        return .result()
    }
}

enum MusicIntents {
    @MainActor static func playLiked(shuffled: Bool) throws {
        let store = Store.shared
        let tracks = store.favorites.musicTracks
        guard !tracks.isEmpty else { throw MusicIntentError.noLikedSongs }
        store.prepareForMusicIntent()
        let source = MusicLikedView.title
        store.music.play(shuffled ? .shuffled(tracks, source: source) : MusicQueue(tracks: tracks, start: 0, source: source))
    }
}

enum MusicIntentError: Error, CustomLocalizedStringResourceConvertible {
    case noLikedSongs
    var localizedStringResource: LocalizedStringResource {
        "还没有收藏的歌曲，请先在歌曲菜单中添加到我的音乐。"
    }
}

struct YingxiaShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: PlayMusicIntent(), phrases: [
            "用\(.applicationName)播放音乐",
            "在\(.applicationName)继续听歌",
            "Play music in \(.applicationName)",
        ], shortTitle: "播放音乐", systemImageName: "music.note")
        AppShortcut(intent: ShuffleLikedSongsIntent(), phrases: [
            "用\(.applicationName)随机播放我的音乐",
            "在\(.applicationName)播放我喜欢的歌",
            "Shuffle my liked songs in \(.applicationName)",
        ], shortTitle: "随机播放我的音乐", systemImageName: "heart.fill")
    }
}
#endif
