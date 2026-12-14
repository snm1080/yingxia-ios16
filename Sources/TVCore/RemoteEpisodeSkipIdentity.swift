import Foundation

/// Recheck cached matches before a remote timestamp is allowed to control playback.
public enum RemoteEpisodeSkipIdentity {
    public static func matches(title: String, year: String?, episodeName: String, matchedTitle: String,
                               originalTitle: String, matchedYear: Int?, chosen: Bool) -> Bool {
        if chosen { return true }
        func key(_ value: String) -> String {
            TMDBTitleMatching.key(value.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? value)
        }
        let aliases = title.components(separatedBy: CharacterSet(charactersIn: "/|／"))
        let keys = Set(([title] + aliases).map(key).filter { !$0.isEmpty })
        guard !keys.isDisjoint(with: [key(matchedTitle), key(originalTitle)].filter { !$0.isEmpty }) else { return false }
        // A later season can carry that season's year rather than the show's debut.
        if (LocalDetailEpisodeNumbers.numbers(title).season ?? LocalDetailEpisodeNumbers.numbers(episodeName).season ?? 1) <= 1,
           let sourceYear = TMDBTitleMatching.sourceYear(year, title: title, episodes: [episodeName]).flatMap(Int.init),
           let matchedYear, sourceYear != matchedYear { return false }
        return true
    }

    public static func episode(title: String, name: String, flag: String, seasons: [Int: Int], selectedSeason: Int?,
                               offset: Int, absolute: Bool) -> (season: Int, episode: Int)? {
        guard !LocalDetailEpisodeNumbers.isExtra(name), (-10_000...10_000).contains(offset) else { return nil }
        let explicit = LocalDetailEpisodeNumbers.numbers(name)
        // Parse each evidence source separately: joining them would hide a conflicting season.
        var evidence = Set([explicit.season, LocalDetailEpisodeNumbers.numbers(title).season,
                            LocalDetailEpisodeNumbers.numbers(flag).season, selectedSeason].compactMap { $0 })
        for text in [title, name, flag] {
            guard let found = seasonEvidence(text) else { return nil }
            evidence.formUnion(found)
        }
        guard evidence.count <= 1 else { return nil }
        let ordinary = seasons.filter { $0.key > 0 }
        guard let season = evidence.first ?? (ordinary.count == 1 && ordinary[1] != nil ? 1 : nil), season > 0,
              let count = ordinary[season], let rawEpisode = explicit.episode else { return nil }
        let mapped = rawEpisode.addingReportingOverflow(offset)
        guard !mapped.overflow else { return nil }
        var episode = mapped.partialValue
        if absolute {
            let previous = ordinary.filter { $0.key < season }
            guard previous.count == season - 1, previous.values.allSatisfy({ $0 > 0 && $0 < 100_000 }) else { return nil }
            episode -= previous.values.reduce(0, +)
        }
        guard episode > 0, count == 0 || episode <= count else { return nil }
        return (season, episode)
    }

    /// The general episode parser returns the first pair. A skip identity must
    /// also see every season marker and condensed range in a collection label.
    private static func seasonEvidence(_ value: String) -> Set<Int>? {
        let value = value.precomposedStringWithCompatibilityMapping
        let numeral = #"[零〇一二两兩三四五六七八九十百千万萬\d]+"#
        let markers = #"(?<![a-z\d])(?:Seasons?[ ._-]*|S[ ._-]*)\d{1,3}(?!\d)|第\s*"# + numeral + #"\s*[季部]|(?<![a-z\d])\d{1,3}\s*[x×]\s*\d{1,4}(?!\d)"#
        let ranges = [
            #"(?<![a-z\d])(?:Seasons?[ ._-]*|S[ ._-]*)(\d{1,3})\s*[-~～至到、&,/]\s*(?:(?:Seasons?|S)[ ._-]*)?(\d{1,3})(?!\d)"#,
            #"第\s*("# + numeral + #")\s*[-~～至到、&/,]\s*(?:第\s*)?("# + numeral + #")\s*[季部]"#
        ]
        for pattern in ranges {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            for match in regex.matches(in: value, range: NSRange(value.startIndex..., in: value)) {
                guard let left = Range(match.range(at: 1), in: value), let right = Range(match.range(at: 2), in: value) else { continue }
                let first = LocalDetailEpisodeNumbers.numbers("第" + value[left] + "季").season
                let last = LocalDetailEpisodeNumbers.numbers("第" + value[right] + "季").season
                if first != last { return nil }
            }
        }
        guard let regex = try? NSRegularExpression(pattern: markers, options: .caseInsensitive) else { return [] }
        return Set(regex.matches(in: value, range: NSRange(value.startIndex..., in: value)).compactMap { match in
            guard let range = Range(match.range, in: value) else { return nil }
            let marker = String(value[range]).replacingOccurrences(of: "Seasons", with: "Season", options: .caseInsensitive)
            return LocalDetailEpisodeNumbers.numbers(marker).season
        })
    }
}
