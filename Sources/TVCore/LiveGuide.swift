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

/// The viewer's global programme-guide fallback (Settings › Live), for live sources
/// that declare no guide of their own. Stored in user defaults like the app's other
/// TVCore preferences; both values default to unset, which is exactly the behaviour
/// sources without an `epg` have always had, so nothing changes until it is filled in.
public enum LiveGuideSettings {
    public static let templateKey = "liveEPGTemplate"
    public static let bundleKey = "liveEPGBundle"
    /// The global EPG address template, in the source-level shape (`{id}` is the
    /// channel's tvg-id, `{name}` its display name, `{date}` is yyyy-MM-dd); nil
    /// when unset or blank, which turns the global guide off.
    public static var template: String? { stored(templateKey) }
    /// The bundle the global template is served by, named by the address that
    /// bundle's subscription was added with, when it is served by one at all;
    /// nil for a public address, which needs no waking.
    public static var bundle: String? { stored(bundleKey) }
    private static func stored(_ key: String) -> String? {
        let value = UserDefaults.standard.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }
}

/// Programme-guide plumbing for live sources that declare one, in the FongMi shape:
/// the source's `epg` address template carries `{id}` (the channel's tvg-id),
/// `{name}` (its display name) and `{date}` (yyyy-MM-dd) placeholders and answers
/// one day of programmes as JSON;
/// its `catchup` declaration turns a finished programme into a replay address.
/// A source without its own template falls back to the viewer's global one
/// (`LiveGuideSettings`); catchup is never global — it stays the source's own.
public enum LiveGuide {
    /// A template value as it may be used: trimmed of surrounding
    /// whitespace and newlines, nil when nothing usable remains.
    /// Templates are hand-edited inside source files and settings, and a
    /// stray trailing newline (Sam's NAS edit of the dltv templates left
    /// a literal one on the value) otherwise poisons the address built
    /// from it — the substitution still runs, but the result is not a
    /// URL the fetch can use. Every read of a template goes through
    /// here, so the cache key and the built address always agree.
    public static func trimmedTemplate(_ template: String?) -> String? {
        guard let trimmed = template?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// The template a guide fetch for this source runs under: the source's own when
    /// it declares one, otherwise the global setting's (nil when both are unset).
    public static func effectiveTemplate(for source: LiveSource) -> String? {
        trimmedTemplate(source.epg) ?? trimmedTemplate(LiveGuideSettings.template)
    }

    /// The bundle identity a guide fetch for this source wakes on a refused
    /// connection: the identity belongs to whichever configuration supplied the
    /// template — the source's own bundle for its own template, the global
    /// setting's bundle for the global template (the fetch is then made on behalf
    /// of a source that carries no identity of its own for this purpose).
    public static func effectiveBundle(for source: LiveSource) -> String? {
        source.epg != nil ? source.bundle : LiveGuideSettings.bundle
    }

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
        guard let template = effectiveTemplate(for: source) else { return nil }
        return epgURL(template: template, source: source, channel: channel, date: date)
    }

    /// The guide address one named template builds for this channel and
    /// day, whoever's template it is — the store's global-template
    /// fallback builds the same channel's address under the viewer's
    /// global template without disturbing the normal priority.
    static func epgURL(template: String, source: LiveSource, channel: Channel, date: Date) -> URL? {
        guard let template = trimmedTemplate(template), canFill(template, for: channel) else { return nil }
        // `{name}` lands in a query value and a channel name is display text —
        // often Chinese, sometimes carrying separators — so it is percent-encoded
        // for a query slot; `{id}` is a URL-safe tvg-id and stays verbatim, as
        // it always has. The name goes in last so nothing rewrites inside it.
        var queryValueAllowed = CharacterSet.urlQueryAllowed
        queryValueAllowed.remove(charactersIn: "&=+?#")
        let name = channel.name.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? channel.name
        let text = template
            .replacingOccurrences(of: "{id}", with: channel.tvgId ?? "")
            .replacingOccurrences(of: "{date}", with: dateString(for: date))
            .replacingOccurrences(of: "{name}", with: name)
        return (try? WebAddress.resolve(text, relativeTo: source.url)) ?? URL(string: text)
    }

