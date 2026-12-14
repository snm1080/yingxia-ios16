import TVCore

extension Store {
    /// The compact picker already has the visible sources in subscription order.
    /// Keep both categories until their catalog/ownership/visibility changes.
    /// Popup layout and tab switches need no repeated URL normalization.
    func localHomeSources(in group: LocalSourceGroup) -> [Site] {
        guard let config = subscription else { localHomeSourcesCache = nil; return [] }
        let revision = localSourceMembershipRevision
        let hiddenRevision = hiddenSources.revision, orderRevision = sourceOrder.revision
        if let cached = localHomeSourcesCache, cached.revision == revision,
           cached.hiddenRevision == hiddenRevision, cached.orderRevision == orderRevision { return cached.groups[group] ?? [] }
        var owners: [String: LocalSourceGroup] = [:]
        for entry in subscriptions where entry.enabled {
            guard let document = documents[entry.address] else { continue }
            let origin = LocalHomeSourceSelection.stableOrigin(document.origin.absoluteString)
            if owners[origin] == nil { owners[origin] = localSourceGroups[entry.address] ?? .subscription }
        }
        var groups: [LocalSourceGroup: [Site]] = [:]
        for site in homeSourceSites(config) where !site.isBuiltIn {
            let origin = LocalHomeSourceSelection.stableOrigin(site.origin(or: config.origin).absoluteString)
            let category = owners[origin] ?? (site.runtime == .python ? .python : .subscription)
            groups[category, default: []].append(site)
        }
        localHomeSourcesCache = (revision, hiddenRevision, orderRevision, groups)
        return groups[group] ?? []
    }

    /// The import category owns navigation. A Python entry can itself contain a Node bundle,
    /// and an ordinary TVBox subscription can list Python alongside other script runtimes.
    func localSourceGroup(for site: Site) -> LocalSourceGroup {
        if let config = subscription {
            let origin = LocalHomeSourceSelection.stableOrigin(site.origin(or: config.origin).absoluteString)
            if let owner = subscriptions.first(where: {
                $0.enabled && documents[$0.address].map { LocalHomeSourceSelection.stableOrigin($0.origin.absoluteString) == origin } == true
            }) {
                return localSourceGroups[owner.address] ?? .subscription
            }
        }
        return site.runtime == .python ? .python : .subscription
    }
}
