import Foundation
import TVCore

/// Process-local identity for retained source pages and their asynchronous rows.
/// Site's Hashable conformance intentionally hashes only its key, so it cannot
/// distinguish a refreshed script, extension or subscription owner here.
@MainActor enum LocalCatalogIdentity {
    private struct Slot: Hashable {
        let key: String
        let origin: URL
        let spider: URL?
    }
    private struct Snapshot: Equatable {
        let name: String
        let type: Int
        let api: String
        let raw: [String: JSONValue]
        let runtime: SourceRuntime?
    }
    private struct Cached {
        let snapshot: Snapshot
        let identity: String
        var accessed: UInt64
    }
    private static var cache: [Slot: Cached] = [:]
    private static var clock: UInt64 = 0

    static func key(site: Site, origin: URL, jarURL: URL?) -> String {
        let slot = Slot(key: site.key, origin: site.origin(or: origin), spider: site.spider(or: jarURL))
        let snapshot = Snapshot(name: site.name, type: site.type, api: site.api, raw: site.raw, runtime: site.detectedRuntime)
        clock &+= 1
        if let cached = cache[slot], cached.snapshot == snapshot {
            cache[slot]?.accessed = clock
            return cached.identity
        }
        // SwiftUI can ask for the same identity on every dock/layout update.
        // Retain the value snapshot so unchanged dictionary storage avoids a new
        // JSON traversal, sort or serialization on those reads.
        var hasher = Hasher()
        hasher.combine(slot)
        hasher.combine(site.name)
        hasher.combine(site.type)
        hasher.combine(site.api)
        combine(.object(site.raw), into: &hasher)
        hasher.combine(site.detectedRuntime)
        let identity = String(hasher.finalize())
        cache[slot] = Cached(snapshot: snapshot, identity: identity, accessed: clock)
        if cache.count > 64, let oldest = cache.min(by: { $0.value.accessed < $1.value.accessed })?.key {
            cache[oldest] = nil
        }
        return identity
    }

    private static func combine(_ value: JSONValue, into hasher: inout Hasher) {
        switch value {
        case .string(let text):
            hasher.combine(0); hasher.combine(text)
        case .number(let number):
            hasher.combine(1); hasher.combine(number)
        case .bool(let flag):
            hasher.combine(2); hasher.combine(flag)
        case .object(let object):
            hasher.combine(3); hasher.combine(object.count)
            for key in object.keys.sorted() {
                hasher.combine(key)
                if let value = object[key] { combine(value, into: &hasher) }
            }
        case .array(let values):
            hasher.combine(4); hasher.combine(values.count)
            for value in values { combine(value, into: &hasher) }
        case .null:
            hasher.combine(5)
        }
    }
}
