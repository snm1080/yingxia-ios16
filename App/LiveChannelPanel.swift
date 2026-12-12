#if os(iOS)
import SwiftUI
import Perception
import TVCore

/// WebHTV-style live channel switcher: a panel from the left edge with the
/// group options in a column on the far left （收藏 first, then the playlist's
/// groups in playlist order) and the channels beside them （台号 + logo + 台名）.
/// Tapping a channel switches immediately; the current channel is highlighted
/// and scrolled into view. Live only — the player opens it on a left-side tap.
struct LiveChannelPanel: View {
    /// The current source's channels in playlist order (empty while loading
    /// or when the source could not be resolved).
    let channels: [Channel]
    /// Saved live favorites, shown as the 收藏 group when non-empty.
    let favorites: [Channel]
    let current: Channel
    let loading: Bool
    /// nil selects 收藏； otherwise the playlist group name.
    @Binding var selectedGroup: String?
    let pick: (Channel) -> Void
    let activity: () -> Void

    private var groups: [String] {
        var seen: [String] = []
        for channel in channels where !seen.contains(channel.group) { seen.append(channel.group) }
        return seen
    }

    private var listed: [Channel] {
        if let selectedGroup { return channels.filter { $0.group == selectedGroup } }
        return favorites
    }

    static func isCurrent(_ channel: Channel, _ current: Channel) -> Bool {
        channel.id == current.id
            || (channel.name == current.name && channel.group == current.group
                && channel.url.path == current.url.path)
    }

    /// 台号 is the channel's place in the whole playlist, as WebHTV numbers
    /// them; favorites number within the favorites list.
    private func number(for channel: Channel) -> Int {
        let pool = selectedGroup == nil ? favorites : channels
        return (pool.firstIndex { Self.isCurrent($0, channel) } ?? 0) + 1
    }

    var body: some View {
        WithPerceptionTracking {
            HStack(spacing: 0) {
                groupColumn
                Divider().opacity(0.35)
                channelColumn
            }
            .foregroundStyle(.white.opacity(0.96))
            .localPlayerGlassSurface(cornerRadius: 22)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .environment(\.colorScheme, .dark)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("player.liveChannels")
        }
    }

    private var groupColumn: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 8) {
                if !favorites.isEmpty {
                    groupButton(title: "收藏", selected: selectedGroup == nil) {
                        selectedGroup = nil; activity()
                    }
                }
                ForEach(groups, id: \.self) { group in
                    WithPerceptionTracking {
                        groupButton(title: group.isEmpty ? "未分组" : group,
                                    selected: selectedGroup == group) {
                            selectedGroup = group; activity()
                        }
                    }
                }
            }.padding(10)
        }.frame(width: 96)
    }

    private func groupButton(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: selected ? .semibold : .regular))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(selected ? Color.white.opacity(0.92) : Color.white.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .foregroundStyle(selected ? Color.black.opacity(0.85) : Color.white.opacity(0.92))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private var channelColumn: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 8) {
                    if loading && listed.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在加载频道…").font(.system(size: 16))
                        }.padding(.vertical, 24)
                    } else if listed.isEmpty {
                        Text("没有可切换的频道").font(.system(size: 16)).foregroundStyle(.secondary)
                            .padding(.vertical, 24)
                    }
                    ForEach(listed) { channel in
                        WithPerceptionTracking {
                            channelRow(channel).id(channel.id)
                        }
                    }
                }.padding(10)
            }
            .onAppear { scrollToCurrent(proxy) }
            .appOnChange(of: selectedGroup) { _, _ in scrollToCurrent(proxy) }
        }
    }

    private func scrollToCurrent(_ proxy: ScrollViewProxy) {
        guard let target = listed.first(where: { Self.isCurrent($0, current) }) else { return }
        // Let the lazy stack lay out before scrolling, or the target row
        // may not exist yet on first open.
        DispatchQueue.main.async {
            proxy.scrollTo(target.id, anchor: .center)
        }
    }

    private func channelRow(_ channel: Channel) -> some View {
        let isCurrent = Self.isCurrent(channel, current)
        return Button { pick(channel) } label: {
            HStack(spacing: 12) {
                Text(String(format: "%03d", number(for: channel)))
                    .font(.system(size: 16, weight: .medium, design: .monospaced))
                    .foregroundStyle(isCurrent ? Color.black.opacity(0.7) : Color.white.opacity(0.75))
                    .frame(width: 40, alignment: .leading)
                ChannelLogo(channel: channel, size: 36)
                Text(channel.name)
                    .font(.system(size: 18, weight: isCurrent ? .semibold : .regular))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if isCurrent {
                    Image(systemName: "play.fill").font(.system(size: 13, weight: .semibold))
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(isCurrent ? Color.white.opacity(0.92) : Color.white.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .foregroundStyle(isCurrent ? Color.black.opacity(0.85) : Color.white.opacity(0.92))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel(channel.name)
            .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
    }
}
#endif
