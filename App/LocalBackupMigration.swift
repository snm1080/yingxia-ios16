#if os(iOS)
import Foundation
import TVCore
import Darwin

/// File-backed v2 migration. A complete, scoped before-image is durable before
/// the first mutation and remains the recovery authority until commit succeeds.
@MainActor enum LocalBackupMigration {
    private static var busy = false
    private static var environment: LocalBackupAssets.Environment { .current }
    private static var root: URL { environment.support.appendingPathComponent("LocalBackups/v2", isDirectory: true) }
    private static var pending: URL { root.appendingPathComponent("pending", isDirectory: true) }
    private static var journal: LocalBackupJournal { LocalBackupJournal(root: root) }
    static var hasPendingRestore: Bool { journal.hasPending }
    static var undoAvailable: Bool { (try? undoDirectory()) != nil }
    static var undoDate: Date? {
        guard !hasPendingRestore, (try? undoDirectory()) != nil else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: journal.pointer.path)[.modificationDate]) as? Date
    }
    static func discardUndo() async {
        let diskJournal = journal
        await Task.detached(priority: .utility) { try? diskJournal.consumeUndo() }.value
    }

    static func export(_ store: Store, categories: Set<LocalBackupCategory>) async throws -> URL {
        guard !categories.isEmpty else { throw failure("请选择需要备份的内容。") }
        try begin(store)
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("Yingxia-export-" + UUID().uuidString, isDirectory: true)
        do {
            try await store.prepareForBackupMigration(categories)
            let package = try await snapshot(store, categories: categories, portable: true, directory: parent.appendingPathComponent("snapshot"))
            let formatter = DateFormatter(); formatter.dateFormat = "yyyyMMdd-HHmmss"
            let archive = parent.appendingPathComponent("映匣备份-" + formatter.string(from: Date()) + ".zip")
            try await work { try package.write(to: archive) }
            try await store.reloadAfterBackupMigration(categories)
            finish(store)
            await cleanup(package.directory)
            return archive
        } catch {
            let original = error
            try? await store.reloadAfterBackupMigration(categories)
            finish(store)
            await cleanup(parent)
            throw original
        }
    }
    static func inspect(_ url: URL) async throws -> LocalBackupPackage {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Yingxia-import-" + UUID().uuidString, isDirectory: true)
        let environment = environment
        do {
            return try await work {
                let package = try LocalBackupPackage.open(url, in: directory)
                try validate(package, environment: environment)
                return package
            }
        } catch { await cleanup(directory); throw error }
    }
    static func restore(_ package: LocalBackupPackage, categories: Set<LocalBackupCategory>, replacing: Bool, store: Store) async throws {
        let selected = categories.intersection(package.manifest.categories)
        guard !selected.isEmpty else { return }
        let environment = environment
        try await work { try validate(package, environment: environment) }
        try begin(store)
        defer { finish(store) }
        do {
            try await store.prepareForBackupMigration(selected)
            try await transact(LocalBackupAssets.selectingAssets(package, categories: selected), categories: selected, replacing: replacing, store: store)
            finish(store)
            store.scheduleBackupSourceActivation(selected)
        } catch {
            if !hasPendingRestore { try? await store.reloadAfterBackupMigration(selected) }
            throw error
        }
    }
    static func undo(_ store: Store) async throws {
        let previous = try await readJournal(undoDirectory())
        try begin(store)
        defer { finish(store) }
        do {
            try await store.prepareForBackupMigration(previous.manifest.categories)
            try await transact(previous, categories: previous.manifest.categories, replacing: true, store: store, exactFiles: true)
            let diskJournal = journal
            try await work { try diskJournal.consumeUndo() }
            await cleanup(previous.directory)
            finish(store)
            store.scheduleBackupSourceActivation(previous.manifest.categories)
        } catch {
            if !hasPendingRestore { try? await store.reloadAfterBackupMigration(previous.manifest.categories) }
            throw error
        }
    }
    static func recover(_ store: Store) async -> Bool {
        guard !busy else { return false }
        guard hasPendingRestore else { return true }
        busy = true
        store.importing = true; store.restoringBackup = true; store.backupRecoveryRequired = true
        store.cloudSync?.suspendForLocalRestore(true)
        defer { finish(store) }
        var recoveringCategories = Set(LocalBackupCategory.allCases)
        do {
            let journal = try await readJournal(pending)
            recoveringCategories = journal.manifest.categories
            try await store.prepareForBackupMigration(journal.manifest.categories)
            let transaction = try self.journal.record()
            try await apply(journal, categories: journal.manifest.categories, replacing: true, pruning: transaction.touched, store: store, exactFiles: true)
            try await store.reloadAfterBackupMigration(journal.manifest.categories)
            try syncDefaults(store)
            let diskJournal = self.journal
            try await work { try diskJournal.finishRollback() }
            finish(store)
            store.scheduleBackupSourceActivation(journal.manifest.categories)
            return true
        } catch {
            try? await store.prepareForBackupMigration(recoveringCategories)
            store.error = "上次恢复未完成，原始设置和文件日志已保留。请在备份迁移页面重试：" + error.localizedDescription
            return false
        }
    }
    private static func begin(_ store: Store) throws {
        guard !busy, !hasPendingRestore, !store.importing, !store.restoringBackup else {
            throw failure("正在导入、更新或恢复数据，请等待完成；未完成的恢复请先重试恢复日志。")
        }
        busy = true; store.importing = true; store.restoringBackup = true
        store.cloudSync?.suspendForLocalRestore(true)
    }
    private static func finish(_ store: Store) {
        busy = false
        let required = hasPendingRestore
        store.importing = required; store.restoringBackup = required; store.backupRecoveryRequired = required
        store.cloudSync?.suspendForLocalRestore(required)
    }
    private static func failure(_ message: String) -> NSError {
        NSError(domain: "LocalBackupMigration", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    private static func syncDefaults(_ store: Store) throws {
        guard store.backupDefaults.synchronize() else { throw failure("设置尚未写入存储，恢复日志已保留。") }
    }
    private static func undoDirectory() throws -> URL { try journal.undoDirectory() }
    private static func snapshot(_ store: Store, categories: Set<LocalBackupCategory>, portable: Bool, directory: URL) async throws -> LocalBackupPackage {
        var payload = LocalBackupPayload()
        let encoder = JSONEncoder()
        if categories.contains(.history) { payload.history = try store.playbackHistory.entries.map(encoder.encode) }
        if categories.contains(.favorites) { payload.favorites = try store.favorites.items.map(encoder.encode) }
        if !categories.isDisjoint(with: [.sources, .python]) {
            let entries = store.subscriptions.filter { selected(store.localSourceGroups[$0.address] ?? .subscription, categories: categories) }
            payload.subscriptions = try encoder.encode(entries)
            payload.sourceGroups = try encoder.encode(store.localSourceGroups.filter { address, group in selected(group, categories: categories) && entries.contains(where: { $0.address == address }) })
            let records = try await LocalSourceLibrary.shared.records().filter { selected($0.group, categories: categories) }
            payload.sourceRecords = try records.map { record in
                if !portable { return try encoder.encode(record) }
                let saved = LocalSourceRecord(id: record.id, group: record.group, format: record.format, version: record.version,
                    entry: record.entry, input: record.input.allSatisfy({ ["http", "https"].contains($0.scheme?.lowercased() ?? "") }) ? record.input : [], bookmarks: nil, name: record.name,
                    importedAt: record.importedAt, updatedAt: record.updatedAt)
                return try encoder.encode(saved)
            }
            if !portable {
                let addresses = Set(entries.map(\.address))
                payload.documents = try store.documents.filter { addresses.contains($0.key) }.mapValues(encoder.encode)
            }
        }
        if categories.contains(.liveSubscriptions) { payload.liveSnapshot = try IPTVLibrary.shared.migrationSnapshot(linksOnly: portable) }
        var settings: [String: Data] = [:]
        for (key, value) in store.backupDefaults.dictionaryRepresentation() {
            guard let category = LocalBackupSelectionPolicy.category(for: key), categories.contains(category) else { continue }
            var value = value
            if portable, key == LocalMediaBadgeStore.key, let data = value as? Data,
               var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let sources = object["sources"] as? [[String: Any]] {
                object["sources"] = sources.map { source in
                    var source = source
                    if let address = source["address"] as? String, let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? "") { source["data"] = "" }
                    return source
                }
                value = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            }
            // External file document grants are process/container-specific. Managed
            // copies and relative filenames carry local imports between devices.
            if portable, ["musicExtensions", "musicLXSources"].contains(key), let data = value as? Data,
               var records = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for index in records.indices {
                    if let origin = records[index]["origin"] as? String, URL(string: origin)?.isFileURL == true { records[index].removeValue(forKey: "origin") }
                }
                value = try JSONSerialization.data(withJSONObject: records, options: [.sortedKeys])
            }
            settings[key] = try PropertyListSerialization.data(fromPropertyList: ["value": value], format: .binary, options: 0)
        }
        let localDanmakuIDs = Set(store.playbackHistory.entries.compactMap { entry -> String? in
            guard let selection = entry.context.danmakuSelection, selection.manual, selection.sourceID == nil,
                  selection.catalogEpisodeID == nil, selection.bilibiliCID == nil else { return nil }
            return selection.cacheID
        })
        let environment = environment, capturedPayload = payload, capturedSettings = settings
        return try await work {
            let files = try LocalBackupAssets.collect(categories: categories, settings: capturedSettings, payload: capturedPayload,
                into: directory, environment: environment, portable: portable, localDanmakuIDs: localDanmakuIDs)
            let package = LocalBackupPackage(manifest: .init(categories: categories, payload: capturedPayload, settings: capturedSettings,
                files: files, containerPath: environment.container.path), directory: directory)
            try validate(package, environment: environment)
            try writeManifest(package)
            return package
        }
    }
    private static func transact(_ package: LocalBackupPackage, categories: Set<LocalBackupCategory>, replacing: Bool, store: Store, exactFiles: Bool = false) async throws {
        _ = try LocalBackupAssets.safeFile(root: root, path: "undo-current.json", environment: environment, createParents: true)
        if !categories.isDisjoint(with: [.sources, .python]) {
            let existing = try await LocalSourceLibrary.shared.records()
            let outside = Set(existing.filter { !selected($0.group, categories: categories) }.map(\.id))
            let incoming = try (package.manifest.payload.sourceRecords ?? []).map { try JSONDecoder().decode(LocalSourceRecord.self, from: $0) }
            guard !incoming.contains(where: { selected($0.group, categories: categories) && outside.contains($0.id) }) else {
                throw failure("来源标识与未选择的分组冲突，请同时选择订阅和 Python 来源后恢复。")
            }
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staging = root.appendingPathComponent(".before-" + UUID().uuidString, isDirectory: true)
        defer { Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: staging) } }
        let before = try await snapshot(store, categories: categories, portable: false, directory: staging)
        let actual = replacing ? package : try mergeProtectedFiles(package, with: before)
        let touched = before.manifest.files + actual.manifest.files.filter { categories.contains($0.category) }
        let diskJournal = journal
        let durableBefore = try await work { try diskJournal.publish(before, touched: touched) }
        let transaction = try diskJournal.record()
        do {
            try await apply(actual, categories: categories, replacing: replacing, pruning: before.manifest.files, store: store, exactFiles: exactFiles)
            try await store.reloadAfterBackupMigration(categories)
            try syncDefaults(store)
            try Task.checkCancellation()
            try await work { try diskJournal.commit() }
            LocalBackupCoordinator.discardUndo()
        } catch {
            let original = error
            // Cancellation of the import must not cancel rollback. A separate
            // task completes the before-image or leaves the durable journal.
            do {
                try await Task { @MainActor in
                    try await store.prepareForBackupMigration(categories)
                    try await apply(durableBefore, categories: categories, replacing: true, pruning: transaction.touched, store: store, exactFiles: true)
                    try await store.reloadAfterBackupMigration(categories)
                    try syncDefaults(store)
                    try await work { try diskJournal.finishRollback() }
                }.value
            } catch {
                try? await store.prepareForBackupMigration(categories)
                throw failure("恢复失败，回滚尚未完成，原始日志已保留：" + error.localizedDescription)
            }
            throw original
        }
    }
    private static func readJournal(_ directory: URL) async throws -> LocalBackupPackage {
        let environment = environment
        return try await work {
            let file = try LocalBackupAssets.safeFile(root: directory, path: "manifest.json", environment: environment)
            let manifest = try JSONDecoder().decode(LocalBackupPackage.Manifest.self, from: Data(contentsOf: file))
            let package = LocalBackupPackage(manifest: manifest, directory: directory)
            try validate(package, environment: environment)
            return package
        }
    }
    private nonisolated static func writeManifest(_ package: LocalBackupPackage) throws {
        let file = package.directory.appendingPathComponent("manifest.json")
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(package.manifest).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try LocalBackupAssets.synchronize(file)
    }
    private static func apply(_ package: LocalBackupPackage, categories: Set<LocalBackupCategory>, replacing: Bool,
                              pruning: [LocalBackupPackage.Asset], store: Store, exactFiles: Bool = false) async throws {
        let environment = environment
        try await work { try LocalBackupAssets.apply(package, categories: categories, replacing: replacing, pruning: pruning, environment: environment, exactFiles: exactFiles) }
        let decoder = JSONDecoder(), payload = package.manifest.payload
        if !categories.isDisjoint(with: [.sources, .python]) {
            let records = try (payload.sourceRecords ?? []).map { try decoder.decode(LocalSourceRecord.self, from: $0) }.filter { selected($0.group, categories: categories) }
            let current = try await LocalSourceLibrary.shared.records()
            var next = replacing ? current.filter { !selected($0.group, categories: categories) } : current
            for row in records where !next.contains(where: { $0.id == row.id }) { next.append(row) }
            let data = try JSONEncoder().encode(next)
            try await work {
                let file = try LocalBackupAssets.safeFile(root: environment.support.appendingPathComponent("LocalSources"), path: "library.json", environment: environment, createParents: true)
                try data.write(to: file, options: .atomic); try LocalBackupAssets.synchronize(file)
            }
            let incoming = try decoder.decode([SubscriptionEntry].self, from: payload.subscriptions)
            let groups = try decoder.decode([String: LocalSourceGroup].self, from: payload.sourceGroups)
            let incomingSelected = incoming.filter { selected(groups[$0.address] ?? .subscription, categories: categories) }
            var combined = replacing ? store.subscriptions.filter { !selected(store.localSourceGroups[$0.address] ?? .subscription, categories: categories) } : store.subscriptions
            var combinedGroups = replacing ? store.localSourceGroups.filter { !selected($0.value, categories: categories) } : store.localSourceGroups
            var combinedDocuments = store.documents.filter { address, _ in !replacing || !selected(store.localSourceGroups[address] ?? .subscription, categories: categories) }
            for row in incomingSelected where !combined.contains(where: { $0.address == row.address }) {
                combined.append(row); combinedGroups[row.address] = groups[row.address] ?? .subscription
                if let bytes = payload.documents[row.address] { combinedDocuments[row.address] = try decoder.decode(Subscription.self, from: bytes) }
            }
            let fingerprints = store.backupDefaults.object(forKey: "local.subscription.autoUpdate.fingerprints")
            try store.applyBackupSubscriptions(combined, groups: combinedGroups, replacing: true, activate: true, restoredDocuments: combinedDocuments)
            if let fingerprints { store.backupDefaults.set(fingerprints, forKey: "local.subscription.autoUpdate.fingerprints") }
        }
        if categories.contains(.liveSubscriptions), let data = payload.liveSnapshot { try IPTVLibrary.shared.restoreMigration(data, replace: replacing) }
        var historyPayload = payload
        if let old = package.manifest.containerPath, old != environment.container.path {
            historyPayload.history = try payload.history.map { data in
                let object = try JSONSerialization.jsonObject(with: data)
                return try JSONSerialization.data(withJSONObject: LocalBackupAssets.relocate(object, from: old, to: environment), options: [.sortedKeys])
            }
            historyPayload.favorites = try payload.favorites.map { data in
                let object = try JSONSerialization.jsonObject(with: data)
                return try JSONSerialization.data(withJSONObject: LocalBackupAssets.relocate(object, from: old, to: environment), options: [.sortedKeys])
            }
        }
        try await LocalBackupCoordinator.apply(historyPayload, categories: categories.intersection([.history, .favorites]), replacing: replacing, activate: true, store: store)
        if replacing {
            for key in store.backupDefaults.dictionaryRepresentation().keys {
                if let category = LocalBackupSelectionPolicy.category(for: key), categories.contains(category) { store.backupDefaults.removeObject(forKey: key) }
            }
        }
        for (key, _) in package.manifest.settings {
            guard let category = LocalBackupSelectionPolicy.category(for: key), categories.contains(category),
                  let value = try LocalBackupAssets.value(key, settings: package.manifest.settings) else { continue }
            var relocated = LocalBackupAssets.relocate(value, from: package.manifest.containerPath, to: environment)
            if let data = value as? Data, let object = try? JSONSerialization.jsonObject(with: data),
               let data = try? JSONSerialization.data(withJSONObject: LocalBackupAssets.relocate(object, from: package.manifest.containerPath, to: environment), options: [.sortedKeys, .fragmentsAllowed]) { relocated = data }
            let merged = LocalBackupSelectionPolicy.merged(store.backupDefaults.object(forKey: key), incoming: relocated, replacing: replacing)
            if key == FollowedShows.storageKey {
                guard let data = merged as? Data else { throw LocalBackupAssets.Failure.invalid("追剧记录编码错误") }
                try FollowedShows.validateBackup(data)
            }
            store.backupDefaults.set(merged, forKey: key)
        }
        try syncDefaults(store)
    }
    private static func selected(_ group: LocalSourceGroup, categories: Set<LocalBackupCategory>) -> Bool {
        categories.contains(group == .python ? .python : .sources)
    }
    /// Merge may add missing identities, but must not overwrite the bytes of a
    /// retained local source, HTML home, music extension, or manga script.
    private static func mergeProtectedFiles(_ package: LocalBackupPackage, with before: LocalBackupPackage) throws -> LocalBackupPackage {
        var manifest = package.manifest
        let decoder = JSONDecoder()
        let ids = Set(try (before.manifest.payload.sourceRecords ?? []).map { try decoder.decode(LocalSourceRecord.self, from: $0).id })
        manifest.files.removeAll { asset in
            if asset.root == "sources", let id = asset.path.split(separator: "/").first, ids.contains(String(id)) { return true }
            return false
        }
        // Source validation expects files for every included local record. Retained
        // IDs are already on this device and need neither imported metadata nor bytes.
        manifest.payload.sourceRecords = try manifest.payload.sourceRecords?.filter { !ids.contains(try decoder.decode(LocalSourceRecord.self, from: $0).id) }
        return LocalBackupPackage(manifest: manifest, directory: package.directory)
    }
    private nonisolated static func validate(_ package: LocalBackupPackage, environment: LocalBackupAssets.Environment) throws {
        let manifest = package.manifest, payload = manifest.payload, decoder = JSONDecoder()
        guard manifest.schema == 2, manifest.app == "Yingxia-iOS", !manifest.categories.isEmpty,
              payload.settings.isEmpty, payload.sources.isEmpty, payload.liveSubscriptions == nil else { throw LocalBackupAssets.Failure.invalid("备份版本或内容格式错误") }
        if let container = manifest.containerPath {
            guard container.hasPrefix("/"), !container.contains("\0"), URL(fileURLWithPath: container).standardizedFileURL.path == container else { throw LocalBackupAssets.Failure.invalid("原应用路径错误") }
        }
        for data in payload.history {
            guard manifest.categories.contains(.history) else { throw LocalBackupAssets.Failure.invalid("历史类别不匹配") }
            let row = try decoder.decode(PlaybackHistoryEntry.self, from: data)
            guard row.position.isFinite, row.position >= 0, row.duration.isFinite, row.duration >= 0,
                  !row.context.sourceKey.isEmpty, !row.context.videoID.isEmpty else { throw LocalBackupAssets.Failure.invalid("历史记录错误") }
        }
        for data in payload.favorites {
            guard manifest.categories.contains(.favorites) else { throw LocalBackupAssets.Failure.invalid("收藏类别不匹配") }
            _ = try decoder.decode(FavoriteItem.self, from: data)
        }
        if !manifest.categories.isDisjoint(with: [.sources, .python]) {
            let rows = try decoder.decode([SubscriptionEntry].self, from: payload.subscriptions)
            let groups = try decoder.decode([String: LocalSourceGroup].self, from: payload.sourceGroups)
            guard Set(rows.map(\.address)).count == rows.count, rows.allSatisfy({ row in
                guard let url = URL(string: row.address), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return false }
                return manifest.categories.contains(groups[row.address] == .python ? .python : .sources)
            }), Set(groups.keys).isSubset(of: Set(rows.map(\.address))) else { throw LocalBackupAssets.Failure.invalid("订阅索引错误") }
            var ids = Set<String>()
            for data in payload.sourceRecords ?? [] {
                let row = try decoder.decode(LocalSourceRecord.self, from: data)
                guard LocalBackupAssets.hex64(row.id), LocalBackupAssets.hex64(row.version), ids.insert(row.id).inserted,
                      ["bundle", "tvbox", "python"].contains(row.format), manifest.categories.contains(row.group == .python ? .python : .sources),
                      row.input.allSatisfy({ ["http", "https", "file"].contains($0.scheme?.lowercased() ?? "") }),
                      row.entry == nil || LocalBackupAssets.safePath(row.entry!) else { throw LocalBackupAssets.Failure.invalid("来源记录错误") }
            }
            for (address, data) in payload.documents {
                guard rows.contains(where: { $0.address == address }) else { throw LocalBackupAssets.Failure.invalid("订阅内容归属错误") }
                _ = try decoder.decode(Subscription.self, from: data)
            }
        } else if !payload.subscriptions.isEmpty || !payload.sourceGroups.isEmpty || payload.sourceRecords != nil || !payload.documents.isEmpty {
            throw LocalBackupAssets.Failure.invalid("来源类别不匹配")
        }
        if manifest.categories.contains(.liveSubscriptions) {
            guard let data = payload.liveSnapshot else { throw LocalBackupAssets.Failure.invalid("直播快照缺失") }
            try IPTVLibrary.validateMigration(data)
        } else if payload.liveSnapshot != nil { throw LocalBackupAssets.Failure.invalid("直播类别不匹配") }
        for (key, _) in manifest.settings {
            guard let category = LocalBackupSelectionPolicy.category(for: key), manifest.categories.contains(category),
                  let value = try LocalBackupAssets.value(key, settings: manifest.settings) else { throw LocalBackupAssets.Failure.invalid("设置类别不匹配") }
            if let number = value as? NSNumber, !number.doubleValue.isFinite { throw LocalBackupAssets.Failure.invalid("设置数值错误") }
            if ["musicExtensions", "musicLXSources", "local.htmlHome.v1", "local.mediaBadges.v1", "local.tmdb.custom.v1", "local.search.preferences.v2", TelegramChannelSettings.key, FollowedShows.storageKey].contains(key), !(value is Data) {
                throw LocalBackupAssets.Failure.invalid("设置编码错误")
            }
            if let data = value as? Data { try validateSetting(key, data: data) }
        }
        try LocalBackupAssets.validate(package, environment: environment)
        for asset in manifest.files {
            let file = package.directory.appendingPathComponent(asset.archivePath)
            // Decode durable indexes with their actual consumer model before
            // mutation; generic JSON shape alone would accept unusable backups.
            func decode<T: Decodable>(_ type: T.Type) throws -> T { try decoder.decode(type, from: Data(contentsOf: file)) }
            switch (asset.root, asset.path) {
            case ("reading", "shelf.json"): _ = try decode([NovelLibrary.ShelfBook].self)
            case ("reading", "lists.json"):
                let lists = try decode([NovelSourceList].self)
                guard Set(lists.map(\.address)).count == lists.count else { throw LocalBackupAssets.Failure.invalid("阅读订阅重复") }
            case ("reading", "switches.json"): _ = try decode([String: Bool].self)
            case ("reading", "offers.json"): _ = try decode([NovelSourceOffer].self)
            case ("reading", _) where asset.path.hasPrefix("Lists/"):
                guard NovelSource.list(from: try Data(contentsOf: file)) != nil else { throw LocalBackupAssets.Failure.invalid("阅读书源文件错误") }
            case ("manga", "sources.json"): _ = try decode([MangaInstalledSource].self)
            case ("manga", "repositories.json"): _ = try decode([URL].self)
            case ("manga", "repository-entries.json"): _ = try decode([String: [MangaRepositoryEntry]].self)
            case ("manga", "favorites.json"): _ = try decode([MangaLibrary.Favorite].self)
            case ("manga", "history.json"): _ = try decode([MangaLibrary.Progress].self)
            case ("musicDownloads", "music-downloads.json"):
                let rows = try decode([MusicDownload].self)
                guard rows.allSatisfy({ $0.media == nil || (LocalBackupAssets.safePath($0.media!) && !$0.media!.contains("/")) }) else { throw LocalBackupAssets.Failure.invalid("音乐下载路径错误") }
            case ("musicDownloads", "music-collections.json"): _ = try decode([MusicDownloadedCollection].self)
            case ("musicState", "music-library.json"): try MusicLibrary.validateBackup(Data(contentsOf: file))
            case ("tmdb", "tmdb-choices.json"): _ = try decode([String: TMDBMatchStore.Choice].self)
            case ("models", _) where asset.path.hasSuffix("/manifest.json"): _ = try decode(LocalASRModel.self)
            case ("cloudAccounts", "accounts.json"): _ = try decode(CloudDriveAccounts.self)
            case ("cloudAccounts", "alist.json"): _ = try decode([AListServer].self)
            case ("bilibili", "account.json"): _ = try decode(BilibiliAccount.self)
            case ("douyin", "account.json"): _ = try decode(DouyinAccount.self)
            case ("localMediaLibrary", _): _ = try decode(LocalMediaLibrary.Record.self)
            case ("pushMediaLibrary", _): _ = try decode(PushMediaLibrary.Record.self)
            default: break
            }
        }
    }
    private nonisolated static func validateSetting(_ key: String, data: Data) throws {
        let decoder = JSONDecoder()
        if key == FollowedShows.storageKey {
            try FollowedShows.validateBackup(data)
            return
        }
        if key == TelegramChannelSettings.key {
            let settings = try decoder.decode(TelegramChannelSettings.self, from: data)
            var seen = Set<String>()
            guard settings.records.allSatisfy({ TelegramChannelSettings.isValid($0) && seen.insert($0.id).inserted }) else {
                throw LocalBackupAssets.Failure.invalid("TG 频道设置错误")
            }
            return
        }
        switch key {
        case "musicExtensions":
            let rows = try decoder.decode([MusicExtension].self, from: data)
            guard Set(rows.map(\.id)).count == rows.count, rows.allSatisfy({ LocalBackupAssets.safePath($0.id) && !$0.id.contains("/") }) else { throw LocalBackupAssets.Failure.invalid("音源标识错误") }
        case "musicLXSources":
            let rows = try decoder.decode([LXSource].self, from: data)
            guard Set(rows.map(\.id)).count == rows.count, rows.allSatisfy({ LocalBackupAssets.safePath($0.id) && !$0.id.contains("/") }) else { throw LocalBackupAssets.Failure.invalid("音源标识错误") }
        case "local.htmlHome.v1":
            let value = try decoder.decode(LocalHTMLHomeStore.self, from: data)
            guard Set(value.sources.map(\.id)).count == value.sources.count, value.sources.allSatisfy({ row in
                if let filename = row.filename { return !filename.contains("/") && filename.hasSuffix(".html") && UUID(uuidString: String(filename.dropLast(5))) != nil }
                return row.address.flatMap(URL.init(string:)).map { ["http", "https"].contains($0.scheme?.lowercased() ?? "") && $0.host != nil } ?? false
            }) else { throw LocalBackupAssets.Failure.invalid("HTML 首页索引错误") }
        case "local.mediaBadges.v1":
            let value = try decoder.decode(LocalMediaBadgeStore.self, from: data)
            guard Set(value.sources.map(\.id)).count == value.sources.count else { throw LocalBackupAssets.Failure.invalid("徽章索引重复") }
            for source in value.sources where !source.isBuiltin && !source.data.isEmpty { _ = try PlayerBadgeRules(data: source.data) }
        case "local.tmdb.custom.v1": _ = try decoder.decode(TMDBServiceSettings.self, from: data)
        case "subtitleStyle": _ = try decoder.decode(SubtitleStyle.self, from: data)
        case "local.search.preferences.v2": _ = try decoder.decode(LocalSearchPreferences.self, from: data)
        case "cloudDriveAccounts": _ = try decoder.decode(CloudDriveAccounts.self, from: data)
        case "alistServers": _ = try decoder.decode([AListServer].self, from: data)
        case "bilibiliAccount": _ = try decoder.decode(BilibiliAccount.self, from: data)
        case "douyinAccount": _ = try decoder.decode(DouyinAccount.self, from: data)
        default:
            if key.hasPrefix("episodeSkip.v1.") || key == "episodeSkip.global.v1" {
                let settings = try decoder.decode(EpisodeSkipSettings.self, from: data)
                guard settings.introEnd.isFinite, settings.outroLength.isFinite, settings.introEnd >= 0, settings.outroLength >= 0 else { throw LocalBackupAssets.Failure.invalid("片头片尾时间错误") }
            }
        }
    }
    private nonisolated static func work<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .utility, operation: operation)
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
    private nonisolated static func cleanup(_ directory: URL) async {
        await Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: directory) }.value
    }
}
#endif
