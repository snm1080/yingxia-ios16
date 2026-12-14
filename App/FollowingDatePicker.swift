#if os(iOS)
import SwiftUI
import TVCore

/// iOS 16-compatible date strip. Its center date is also the agenda's selection.
struct FollowingDatePicker: View {
    @Binding var selectedDate: String
    let counts: [String: Int]
    @State private var expanded = false
    @State private var month = Date()
    @State private var dragStart: String?
    @State private var dragOffset: CGFloat = 0

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                if expanded {
                    Button { moveMonth(-1) } label: { Image(systemName: "chevron.left").frame(width: 44, height: 44) }
                        .accessibilityLabel("上个月")
                } else { Color.clear.frame(width: 44, height: 44) }
                Spacer(minLength: 0)
                Button {
                    month = AirDate.date(selectedDate) ?? Date()
                    withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Text(expanded ? month : (AirDate.date(selectedDate) ?? Date()), format: .dateTime.year().month(.wide))
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                    }.font(.headline).frame(minHeight: 44)
                }.buttonStyle(.plain).accessibilityLabel(expanded ? "收起日历" : "展开完整日历")
                Spacer(minLength: 0)
                if expanded {
                    Button { moveMonth(1) } label: { Image(systemName: "chevron.right").frame(width: 44, height: 44) }
                        .accessibilityLabel("下个月")
                } else {
                    Button { select(AirDate.string()) } label: { Image(systemName: "calendar.badge.clock").frame(width: 44, height: 44) }
                        .accessibilityLabel("回到今天")
                }
            }
            if expanded { monthGrid } else { weekStrip }
        }
        .padding(12).background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
    }

    private var weekStrip: some View {
        GeometryReader { geometry in
            let cell = geometry.size.width / 7
            VStack(spacing: 5) {
                HStack(spacing: 0) {
                    ForEach(AirDate.week(centeredOn: selectedDate), id: \.self) { key in
                        Text(weekday(key)).font(.caption).foregroundStyle(.secondary).frame(width: cell)
                    }
                }
                HStack(spacing: 0) {
                    ForEach((-7...7).compactMap { AirDate.offset(selectedDate, days: $0) }, id: \.self) { key in
                        dayButton(key).frame(width: cell)
                    }
                }
                .frame(width: cell * 15).offset(x: dragOffset)
                .frame(width: geometry.size.width).clipped()
                .contentShape(Rectangle())
                .simultaneousGesture(DragGesture(minimumDistance: 12)
                    .onChanged { value in
                        guard cell > 0, abs(value.translation.width) > abs(value.translation.height) else { return }
                        if dragStart == nil { dragStart = selectedDate }
                        let steps = Int((-value.translation.width / cell).rounded())
                        if let start = dragStart, let next = AirDate.offset(start, days: steps) { selectedDate = next }
                        dragOffset = value.translation.width + CGFloat(steps) * cell
                    }
                    .onEnded { value in
                        guard let start = dragStart, cell > 0 else { return }
                        let steps = max(-365, min(365, Int((-value.predictedEndTranslation.width / cell).rounded())))
                        if let next = AirDate.offset(start, days: steps) { selectedDate = next }
                        dragStart = nil
                        withAnimation(.easeOut(duration: 0.18)) { dragOffset = 0 }
                    })
            }
        }.frame(height: 68)
        .accessibilityIdentifier("following.week")
        .accessibilityAdjustableAction { direction in
            let delta = direction == .increment ? 1 : -1
            if let next = AirDate.offset(selectedDate, days: delta) { select(next) }
        }
    }

    private var monthGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 7), spacing: 5) {
            ForEach(Array(["一", "二", "三", "四", "五", "六", "日"].enumerated()), id: \.offset) { _, label in
                Text(label).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(monthDays.enumerated()), id: \.offset) { _, key in
                if let key { dayButton(key) } else { Color.clear.frame(height: 44) }
            }
        }
    }

    private func dayButton(_ key: String) -> some View {
        Button { select(key); expanded = false } label: {
            VStack(spacing: 4) {
                Text(String(Int(key.suffix(2)) ?? 1)).font(.subheadline.weight(key == selectedDate ? .bold : .regular))
                Circle().fill((counts[key] ?? 0) > 0 ? Color.accentColor : Color.clear).frame(width: 5, height: 5)
            }.frame(maxWidth: .infinity, minHeight: 44)
                .background(selectedDate == key ? Color.accentColor.opacity(0.17) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(key == AirDate.string() ? Color.accentColor.opacity(0.6) : Color.clear))
        }.buttonStyle(.plain)
            .accessibilityLabel("\(key)，\(counts[key] ?? 0) 集播出")
            .accessibilityAddTraits(selectedDate == key ? [.isSelected] : [])
    }
    private func select(_ key: String) { selectedDate = key; dragStart = nil; dragOffset = 0 }
    private func weekday(_ key: String) -> String {
        let index = AirDate.calendar().component(.weekday, from: AirDate.date(key) ?? Date()) - 1
        return ["日", "一", "二", "三", "四", "五", "六"][index]
    }
    private var monthDays: [String?] {
        let calendar = AirDate.calendar()
        guard let interval = calendar.dateInterval(of: .month, for: month), let range = calendar.range(of: .day, in: .month, for: month) else { return [] }
        let offset = (calendar.component(.weekday, from: interval.start) + 5) % 7
        return (0..<42).map { index in
            let day = index - offset
            guard day >= 0, day < range.count, let date = calendar.date(byAdding: .day, value: day, to: interval.start) else { return nil }
            return AirDate.string(date)
        }
    }
    private func moveMonth(_ amount: Int) {
        if let next = AirDate.calendar().date(byAdding: .month, value: amount, to: month) { month = next }
    }
}
#endif
