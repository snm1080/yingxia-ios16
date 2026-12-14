#if os(iOS)
import SwiftUI
import Perception
import TVCore

struct FollowingView: View {
    private enum Section { case schedule, library }

    @Environment(Store.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLocalPageActive) private var localPageActive
    @State private var schedules: [String: AirSchedule] = [:]
    @State private var loading = false
    @State private var selectedDate = AirDate.string()
    @State private var section = Section.schedule
    @State private var revision = UUID()
    @State private var loadGeneration = UUID()
    @State private var forceRefresh = false
    @State private var editing: FollowedShow?
    @State private var removing: FollowedShow?
    @State private var showRemoval = false

    private var requestID: String {
        store.followedShows.items.map { "\($0.id):\($0.seasonNumber ?? -1)" }.joined(separator: ",") + "|" + AirSchedules.context + "|\(revision)|\(localPageActive)|\(scenePhase == .active)"
    }
    var body: some View {
        WithPerceptionTracking {
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    sectionButton(.schedule, title: "播出安排", icon: "calendar")
                    sectionButton(.library, title: "正在追", icon: "rectangle.stack", count: store.followedShows.items.count)
                }
                .padding(4)
                .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                .padding(.horizontal, 20).padding(.vertical, 8)

                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        TimelineView(.animation(minimumInterval: 60, paused: !localPageActive || scenePhase != .active)) { _ in
                            WithPerceptionTracking {
                                switch section {
                                case .schedule:
                                    VStack(alignment: .leading, spacing: 20) {
                                        calendar
                                        agenda
                                    }
                                case .library:
                                    if store.followedShows.items.isEmpty { emptyState } else { library }
                                }
                            }
                        }
                        if let error = store.followedShows.persistenceError { Text(error).font(.footnote).foregroundStyle(.red) }
                    }.padding(.horizontal, 20).padding(.vertical, 12)
                }
                .id(section)
                .refreshable { await load(force: true) }
            }
            .navigationTitle("追剧")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if loading { ProgressView() }
                    else { Button { forceRefresh = true; revision = UUID() } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("刷新追剧排期") }
                }
            }
            .task(id: requestID) {
                guard localPageActive, scenePhase == .active else { return }
                let force = forceRefresh; forceRefresh = false
                await load(force: force)
            }
            .appOnChange(of: scenePhase) { _, phase in if phase == .active { revision = UUID() } }
            .onReceive(NotificationCenter.default.publisher(for: TMDBServiceSettings.changed)) { _ in schedules = [:]; revision = UUID() }
            .sheet(item: $editing) { show in FollowShowProgressSheet(showID: show.tmdbID) }
            .confirmationDialog("取消追剧并删除这部剧的追剧进度？", isPresented: $showRemoval, titleVisibility: .visible) {
                Button("取消追剧", role: .destructive) { if let removing { store.followedShows.unfollow(removing.tmdbID) }; removing = nil }
            }
        }
    }

    private func sectionButton(_ value: Section, title: String, icon: String, count: Int? = nil) -> some View {
        let selected = section == value
        return Button { section = value } label: {
            HStack(spacing: 6) {
                Image(systemName: icon).accessibilityHidden(true)
                Text(title)
                if let count { Text(count, format: .number).font(.caption.monospacedDigit()) }
            }
            .font(.subheadline.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(selected ? Color(uiColor: .systemBackground) : .clear, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "calendar.badge.plus").font(.system(size: 46)).foregroundStyle(.tint)
            Text("还没有追剧").font(.title2.bold())
            Text("在首页或网站的剧集详情中点击“追剧”，即可查看播出日历、记录已看集数，并按需开启播出提醒。")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity).padding(.vertical, 70)
    }
    private var calendar: some View {
        FollowingDatePicker(selectedDate: $selectedDate, counts: dateCounts)
    }
    private var agenda: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(selectedDate).font(.headline)
            if episodeCount(on: selectedDate) == 0 {
                Text(store.followedShows.items.isEmpty ? "还没有追剧" : loading ? "正在读取排期…" : "这一天暂无已追剧集的播出安排。")
                    .font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 8)
            }
            ForEach(store.followedShows.items) { show in
                if let schedule = schedules[show.id], let day = schedule.days.first(where: { $0.date == selectedDate }) {
                    let episodes = LocalCatalogDetailRules.episodeRange(day.episodes.map(\.number), separator: "-")
                    NavigationLink { FollowingDetailView(show: show) } label: {
                        HStack(spacing: 12) {
                            PosterImage(url: show.poster).frame(width: 44, height: 64).clipped().clipShape(RoundedRectangle(cornerRadius: 7))
                            VStack(alignment: .leading, spacing: 5) {
                                Text(show.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                                Text("第 \(schedule.season) 季 · 第 \(episodes) 集").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(agendaStatus(day: day, watched: show.watchedBySeason[schedule.season] ?? []))
                                .font(.caption).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }.padding(.vertical, 4)
                    }.buttonStyle(.plain)
                }
            }
            Text("播出日期来自 TMDB，实际可播放时间以所选来源为准。").font(.caption).foregroundStyle(.secondary)
        }
    }
    private func agendaStatus(day: AirSchedule.Day, watched: Set<Int>) -> String {
        let count = day.episodes.lazy.filter { watched.contains($0.number) }.count
        if count == 0 { return day.date < AirDate.string() ? "已播出" : "计划播出" }
        if count == day.episodes.count { return "已看" }
        return "已看 \(count)/\(day.episodes.count) 集"
    }
    private var library: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(store.followedShows.items) { show in
                HStack(alignment: .top, spacing: 12) {
                    NavigationLink { FollowingDetailView(show: show) } label: {
                        HStack(spacing: 12) {
                            PosterImage(url: show.poster).frame(width: 64, height: 94).clipped().clipShape(RoundedRectangle(cornerRadius: 9))
                            VStack(alignment: .leading, spacing: 7) {
                                Text(show.name).font(.headline).foregroundStyle(.primary).lineLimit(2)
                                if let schedule = schedules[show.id] {
                                    Text("第 \(schedule.season) 季 · 已播 \(schedule.aired()) / \(schedule.total)").font(.caption).foregroundStyle(.secondary)
                                    Text("已看 \(show.watchedBySeason[schedule.season]?.count ?? 0) 集").font(.caption).foregroundStyle(.secondary)
                                    Text(schedule.next().map { "下次播出：\($0.date)" } ?? "暂无后续播出日期").font(.caption).foregroundStyle(.secondary)
                                } else { Text(loading ? "正在读取排期…" : "暂无排期，可稍后刷新").font(.caption).foregroundStyle(.secondary) }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.buttonStyle(.plain)
                    Menu {
                        Button("已看进度与提醒") { editing = show }
                        Button("取消追剧", role: .destructive) { removing = show; showRemoval = true }
                    } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }.accessibilityLabel("\(show.name)追剧操作")
                }
            }
        }
    }
    private func episodeCount(on day: String) -> Int {
        store.followedShows.items.reduce(0) { $0 + (schedules[$1.id]?.days.first { $0.date == day }?.episodes.count ?? 0) }
    }
    private var dateCounts: [String: Int] {
        var result: [String: Int] = [:]
        for show in store.followedShows.items {
            for day in schedules[show.id]?.days ?? [] { result[day.date, default: 0] += day.episodes.count }
        }
        return result
    }
    private func load(force: Bool = false) async {
        let generation = UUID(); loadGeneration = generation
        let snapshot = store.followedShows.items
        loading = true
        defer { if generation == loadGeneration { loading = false } }
        var cached: [String: AirSchedule] = [:]
        for show in snapshot {
            if let value = await AirSchedules.shared.cached(id: show.tmdbID, season: show.seasonNumber) { cached[show.id] = value }
        }
        guard !Task.isCancelled, generation == loadGeneration else { return }
        schedules = cached
        let fresh = await AirSchedules.shared.schedules(snapshot, force: force)
        guard !Task.isCancelled, generation == loadGeneration else { return }
        schedules = fresh
        await FollowingNotifications.shared.reconcile(shows: store.followedShows.items)
    }
}
#endif
