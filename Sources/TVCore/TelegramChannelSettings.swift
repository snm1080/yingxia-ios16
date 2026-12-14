import Foundation

public struct TelegramChannelRecord: Codable, Identifiable, Equatable, Sendable {
    public let username: String
    public var actualTitle: String
    public var customName: String
    public var peerID: String?
    public var id: String { peerID.map { "peer:" + $0 } ?? username.lowercased() }
    public var channel: String { id }
    public var subtitle: String { username.isEmpty ? "私密频道" : "@" + username }
    public var title: String { customName.isEmpty ? (actualTitle.isEmpty ? "@" + username : actualTitle) : customName }
    public var address: URL { URL(string: "https://t.me/" + (peerID.map { "c/" + $0 } ?? id))! }
}

public struct TelegramChannelSettings: Codable, Equatable, Sendable {
    public static let key = "local.telegram.channels"
    public private(set) var records: [TelegramChannelRecord] = []
    public init() {}

    public static func load(defaults: UserDefaults = .standard) throws -> Self {
        guard let data = defaults.data(forKey: key) else { return Self() }
        let value = try JSONDecoder().decode(Self.self, from: data)
        var seen = Set<String>()
        guard value.records.allSatisfy({ isValid($0) && seen.insert($0.id).inserted }) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return value
    }
    public static func isValid(_ record: TelegramChannelRecord) -> Bool {
        if let peerID = record.peerID {
            return (1...20).contains(peerID.count) && peerID.allSatisfy { $0.isASCII && $0.isNumber }
                && (record.username.isEmpty || TelegramPublicPreview.isUsername(record.username))
        }
        return TelegramPublicPreview.isUsername(record.username)
    }
    public struct Batch: Sendable {
        public let channels: [String]
        public let duplicates: [String]
        public let invalid: [String]
    }
    public static func batch(_ text: String) -> Batch {
        var channels: [String] = [], duplicates: [String] = [], invalid: [String] = [], seen = Set<String>()
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，;；"))
        for input in text.components(separatedBy: separators).filter({ !$0.isEmpty }).prefix(500) {
            guard let channel = TelegramPublicPreview.channel(address: input) else { invalid.append(String(input.prefix(256))); continue }
            if seen.insert(channel.lowercased()).inserted { channels.append(channel) } else { duplicates.append(input) }
        }
        return Batch(channels: channels, duplicates: duplicates, invalid: invalid)
    }
    public mutating func upsertAccount(peerID: String, username: String, actualTitle: String) throws {
        let record = TelegramChannelRecord(username: username, actualTitle: String(actualTitle.prefix(256)), customName: "", peerID: peerID)
        guard Self.isValid(record) else { throw CocoaError(.coderInvalidValue) }
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            var updated = record; updated.customName = records[index].customName; records[index] = updated
        } else if !username.isEmpty {
            // Public account imports keep the same identity and anonymous preview
            // route as manually subscribed channels, including after logout.
            let name = records.first { $0.username.lowercased() == username.lowercased() }?.customName ?? ""
            try upsert(username: username, actualTitle: actualTitle, customName: name)
        } else { records.append(record) }
    }
    public mutating func rename(_ id: String, name: String) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].customName = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(256))
    }
    public mutating func updateTitle(_ id: String, title: String) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].actualTitle = String(title.prefix(256))
    }
    public func save(defaults: UserDefaults = .standard) throws {
        defaults.set(try JSONEncoder().encode(self), forKey: Self.key)
    }
    public func channels(selected id: String?) -> [TelegramChannelRecord] {
        guard let id else { return records }
        return records.filter { $0.id == id }
    }
    public mutating func upsert(username: String, actualTitle: String, customName: String) throws {
        guard TelegramPublicPreview.isUsername(username) else { throw CocoaError(.coderInvalidValue) }
        let record = TelegramChannelRecord(username: username, actualTitle: String(actualTitle.trimmingCharacters(in: .whitespacesAndNewlines).prefix(256)),
                                           customName: String(customName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(256)))
        if let index = records.firstIndex(where: { $0.id == record.id || $0.username.lowercased() == username.lowercased() }) {
            var updated = record; updated.peerID = records[index].peerID; records[index] = updated
        }
        else { records.append(record) }
    }
    public mutating func remove(_ id: String) { records.removeAll { $0.id == id } }
    public mutating func move(_ id: String, onto target: String) {
        guard id != target, let from = records.firstIndex(where: { $0.id == id }),
              let to = records.firstIndex(where: { $0.id == target }) else { return }
        let record = records.remove(at: from)
        records.insert(record, at: min(to, records.count))
    }
}
