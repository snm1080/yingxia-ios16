import SwiftUI
import Perception
import TVCore

struct CacheSettingsView: View {
    @State private var summary: MediaCache.Summary?
    @State private var confirmsClear = false
    @State private var clearing = false
    @State private var summaryRequest = UUID()
    var body: some View {
        WithPerceptionTracking {
            SettingsPage(title: L10n.text("Local Cache"), symbol: "internaldrive") {
                SettingsGroup(title: L10n.text("Cached Content"), footer: L10n.text("Artwork is kept for 30 days, danmaku for 7 days and episode lists for 6 hours, up to 256 MB. History titles are prioritized. Only the latest 20 successful work address mappings are retained.")) {
                    if let summary {
                        SettingsRow(symbol: "internaldrive", tint: Brand.cyan, title: ByteCountFormatter.string(fromByteCount: Int64(summary.bytes), countStyle: .file))
                        SettingsRow(symbol: "photo", tint: .orange, title: L10n.text("Artwork: %lld", summary.artwork))
                        SettingsRow(symbol: "text.bubble", tint: .blue, title: L10n.text("Episode danmaku: %lld", summary.danmaku))
                        SettingsRow(symbol: "list.bullet", tint: .purple, title: L10n.text("Episode lists: %lld", summary.catalogs))
                        SettingsRow(symbol: "film", tint: .cyan, title: "TMDB：\(summary.metadata)")
                        SettingsRow(symbol: "link", tint: .gray, title: L10n.text("Recent work mappings: %lld / 20", summary.lookups))
                    } else {
                        ProgressView("正在读取缓存用量…")
                    }
                }
                SettingsGroup(footer: L10n.text("Clears artwork, episode lists, danmaku and address mappings. Playback history, subscriptions, pinned sources and skip settings are kept.")) {
                    SettingsActionRow(title: L10n.text(clearing ? "Clearing…" : "Clear local cache"), destructive: true) { confirmsClear = true }
                        .disabled(clearing).accessibilityIdentifier("cache.clear")
                }
            }
            .task {
                let request = UUID(); summaryRequest = request
                let value = await Task.detached(priority: .utility) { MediaCache.shared.summary() }.value
                guard !Task.isCancelled, summaryRequest == request else { return }
                summary = value
            }
            .onDisappear { summaryRequest = UUID() }
            .confirmationDialog(L10n.text("Clear all local cached content?"), isPresented: $confirmsClear, titleVisibility: .visible) {
                WithPerceptionTracking {
                    Button(L10n.text("Clear local cache"), role: .destructive) {
                        guard !clearing else { return }
                        clearing = true
                        let request = UUID(); summaryRequest = request
                        Task {
                            defer { clearing = false }
                            // Explicit clearing finishes even if the page is left;
                            // its disk scan must also stay off the UI executor.
                            let value = await Task.detached(priority: .utility) {
                                MediaCache.shared.clear(); URLCache.shared.removeAllCachedResponses()
                                return MediaCache.shared.summary()
                            }.value
                            guard summaryRequest == request else { return }
                            summary = value
                        }
                    }.accessibilityIdentifier("cache.confirmClear")
                    Button(L10n.text("Cancel"), role: .cancel) {}
                }
            }
        }
    }
}