    /// Whether a guide template can be filled for this channel: a template that
    /// asks for `{id}` needs the channel's tvg-id, while one that only names the
    /// channel (`{name}`) and the day works for every channel.
    public static func canFill(_ template: String, for channel: Channel) -> Bool {
        !template.contains("{id}") || !(channel.tvgId ?? "").isEmpty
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
        // The key names the channel itself — name first, tvgId only as a
        // supplement — plus the day and the effective template (the same
        // source and day can be answered by the source's own template or
        // by the global fallback, and a settings change must not be
        // served the other configuration's answer). Build 64: the key
        // used to carry the tvgId ALONE as the channel's identity, so
        // every channel in a source that shares a tvgId — or, the common
        // case, has none — collided into one entry: whichever channel
        // was opened first (CCTV8 in Sam's report) served its programmes
        // for all the others, and a channel the service does not index
        // (文物宝库, which the service answers empty, correctly) never
        // got its own fetch at all. An empty answer is a real answer:
        // it is cached and shown as empty, never topped up with another
        // channel's programmes.
        // Build 69: the source component of the key names the entry's
        // bundle identity (or its port-free address), not `source.id`'s
        // written address — an entry whose address was rewritten or
        // relocated between fetches keeps its cached programmes instead
        // of refetching under a new key. The template component is
        // port-free for the same reason.
        let key = source.name + "|" + (source.bundle ?? WorkerAddress.matchingKey(source.url)) + "|" + channel.name + "|" + (channel.tvgId ?? "") + "|" + LiveGuide.dateString(for: date)
            + "|" + WorkerAddress.matchingKey(LiveGuide.effectiveTemplate(for: source) ?? "")
        if let cached = cache[key] {
            Diagnostics.shared.record(.info, "live-guide", "epg cache hit key=\(key) count=\(cached.count)")
            return cached
        }
        var source = source
        #if os(iOS) || os(tvOS)
        // Build 69: the entry's own address is canonical now; make it
        // live before the template is filled, so a relative template
        // resolves against the base the bundle listens on. An absolute
        // canonical template is resolved after the fill, below.
        if WorkerAddress.isCanonical(source.url) {
            source = LiveSource(name: source.name, url: await WorkerAddress.resolve(source.url, http: http),
                                headers: source.headers, epg: source.epg, catchup: source.catchup, bundle: source.bundle)
        }
        #endif
        guard var url = LiveGuide.epgURL(source: source, channel: channel, date: date) else { return [] }
        #if os(iOS) || os(tvOS)
        // Build 69: a stored template is canonical now; resolve it to
        // the bundle's current base before the fetch (the wake-up retry
        // inside `liveData` remains the failure-path backstop).
        if WorkerAddress.isCanonical(url) { url = await WorkerAddress.resolve(url, http: http) }
        // The template's host is the bundle address the entry was written
        // against; relocate it to the port the bundle listens on now (#485).
        if url.scheme == "http", ["127.0.0.1", "localhost"].contains(url.host ?? ""),
           let relocated = await EmbeddedNodeHost.shared.relocate(url) { url = relocated }
        #endif
        let (data, _) = try await fetchGuide(url, source: source, channel: channel, date: date, http: http)
        let programs = try LiveGuide.programs(from: data, day: date)
        cache[key] = programs
        Diagnostics.shared.record(.info, "live-guide", "epg fetch done key=\(key) count=\(programs.count)")
        return programs
    }

