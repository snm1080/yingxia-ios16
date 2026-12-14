#if os(iOS)
import SwiftUI
import Perception
import TVCore

struct TelegramHomeSourceList: View {
    let selected: Bool
    let channelID: String?
    let pick: (String?) -> Void
    private let library = TelegramLibrary.shared

    var body: some View {
        WithPerceptionTracking {
            let records = library.records
            let target = channelID.flatMap { id in
                records.firstIndex { $0.id == id }.map { records[$0 / 2 * 2].id }
            }
            LocalHomeSourceScrollView(target: channelID == nil ? "telegram-all" : target) {
                LazyVStack(spacing: 10) {
                    row("TG视频", subtitle: "全部频道", id: nil)
                        .id("telegram-all")
                    ForEach(Array(stride(from: 0, to: records.count, by: 2)), id: \.self) { index in
                        let first = records[index]
                        HStack(spacing: 10) {
                            row(first.title, subtitle: first.subtitle, id: first.id)
                            if index + 1 < records.count {
                                let second = records[index + 1]
                                row(second.title, subtitle: second.subtitle, id: second.id)
                            } else {
                                Color.clear.frame(minWidth: 0, maxWidth: .infinity)
                                    .accessibilityHidden(true)
                            }
                        }
                        .id(first.id)
                    }
                    if records.isEmpty {
                        Text("在 TG视频设置中订阅频道后，即可在这里选择。")
                            .font(.footnote).foregroundStyle(.secondary).padding(.vertical, 12)
                    }
                }.homeSourceScrollTargets().padding(.horizontal, 16).padding(.bottom, 16)
            }
        }
    }
    private func row(_ title: String, subtitle: String, id: String?) -> some View {
        let active = selected && channelID == id
        return Button { pick(id) } label: {
            Group {
                if id == nil {
                    // The caption sizes the row and is centered independently
                    // of the icon and whether a checkmark is present.
                    caption(title, subtitle: subtitle, centered: true)
                        .padding(.horizontal, 44)
                        .frame(minHeight: 34)
                        .overlay(alignment: .leading) {
                            MonogramIcon(seed: "telegram", label: SourceLabel(title), size: 34, systemImage: "paperplane.fill")
                        }
                        .overlay(alignment: .trailing) {
                            if active { Image(systemName: "checkmark.circle.fill").foregroundStyle(Brand.accent) }
                        }
                } else {
                    HStack(spacing: 10) {
                        MonogramIcon(seed: id ?? "telegram", label: SourceLabel(title), size: 34, systemImage: "paperplane.fill")
                        caption(title, subtitle: subtitle, centered: false)
                        if active { Image(systemName: "checkmark.circle.fill").foregroundStyle(Brand.accent) }
                    }
                }
            }
            .padding(10).frame(minWidth: 0, maxWidth: .infinity, minHeight: 64, alignment: .leading)
                .contentShape(RoundedRectangle(cornerRadius: 16))
        }.localSourceButton(selected: active)
            .accessibilityIdentifier("home.source.telegram." + (id ?? "all"))
            .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func caption(_ title: String, subtitle: String, centered: Bool) -> some View {
        VStack(alignment: centered ? .center : .leading, spacing: 3) {
            Text(title).font(.subheadline.weight(.semibold)).lineLimit(2)
            Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .multilineTextAlignment(centered ? .center : .leading)
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
    }
}
#endif
