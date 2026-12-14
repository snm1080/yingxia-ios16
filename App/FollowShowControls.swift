#if os(iOS)
import SwiftUI
import Perception
import TVCore

/// Both catalog and source details use the confirmed TMDB TV identity.
struct FollowShowControls: View {
    @Environment(Store.self) private var store
    let item: TMDBCatalog.Item
    var details: TMDBMatch.Details? = nil
    var source: FavoriteVideo? = nil
    @State private var editing = false
    @State private var confirmingRemoval = false

    var body: some View {
        WithPerceptionTracking {
            if item.mediaType == .tv {
                    Button {
                        store.followedShows.follow(item, source: source)
                        editing = true
                    } label: {
                        Label(store.followedShows.contains(item.id) ? "追剧进度" : "追剧", systemImage: store.followedShows.contains(item.id) ? "checkmark.circle.fill" : "plus.circle")
                            .font(.headline).lineLimit(1).fixedSize()
                    }.controlButton().controlSize(.large)
                        .accessibilityIdentifier("following.follow")
                        .contextMenu {
                            if store.followedShows.contains(item.id) {
                            Button("取消追剧", role: .destructive) { confirmingRemoval = true }
                            }
                        }
                .sheet(isPresented: $editing) {
                    FollowShowProgressSheet(showID: item.id, details: details)
                }
                .confirmationDialog("取消追剧并删除这部剧的追剧进度？", isPresented: $confirmingRemoval, titleVisibility: .visible) {
                    Button("取消追剧", role: .destructive) { store.followedShows.unfollow(item.id) }
                }
            }
        }
    }
}