    /// The guide fetch itself, with one retry on a timeout and failure
    /// logging that names the host of the address actually fetched.
    /// Build 63: dltv's CCTV8 guide failed twice in one morning with
    /// NSURLErrorDomain -1001 while the service answered the very URL
    /// this store builds (ch=CCTV8电视剧, the source's own template) in
    /// ~1 s from outside, redirect included — the URL construction, the
    /// encoding and the single-request fetch path all check out, so the
    /// stall sits on the path between the device and the service, which
    /// no app code controls. What the app can do is not let one stalled
    /// attempt fail the whole guide: a timeout earns one fresh attempt
    /// (a fresh connection, and a second full timeout budget), and both
    /// the retry and a final failure are logged here with the built
    /// URL's real host — the view's older failure line parses the raw
    /// template, whose {name} braces make URL(string:) nil, so its host
    /// always read "-", which sent one diagnosis chasing a logging
    /// artifact instead of the fetch.
    ///
    /// Build 64: the build-63 export showed the retry is not always
    /// enough — a third-party template host (epg.112114.xyz, dltv's
    /// EPG直播 group) burned two full 25 s budgets back to back while
    /// answering in under a second from outside, and the viewer's own
    /// global template (his own service) stayed healthy throughout. So
    /// when the source's own template times out and the retry fails too,
    /// the same channel is fetched once under the global template, when
    /// one is set and differs from the source's own. Failure-only: the
    /// normal priority (source's own template first) is untouched. The
    /// full built address — channel name included — is logged at fetch
    /// start and on the fallback, so an export shows exactly what was
    /// asked of which service.
    private func fetchGuide(_ url: URL, source: LiveSource, channel: Channel, date: Date, http: HTTPClient) async throws -> (Data, URL) {
        let identity = LiveGuide.effectiveBundle(for: source)
        Diagnostics.shared.record(.info, "live-guide", "epg fetch url=\(url.absoluteString)")
        do {
            return try await http.liveData(url, source: source, bundleIdentity: identity)
        } catch let error as URLError where error.code == .timedOut {
            Diagnostics.shared.record(.warning, "live-guide", "epg timeout host=\(url.host() ?? "-") path=\(url.path); retrying once")
            try? await Task.sleep(for: .seconds(1))
            do {
                let answer = try await http.liveData(url, source: source, bundleIdentity: identity)
                Diagnostics.shared.record(.info, "live-guide", "epg recovered after retry host=\(url.host() ?? "-")")
                return answer
            } catch {
                if let answer = await globalTemplateFallback(source: source, channel: channel, date: date, http: http) { return answer }
                Diagnostics.shared.failure("live-guide", "epg host=\(url.host() ?? "-")", error)
                throw error
            }
        } catch {
            Diagnostics.shared.failure("live-guide", "epg host=\(url.host() ?? "-")", error)
            throw error
        }
    }

    /// One fetch of the same channel's guide under the viewer's global
    /// template, for when the source's own template host has black-holed
    /// two attempts in a row. Only a source that declares its own
    /// template can fall back at all (a source without one already runs
    /// under the global template), and only to a global template that is
    /// set, differs from the source's own, and can be filled for this
    /// channel. Nil when no fallback applies or the fallback fetch fails
    /// too; the outcome is logged either way.
    private func globalTemplateFallback(source: LiveSource, channel: Channel, date: Date, http: HTTPClient) async -> (Data, URL)? {
        guard let own = LiveGuide.trimmedTemplate(source.epg), let global = LiveGuide.trimmedTemplate(LiveGuideSettings.template), global != own,
              let url = LiveGuide.epgURL(template: global, source: source, channel: channel, date: date) else { return nil }
        Diagnostics.shared.record(.warning, "live-guide", "epg falling back to global template url=\(url.absoluteString)")
        do {
            let answer = try await http.liveData(url, source: source, bundleIdentity: LiveGuideSettings.bundle)
            Diagnostics.shared.record(.info, "live-guide", "epg recovered via global fallback host=\(url.host() ?? "-")")
            return answer
        } catch {
            Diagnostics.shared.failure("live-guide", "epg global fallback host=\(url.host() ?? "-")", error)
            return nil
        }
    }
}
