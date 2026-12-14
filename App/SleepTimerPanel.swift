#if os(iOS)
import SwiftUI
import Perception
import TVCore

struct SleepTimerPanel: View {
    var item: SleepTimerItem
    var offersEnd = true
    var close: () -> Void
    @State private var customMinutes = ""
    private var timer: SleepTimer { .shared }

    var body: some View {
        WithPerceptionTracking {
            VStack(alignment: .leading, spacing: 14) {
                if timer.isOn {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        WithPerceptionTracking {
                            VStack(alignment: .leading, spacing: 4) {
                                if let remaining = timer.remaining(at: context.date) {
                                    Text(remaining).font(.title2.weight(.semibold)).monospacedDigit()
                                }
                                Text(timer.status(item: item)).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                } else {
                    Text("到点后音量会逐渐减小，播放暂停并保留当前位置。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    ForEach(SleepTimer.durations, id: \.self) { minutes in
                        choice("\(minutes) 分钟", selected: timer.minutes == minutes && timer.isOn) {
                            timer.start(minutes: minutes)
                        }
                    }
                    customDuration
                }
                if !customMinutes.isEmpty && PlaybackSleepSchedule.customMinutes(from: customMinutes) == nil {
                    Text("请输入 1–1440 的整数分钟。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if offersEnd {
                    choice(item.title, selected: timer.endsWithItem) { timer.stopAtEndOfItem() }
                }
                choice("关闭定时", selected: !timer.isOn) { timer.cancel() }
            }
            .accessibilityIdentifier("sleepTimer.choices")
        }
    }

    private var customDuration: some View {
        HStack(spacing: 4) {
            TextField("自定义分钟", text: $customMinutes)
                .textFieldStyle(.plain)
                .keyboardType(.numberPad).submitLabel(.done)
                .font(.subheadline).monospacedDigit()
                .accessibilityLabel("自定义定时分钟")
                .accessibilityIdentifier("sleepTimer.customMinutes")
                .onSubmit(startCustomDuration)
            Button(action: startCustomDuration) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3).frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(PlaybackSleepSchedule.customMinutes(from: customMinutes) == nil)
            .accessibilityLabel("设置自定义定时")
            .accessibilityIdentifier("sleepTimer.customConfirm")
        }
        .padding(.leading, 12)
        .frame(minHeight: 44)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
    }

    private func startCustomDuration() {
        guard let minutes = PlaybackSleepSchedule.customMinutes(from: customMinutes) else { return }
        timer.start(minutes: minutes)
        close()
    }

    private func choice(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button { action(); close() } label: {
            HStack(spacing: 8) {
                Text(title).font(.subheadline.weight(.medium)).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            }
            .padding(.horizontal, 12).frame(minHeight: 44)
            .background(.primary.opacity(selected ? 0.12 : 0.05), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}
#endif
