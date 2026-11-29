import Foundation

/// One programme in a channel's guide, with absolute local start and end times.
public struct LiveProgram: Identifiable, Hashable, Sendable {
    public let title: String
    public let start: Date
    public let end: Date
    public var id: String { "\(Int(start.timeIntervalSince1970))|\(title)" }
    public init(title: String, start: Date, end: Date) {
        self.title = title; self.start = start; self.end = end
    }
    public enum Phase { case past, live, future }
    public func phase(at now: Date) -> Phase {
        if now < start { return .future }
        if now < end { return .live }
        return .past
    }
}

/// Programme-guide plumbing for live sources that declare one, in the FongMi shape:
/// the source's `epg` address template carries `{id}` (the channel's tvg-id) and
/// `{date}` (yyyy-MM-dd) placeholders and answers one day of programmes as JSON;
/// its `catchup` declaration turns a finished programme into a replay address.
public enum LiveGuide {
    /// Days the guide offers around today: a week back plus tomorrow, the range WebHTV's epg7 build uses.
    public static let dayOffsets: [Int] = Array(-6...1)

    public static func dateString(for date: Date, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    public static func epgURL(source: LiveSource, channel: Channel, date: Date) -> URL? {
        guard let template = source.epg, let tvgId = channel.tvgId, !tvgId.isEmpty else { return nil }
        let text = template
            .replacingOccurrences(of: "{id}", with: tvgId)
            .replacingOccurrences(of: "{date}", with: dateString(for: date))
        return (try? WebAddress.resolve(text, relativeTo: source.url)) ?? URL(string: text)
    }

    private struct Response: Decodable {
        let date: String?
        let epg_data: [Entry]?
    }
    private struct Entry: Decodable {
        let title: String?
        let start: String?
        let end: String?
    }

    /// Parses one day's answer: `{"date": "yyyy-MM-dd", "epg_data": [{"title", "start": "HH:mm:ss", "end": "HH:mm:ss"}]}`.
    /// Times are read in the local time zone on the requested day.
    public static func programs(from data: Data, day: Date, calendar: Calendar = .current) throws -> [LiveProgram] {
        let response = try JSONDecoder().decode(Response.self, from: data)
        let dayStart = calendar.startOfDay(for: day)
        return (response.epg_data ?? []).compactMap { entry in
            guard let title = entry.title,
                  let start = time(entry.start, on: dayStart, calendar: calendar),
                  let end = time(entry.end, on: dayStart, calendar: calendar) else { return nil }
            // A programme ending at or before it starts runs past midnight.
            let resolvedEnd = end > start ? end : calendar.date(byAdding: .day, value: 1, to: end) ?? end
            return LiveProgram(title: title, start: start, end: resolvedEnd)
        }.sorted { $0.start < $1.start }
    }

    private static func time(_ text: String?, on dayStart: Date, calendar: Calendar) -> Date? {
        guard let text else { return nil }
        // Accept "HH:mm:ss" and "HH:mm", or the time tail of a longer stamp.
        let tail = text.split(separator: " ").last.map(String.init) ?? text
        let parts = tail.split(separator: ":").map { Int($0) }
        guard parts.count >= 2, let hour = parts[0], let minute = parts[1],
              (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        let second = parts.count > 2 ? (parts[2] ?? 0) : 0
        guard (0..<60).contains(second) else { return nil }
        return calendar.date(byAdding: DateComponents(hour: hour, minute: minute, second: second), to: dayStart)
    }

    /// Whether a finished programme sits inside the source's declared catchup window.
    public static func replayable(_ program: LiveProgram, source: LiveSource, at now: Date, calendar: Calendar = .current) -> Bool {
        guard let declared = source.catchup?.source, !declared.isEmpty else { return false }
        guard let days = source.catchup?.days, days > 0 else { return true }
        let age = calendar.dateComponents([.day], from: calendar.startOfDay(for: program.start),
                                          to: calendar.startOfDay(for: now)).day ?? 0
        return age < days
    }

    /// The replay address for a finished programme, or nil when the source declares no catchup.
    public static func catchupURL(source: LiveSource, channel: Channel, program: LiveProgram) -> URL? {
        guard let catchup = source.catchup, let template = catchup.source, !template.isEmpty else { return nil }
        let formatted = format(template, begin: program.start, end: program.end)
        if (catchup.type ?? "append").lowercased() == "append" {
            return URL(string: channel.url.absoluteString + formatted)
        }
        // Other types treat the formatted template as the address itself when it is one;
        // otherwise they fall back to appending, like the append type.
        if let url = URL(string: formatted), url.scheme != nil { return url }
        return URL(string: channel.url.absoluteString + formatted)
    }

    /// FongMi placeholder substitution: `${(b)timestamp}` and `${(e)timestamp}` are the
    /// begin/end epoch seconds; any other `${(b)…}` / `${(e)…}` body is a date-format
    /// pattern applied to the begin/end time in the local time zone.
    static func format(_ template: String, begin: Date, end: Date) -> String {
        var result = template
        for (marker, date) in [("b", begin), ("e", end)] {
            let needle = "${(\(marker))"
            while let open = result.range(of: needle),
                  let close = result.range(of: "}", range: open.upperBound..<result.endIndex) {
                let pattern = String(result[open.upperBound..<close.lowerBound])
                let value: String
                if pattern == "timestamp" {
                    value = String(Int(date.timeIntervalSince1970))
                } else {
                    let formatter = DateFormatter()
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    formatter.timeZone = .current
                    formatter.dateFormat = pattern
                    value = formatter.string(from: date)
                }
                result.replaceSubrange(open.lowerBound..<close.upperBound, with: value)
            }
        }
        return result
    }
}

/// Fetches programme guides and keeps them in memory per source, channel and day
/// for the life of the process, so flipping between days does not refetch.
public actor LiveGuideStore {
    public static let shared = LiveGuideStore()
    private var cache: [String: [LiveProgram]] = [:]
    public init() {}

    public func programs(source: LiveSource, channel: Channel, date: Date, http: HTTPClient = HTTPClient()) async throws -> [LiveProgram] {
        let key = source.id + "|" + (channel.tvgId ?? "") + "|" + LiveGuide.dateString(for: date)
        if let cached = cache[key] { return cached }
        guard var url = LiveGuide.epgURL(source: source, channel: channel, date: date) else { return [] }
        #if os(iOS) || os(tvOS)
        // The template's host is the bundle address the entry was written
        // against; relocate it to the port the bundle listens on now (#485).
        if url.scheme == "http", ["127.0.0.1", "localhost"].contains(url.host ?? ""),
           let relocated = await EmbeddedNodeHost.shared.relocate(url) { url = relocated }
        #endif
        let (data, _) = try await http.get(url, headers: source.headers)
        let programs = try LiveGuide.programs(from: data, day: date)
        cache[key] = programs
        return programs
    }
}
