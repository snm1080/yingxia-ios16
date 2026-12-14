#if os(iOS)
extension Store {
    /// An audio intent can run before RootView exists. Retire the video engine,
    /// PiP and pending video requests synchronously before music takes ownership.
    /// Call only after resolving a nonempty music queue/current track/resume point.
    @MainActor func prepareForMusicIntent() {
        cancelResume()
        cancelEpisodeSelection()
        PictureInPicture.shared.stop()
        PlaybackSession.sharedLocal.stop()
        playing = nil
    }
}
#endif
