#if os(iOS)
import SwiftUI
import UIKit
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
    /// Widest the panel may be (screen-derived cap from the player). The
    /// panel sizes to its content below this, WebHTV-style.
    var maxWidth: CGFloat = 460

    /// WebHTV classic selected row: colorSecondaryContainer (Silent deep
    /// purple #65537E) at alpha 0.85, near-white text. Not Brand.accent
    /// (grey-white) — Sam asked for the old line's purple.
    static let selectedPurple = Color(red: 0x65 / 255, green: 0x53 / 255, blue: 0x7E / 255)
        .opacity(0.85)

    private var groups: [String] {
        var seen: [String] = []
        for channel in channels where !seen.contains(channel.group) { seen.append(channel.group) }
        return seen
    }

    private var listed: [Channel] {
        if let selectedGroup { return channels.filter { $0.group == selectedGroup } }
        return favorites
    }

    // MARK: Adaptive widths (WebHTV sizes the panel to its content)

    private static func textWidth(_ text: String, size: CGFloat, weight: UIFont.Weight) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: size, weight: weight)]).width
    }

    /// Group column fits its longest title （港澳台-电影剧集 must not truncate):
    /// title + button inner padding + column padding, clamped.
    private var groupColumnWidth: CGFloat {
        var titles = groups.map { $0.isEmpty ? "未分组" : $0 }
        if !favorites.isEmpty { titles.append("收藏") }
        let longest = titles.map { Self.textWidth($0, size: 17, weight: .semibold) }.max() ?? 0
        return min(max(longest + 36, 84), 210)
    }

    /// Channel column fits 台号 + logo + the longest 台名 (capped, so one
    /// very long name cannot stretch the whole panel), no excess empty width.
    private var channelColumnWidth: CGFloat {
        let longest = (channels + favorites)
            .map { Self.textWidth($0.name, size: 18, weight: .semibold) }.max() ?? 72
        // column padding 20 + row padding 24 + 台号 40 + gaps 24 + logo 36
        // + play indicator allowance 20
        return 164 + min(longest, 150)
    }

    /// Content-sized panel width before the player's screen cap.
    var idealWidth: CGFloat { groupColumnWidth + 1 + channelColumnWidth }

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
            // Under the screen cap the panel is exactly content-wide; when
            // capped (narrow portrait), the group column keeps its fit and
            // the channel column takes what remains.
            let groupWidth = min(groupColumnWidth, maxWidth * 0.5)
            let channelWidth = min(channelColumnWidth, maxWidth - groupWidth - 1)
            HStack(spacing: 0) {
                groupColumn.frame(width: groupWidth)
                Divider().opacity(0.35)
                channelColumn.frame(width: channelWidth)
            }
            .foregroundStyle(.white.opacity(0.96))
            // Build 103 old-line (WebHTV classic) look: no black overlay
            // plate and a lighter material, so the video shows through;
            // the rows carry the contrast (purple selected, white 0.14
            // unselected), like selector_live_classic.
            .background {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(.ultraThinMaterial).opacity(0.45)
            }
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
        }
    }

    private func groupButton(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: selected ? .semibold : .regular))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(selected ? Self.selectedPurple : Color.white.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .foregroundStyle(Color.white.opacity(0.96))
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
                    .foregroundStyle(Color.white.opacity(0.75))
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
            .background(isCurrent ? Self.selectedPurple : Color.white.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .foregroundStyle(Color.white.opacity(0.96))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel(channel.name)
            .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
    }
}
#endif
