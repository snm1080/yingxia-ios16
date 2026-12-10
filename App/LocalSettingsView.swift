import SwiftUI
import Perception
import TVCore

#if os(iOS)
struct LocalSettingsView: View {
    @Environment(\.dynamicTypeSize) private var dynamicType
    private var columns: [GridItem] {
        dynamicType.isAccessibilitySize ? [GridItem(.flexible())] :
            [GridItem(.flexible()), GridItem(.flexible())]
    }
    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 12) {
                LocalSettingsCard(symbol: "house.fill", title: "首页") { LocalHomeSettingsView() }
                LocalSettingsCard(symbol: "dock.rectangle", title: "Dock 按钮") { LocalDockButtonsSettingsView() }
                LocalSettingsCard(symbol: "list.bullet.rectangle", title: "订阅") { LocalSourceSettingsView(kind: .subscription) }
                LocalSettingsCard(symbol: "chevron.left.forwardslash.chevron.right", title: "python") { LocalSourceSettingsView(kind: .python) }
                LocalSettingsCard(symbol: "tv.fill", title: "直播") { LocalSourceSettingsView(kind: .live) }
                LocalSettingsCard(symbol: "heart.fill", title: "收藏") { FavoritesView() }
                LocalSettingsCard(symbol: "film.stack", title: "TMDB") { TMDBServiceSettingsView() }
                LocalSettingsCard(symbol: "captions.bubble", title: "在线字幕") { LocalOnlineSubtitleSettingsView() }
                LocalSettingsCard(symbol: "waveform", title: "AI字幕") { LocalAISubtitleSettingsView() }
                LocalSettingsCard(symbol: "play.rectangle", title: "播放器") { LocalPlayerSettingsView() }
                LocalSettingsCard(symbol: "internaldrive", title: "视频缓存") { LocalCacheSettingsView() }
                LocalSettingsCard(symbol: "text.bubble", title: "弹幕") { LocalDanmakuSettingsView() }
                LocalSettingsCard(symbol: "seal.fill", title: "媒体徽章") { LocalMediaBadgeSettingsView() }
                LocalSettingsCard(symbol: "shield.lefthalf.filled", title: "去广告") { LocalAdSettingsView() }
                LocalSettingsCard(symbol: "archivebox", title: "备份迁移") { LocalBackupSettingsView() }
                LocalSettingsCard(symbol: "arrow.triangle.2.circlepath", title: "观影记录同步") { LocalWebHTVSyncSettingsView() }
            }
            .frame(maxWidth: Layout.settingsWidth).padding(16).frame(maxWidth: .infinity)
        }
        // One Dynamic Type step up, matching SettingsPage: the hub's cards scale,
        // and the size carries into destinations that are not SettingsPage-based
        // (the Dock buttons list, favorites).
        .dynamicTypeSize(.xxxLarge)
        .localGlassSettingsCanvas().navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                RouteLink { LocalAboutView() } label: { SettingsIcon(symbol: "info.circle", tint: Brand.indigo).frame(width: 44, height: 44).contentShape(Rectangle()) }
                    .accessibilityLabel("关于")
            }
        }
    }
}

private struct LocalSettingsCard<Destination: View>: View {
    let symbol: String
    let title: String
    @ViewBuilder var destination: @MainActor @Sendable () -> Destination
    var body: some View {
        RouteLink(destination: destination) {
            HStack(spacing: 10) {
                MonogramIcon(seed: title, label: SourceLabel(title), size: 36, systemImage: symbol)
                    .frame(width: 36, height: 48)
                Text(title).font(.system(size: 19, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(12).frame(maxWidth: .infinity, minHeight: 78, alignment: .leading)
            .localGlassSurface(cornerRadius: 22)
            .contentShape(RoundedRectangle(cornerRadius: 22))
        }.buttonStyle(.plain).accessibilityIdentifier("settings." + title)
    }
}

struct LocalHomeSettingsView: View {
    @AppStorage(LocalHomeDestination.key) private var destination = LocalHomeDestination.home
    @AppStorage("local.home.continueWatching") private var recent = true
    var body: some View {
        SettingsPage(title: "首页", symbol: "house.fill") {
            LocalAppearanceSettingsSection()
            SettingsGroup(title: "首页") {
                Picker("默认打开", selection: $destination) {
                    ForEach(LocalHomeDestination.allCases) { Text($0.title).tag($0) }
                }
                Toggle("继续观看", isOn: $recent)
            }
            LocalHTMLHomeSettingsSection()
        }
    }
}

struct LocalAboutView: View {
    @Environment(Updates.self) private var updates
    @Environment(Store.self) private var store
    var body: some View {
        WithPerceptionTracking {
            SettingsPage(title: "关于", symbol: "info.circle") {
                SettingsGroup {
                    LabeledContent("版本", value: updates.current)
                    LabeledContent("构建", value: String(updates.build))
                    Text("iOS 16.2 本地维护版").foregroundStyle(.secondary)
                }
                SettingsGroup {
                    SettingsLinkRow(symbol: "doc.plaintext", title: "开源许可") { LicensesView() }
                    SettingsLinkRow(symbol: "stethoscope", title: "诊断") { DiagnosticsView() }
                    SettingsLinkRow(symbol: "hand.raised", title: "数据与隐私") { LocalDataSettingsView() }
                }
            }
        }
    }
}

/// WebHTV viewing-record sync. The same section also exists in FormSettingsView,
/// but that surface is unreachable from the iPad settings grid, so the controls
/// live here too, bound to the same AppStorage keys.
private struct LocalWebHTVSyncSettingsView: View {
    @Environment(Store.self) private var store
    @AppStorage(WebHTVSync.enabledKey) private var syncsWithWebHTV = false
    @AppStorage(WebHTVSync.addressKey) private var webHTVSyncAddress = ""
    @AppStorage(WebHTVSync.tokenKey) private var webHTVSyncToken = ""
    var body: some View {
        SettingsPage(title: "观影记录同步", symbol: "arrow.triangle.2.circlepath") {
            SettingsGroup(footer: "与手机、车机 WebHTV 共用自建同步服务器：播放进度自动上报，打开 App 时拉取其他设备的记录。填服务器根地址即可。") {
                Toggle("观影记录同步", isOn: $syncsWithWebHTV)
                    .appOnChange(of: syncsWithWebHTV) { _, on in if on { store.pullWebHTVSync() } }
                if syncsWithWebHTV {
                    TextField("同步服务器地址（https://…）", text: $webHTVSyncAddress)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onSubmit { store.pullWebHTVSync() }
                    SecureField("Token（可选）", text: $webHTVSyncToken)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onSubmit { store.pullWebHTVSync() }
                }
            }
        }
    }
}

private struct LocalDataSettingsView: View {
    @Environment(Store.self) private var store
    @AppStorage(CloudSync.enabledKey) private var sync = true
    var body: some View {
        SettingsPage(title: "数据与隐私", symbol: "hand.raised") {
            SettingsGroup {
                Toggle("iCloud 同步", isOn: $sync)
                    .appOnChange(of: sync) { _, enabled in store.cloudSync?.setEnabled(enabled) }
                Text("同步订阅、收藏与观看记录。内置 TMDB 保持可用，自定义服务在 TMDB 页面设置。")
                    .font(.system(size: 15)).foregroundStyle(.secondary)
            }
        }
    }
}
#endif