struct FollowShowProgressSheet: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage(LocalAppearance.key) private var appearance = LocalAppearance.system
    let showID: Int
    var details: TMDBMatch.Details? = nil
    @State private var schedule: AirSchedule?
    @State private var loading = false
    @State private var requestingPermission = false
    @State private var notificationMessage: String?
    @State private var revision = UUID()
    @State private var confirmingRemoval = false
    @State private var forceRefresh = false
    private var show: FollowedShow? { store.followedShows.show(showID) }
    private var seasons: [Int] {
        var values = Set(details?.seasons.map(\.number) ?? [])
        values.formUnion(schedule?.seasons ?? [])
        if let show {
            values.formUnion(show.watchedBySeason.keys)
            if let selected = show.seasonNumber { values.insert(selected) }
        }
        return values.filter { (0...999).contains($0) }.sorted()
    }

    var body: some View {
        NavigationStack {
            WithPerceptionTracking {
                Form {
                    if let show {
                        seasonSection(show)
                        reminderSection
                        progressSection(show)
                        Section {
                            Button("取消追剧", role: .destructive) { confirmingRemoval = true }
                        }
                    } else {
                        Text("这部剧已取消追剧。").foregroundStyle(.secondary)
                    }
                    if let error = store.followedShows.persistenceError { Text(error).foregroundStyle(.red) }
                }
                .navigationTitle("追剧进度").navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(Color(uiColor: .systemBackground), for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button { dismiss() } label: {
                            Text("完成").fontWeight(.semibold).foregroundStyle(Color.primary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("following.progress.done")
                    }
                }
                .task(id: "\(showID)|\(show?.seasonNumber ?? -1)|\(AirSchedules.context)|\(revision)") {
                    let force = forceRefresh; forceRefresh = false
                    await load(force: force)
                }
                .onReceive(NotificationCenter.default.publisher(for: TMDBServiceSettings.changed)) { _ in schedule = nil; revision = UUID() }
                .confirmationDialog("取消追剧并删除这部剧的追剧进度？", isPresented: $confirmingRemoval, titleVisibility: .visible) {
                    Button("取消追剧", role: .destructive) { store.followedShows.unfollow(showID); dismiss() }
                }
            }
        }
        // The presenting detail's artwork can force white text and a dark tint.
        // Reset the entire sheet, including toolbar content outside the Form.
        .foregroundStyle(Color.primary)
        .tint(systemAccent)
        .preferredColorScheme(appearance.colorScheme)
        .environment(\.colorScheme, appearance.colorScheme ?? (UIScreen.main.traitCollection.userInterfaceStyle == .dark ? .dark : .light))
    }

    private func seasonSection(_ show: FollowedShow) -> some View {
        Section {
            Text(show.name).font(.headline)
            Picker("追踪季", selection: Binding<Int?>(get: { self.show?.seasonNumber }, set: {
                store.followedShows.setSeason(id: showID, season: $0)
            })) {
                Text("自动跟随最新季").tag(Int?.none)
                ForEach(seasons, id: \.self) { value in Text(value == 0 ? "特别篇" : "第 \(value) 季").tag(Optional(value)) }
            }
        } footer: { Text("已看记录按季分别保存，可选择不连续的集数。操作会立即保存。") }
    }

    private var reminderSection: some View {
        Section {
            Toggle("播出提醒", isOn: Binding(get: { self.show?.reminderEnabled ?? false }, set: changeReminder))
                .disabled(requestingPermission)
            if requestingPermission { ProgressView("正在检查通知权限…") }
            if let notificationMessage { Text(notificationMessage).font(.footnote).foregroundStyle(.secondary) }
            if let error = FollowingNotifications.shared.lastError { Text(error).font(.footnote).foregroundStyle(.secondary) }
        } footer: {
            Text("根据已知排期，在播出日当地时间 09:00 提醒未看剧集。打开应用时更新排期，系统可能延迟送达。")
        }
    }

    @ViewBuilder private func progressSection(_ show: FollowedShow) -> some View {
        Section {
            if loading { ProgressView("正在读取剧集…") }
            if let schedule {
                HStack {
                    Text("第 \(schedule.season) 季").font(.headline)
                    Spacer()
                    Text("已看 \(show.watchedBySeason[schedule.season]?.count ?? 0) · 已播 \(schedule.aired()) / \(schedule.total)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if schedule.episodes.isEmpty {
                    Text("这一季暂未公布集数。").foregroundStyle(.secondary)
                } else {
                    HStack {
                        Button("本季全部已看") { store.followedShows.setWatched(id: showID, season: schedule.season, episodes: Set(schedule.episodes.map(\.number))) }
                        Spacer()
                        Button("清除本季标记") { store.followedShows.setWatched(id: showID, season: schedule.season, episodes: []) }
                    }.font(.caption).buttonStyle(.borderless)
                    ForEach(schedule.episodes) { episode in
                        Button {
                            var watched = self.show?.watchedBySeason[schedule.season] ?? []
                            if !watched.insert(episode.number).inserted { watched.remove(episode.number) }
                            store.followedShows.setWatched(id: showID, season: schedule.season, episodes: watched)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: show.hasWatched(season: schedule.season, episode: episode.number) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(show.hasWatched(season: schedule.season, episode: episode.number) ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("第 \(episode.number) 集" + (episode.name.isEmpty ? "" : " · " + episode.name)).foregroundStyle(.primary)
                                    Text(episode.airDate ?? "尚未公布播出日期").font(.caption).foregroundStyle(.secondary)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        .accessibilityLabel("第 \(episode.number) 集，" + (show.hasWatched(season: schedule.season, episode: episode.number) ? "已看" : "未看"))
                    }
                }
                if Date().timeIntervalSince(schedule.fetched) > 12 * 3600 {
                    Text("当前显示已缓存的排期。").font(.footnote).foregroundStyle(.secondary)
                }
            } else if !loading {
                Text("暂时无法取得排期。追剧记录已保存，可以稍后重试。").foregroundStyle(.secondary)
            }
            if !loading { Button("刷新排期") { forceRefresh = true; revision = UUID() } }
        } header: { Text("已看集数") }
    }

    private func load(force: Bool = false) async {
        guard let show else { return }
        loading = true
        schedule = await AirSchedules.shared.cached(id: showID, season: show.seasonNumber)
        let value = await AirSchedules.shared.schedule(id: showID, season: show.seasonNumber, force: force)
        guard !Task.isCancelled else { return }
        schedule = value; loading = false
    }
    private func changeReminder(_ enabled: Bool) {
        if !enabled { store.followedShows.setReminder(id: showID, enabled: false); notificationMessage = nil; return }
        requestingPermission = true
        Task {
            let allowed = await FollowingNotifications.shared.requestPermission()
            requestingPermission = false
            guard show != nil else { return }
            if allowed { store.followedShows.setReminder(id: showID, enabled: true); notificationMessage = nil }
            else { notificationMessage = "通知尚未获准。可在系统设置中允许映匣发送通知后再开启。" }
        }
    }
}
#endif
