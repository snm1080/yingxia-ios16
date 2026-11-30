import SwiftUI
import Perception
import TVCore

/// A channel's programme guide, in the WebHTV shape: a strip of days around today,
/// the selected day's programmes, and catchup playback for finished programmes when
/// the source declares it. Presented for channels whose source offers a guide the
/// template can be filled for; other channels never see the entry.
struct LiveGuideView: View {
    let source: LiveSource
    let channel: Channel
    /// Hands a chosen channel to the presenter, which starts it only once this
    /// sheet's dismissal has completed (see the presentation sites in LiveView):
    /// setting `store.playing` while the sheet is still up lets the dismissal
    /// swallow the player cover's presentation, leaving the session playing
    /// sound with no picture ever shown.
    let onPlay: (Channel) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var dayOffset = 0
    @State private var programs: [LiveProgram] = []
    @State private var loading = false
    @State private var failed = false

    private var days: [(offset: Int, date: Date)] {
        let today = Calendar.current.startOfDay(for: Date())
        return LiveGuide.dayOffsets.map { offset in
            (offset, Calendar.current.date(byAdding: .day, value: offset, to: today) ?? today)
        }
    }
    private var selectedDate: Date { days.first { $0.offset == dayOffset }?.date ?? Date() }

    var body: some View {
        WithPerceptionTracking {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    ChannelLogo(channel: channel)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(channel.name).font(.system(size: 21, weight: .semibold)).lineLimit(1)
                        Text(L10n.text("Programme Guide")).font(.system(size: 15)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button { dismiss() } label: { Image(systemName: "xmark").font(.system(size: 16, weight: .semibold)) }
                        .controlButton().accessibilityLabel(L10n.text("Close"))
                }
                ChipRow {
                    GlassGroup(spacing: 8) {
                        HStack(spacing: 8) {
                            ForEach(days, id: \.offset) { day in
                                WithPerceptionTracking {
                                    Chip(title: dayLabel(day.offset, day.date), selected: dayOffset == day.offset) { dayOffset = day.offset }
                                }
                            }
                        }
                    }.padding(.vertical, 4)
                }
                content
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .screenBackdrop()
            .task(id: dayOffset) { await load() }
        }
    }

    @ViewBuilder private var content: some View {
        if loading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if failed {
            VStack(spacing: 12) {
                AppContentUnavailableView(L10n.text("Unable to Load Programme Guide"), systemImage: "calendar")
                Button { Task { await load() } } label: { Label(L10n.text("Refresh"), systemImage: "arrow.clockwise") }
                    .controlButton()
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if programs.isEmpty {
            AppContentUnavailableView(L10n.text("No Programme Information"), systemImage: "calendar")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                WithPerceptionTracking {
                    LazyVStack(spacing: 8) {
                        WithPerceptionTracking {
                            ForEach(programs) { program in WithPerceptionTracking { row(program) } }
                        }
                    }.padding(4)
                }
            }
        }
    }

    private func row(_ program: LiveProgram) -> some View {
        let phase = program.phase(at: Date())
        let replayable = phase == .past && LiveGuide.replayable(program, source: source, at: Date())
        return Group {
            if phase == .live || replayable {
                Button { play(program, phase: phase) } label: { rowLabel(program, phase: phase, replayable: replayable) }
                    .buttonStyle(.plain)
            } else {
                rowLabel(program, phase: phase, replayable: replayable)
            }
        }
    }

    private func rowLabel(_ program: LiveProgram, phase: LiveProgram.Phase, replayable: Bool) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(timeText(program.start)).font(.system(size: 16, weight: .semibold)).monospacedDigit()
                Text(timeText(program.end)).font(.system(size: 13)).foregroundStyle(.secondary).monospacedDigit()
            }.frame(width: 52, alignment: .leading)
            Text(program.title).font(.system(size: 17)).lineLimit(2)
                .foregroundStyle(phase == .future ? .secondary : .primary)
            Spacer(minLength: 0)
            if phase == .live {
                Label(L10n.text("Live Now"), systemImage: "dot.radiowaves.left.and.right")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(Brand.rose)
            } else if replayable {
                Label(L10n.text("Replay"), systemImage: "play.circle")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentPanel()
        .contentShape(Rectangle())
    }

    private func play(_ program: LiveProgram, phase: LiveProgram.Phase) {
        let target: Channel
        switch phase {
        case .live:
            target = channel
        case .past:
            guard let url = LiveGuide.catchupURL(source: source, channel: channel, program: program) else { return }
            target = Channel(name: "\(channel.name) · \(program.title)", group: channel.group, url: url, logo: channel.logo,
                             tvgId: channel.tvgId, headers: channel.headers,
                             playback: PlaybackDescriptor(format: url.pathExtension, isLive: false))
        case .future:
            return
        }
        onPlay(target)
        dismiss()
    }

    private func load() async {
        loading = true; failed = false; programs = []
        defer { loading = false }
        do {
            let fetched = try await LiveGuideStore.shared.programs(source: source, channel: channel, date: selectedDate)
            guard !Task.isCancelled else { return }
            programs = fetched
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            // The store's fetch lines carry the built address and its real
            // host; this line used to parse the raw template for a host,
            // whose {name} braces make URL(string:) nil, so it always read
            // "host=-" and shadowed the store's truthful line as a twin.
            Diagnostics.shared.failure("live-guide", "epg load failed channel=\(channel.name)", error)
            programs = []
            failed = true
        }
    }

    private func dayLabel(_ offset: Int, _ date: Date) -> String {
        switch offset {
        case 0: return L10n.text("Today")
        case -1: return L10n.text("Yesterday")
        case 1: return L10n.text("Tomorrow")
        default:
            let formatter = DateFormatter()
            formatter.dateFormat = "M/d"
            return formatter.string(from: date)
        }
    }

    private func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}
