import Foundation
import CryptoKit
import Darwin

/// Version 2 backup metadata and staged files. Large payloads stay on disk;
/// only the manifest and one bounded file chunk need to be resident in memory.
public struct LocalBackupPackage: Sendable {
    public struct Manifest: Codable, Sendable {
        public var schema: Int
        public var app: String
        public var createdAt: Date
        public var categories: Set<LocalBackupCategory>
        public var payload: LocalBackupPayload
        /// Each entry is a binary property list containing exactly `value`.
        /// The app registry decides which keys belong to each selected category.
        public var settings: [String: Data]
        public var files: [Asset]
        /// Original application container, used by the app to relocate its own paths.
        public var containerPath: String?
        /// False for old settings-only TG backups, which never captured login state.
        /// A new TG backup records true even when logged out, so replacement can clear it.
        public var telegramSessionIncluded: Bool

        public init(schema: Int = 2, app: String = "Yingxia-iOS", createdAt: Date = Date(),
                    categories: Set<LocalBackupCategory>, payload: LocalBackupPayload = LocalBackupPayload(),
                    settings: [String: Data] = [:], files: [Asset] = [], containerPath: String? = nil) {
            self.schema = schema
            self.app = app
            self.createdAt = createdAt
            self.categories = categories
            self.payload = payload
            self.settings = settings
            self.files = files
            self.containerPath = containerPath
            self.telegramSessionIncluded = categories.contains(.telegram)
        }

        private enum CodingKeys: String, CodingKey {
            case schema, app, createdAt, categories, payload, settings, files, containerPath, telegramSessionIncluded
        }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            schema = try values.decode(Int.self, forKey: .schema)
            app = try values.decode(String.self, forKey: .app)
            createdAt = try values.decode(Date.self, forKey: .createdAt)
            categories = try values.decode(Set<LocalBackupCategory>.self, forKey: .categories)
            payload = try values.decode(LocalBackupPayload.self, forKey: .payload)
            settings = try values.decode([String: Data].self, forKey: .settings)
            files = try values.decode([Asset].self, forKey: .files)
            containerPath = try values.decodeIfPresent(String.self, forKey: .containerPath)
            telegramSessionIncluded = try values.decodeIfPresent(Bool.self, forKey: .telegramSessionIncluded) ?? categories.contains(.telegram)
            // Before build09, TG channels belonged to application settings. Expose
            // them independently on import, including private undo journals. Do not
            // infer an empty TG category when an old backup never included its data.
            if categories.contains(.settings), settings.keys.contains(where: { $0.hasPrefix("local.telegram.") }) {
                categories.insert(.telegram)
            }
        }
    }

    public struct Asset: Codable, Equatable, Sendable {
        public var category: LocalBackupCategory
        public var root: String
        public var path: String
        public var archivePath: String
        public var bytes: UInt64
        public var sha256: String

        public init(category: LocalBackupCategory, root: String, path: String, archivePath: String,
                    bytes: UInt64, sha256: String) {
            self.category = category
            self.root = root
            self.path = path
            self.archivePath = archivePath
            self.bytes = bytes
            self.sha256 = sha256
        }
    }

    public let manifest: Manifest
    public let directory: URL

    public init(manifest: Manifest, directory: URL) {
        self.manifest = manifest
        self.directory = directory
    }

    /// Extracts and verifies the whole package before publishing `directory`.
    /// An absent or empty destination is required; it stays untouched on failure.
    public static func open(_ archive: URL, in directory: URL) throws -> Self {
        try Task.checkCancellation()
        try requireFileURL(directory)
        try requireEmptyDestination(directory)
        let parent = directory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".backup-package-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let extracted = try LocalBackupZIP.extract(archive, to: staging)
        guard let metadata = extracted[manifestName] else { throw Failure.invalid("缺少备份清单") }
        let decoded: Manifest
        do {
            decoded = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: metadata))
        } catch {
            throw Failure.invalid("备份清单无法读取：\(error.localizedDescription)")
        }
        try validate(decoded)
        let declared = Set(decoded.files.map(\.archivePath)).union([manifestName])
        guard Set(extracted.keys) == declared else { throw Failure.invalid("清单与实际文件不一致") }
        for asset in decoded.files {
            try Task.checkCancellation()
            guard let file = extracted[asset.archivePath] else { throw Failure.invalid("缺少备份文件") }
            try verify(asset, file: file)
        }
        try Task.checkCancellation()
        try requireEmptyDestination(directory)
        try publish(staging, to: directory)
        return Self(manifest: decoded, directory: directory)
    }

    /// Writes only declared assets from the staged snapshot. A previous output
    /// survives validation errors, read failures, and cancellation.
    public func write(to archive: URL) throws {
        try Task.checkCancellation()
        try Self.requireFileURL(directory)
        try Self.requireFileURL(archive)
        try Self.validate(manifest)
        try Self.requireDirectory(directory)
        var inputs: [LocalBackupZIP.Input] = []
        for asset in manifest.files {
            try Task.checkCancellation()
            let file = try Self.file(in: directory, path: asset.archivePath)
            guard file.standardizedFileURL != archive.standardizedFileURL else {
                throw Failure.invalid("导出文件不能覆盖备份来源")
            }
            try Self.verify(asset, file: file)
            inputs.append(.init(path: asset.archivePath, file: file))
        }
        let parent = archive.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let metadata = parent.appendingPathComponent(".backup-manifest-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: metadata) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(manifest).write(to: metadata, options: [.atomic])
        inputs.insert(.init(path: Self.manifestName, file: metadata), at: 0)
        try Task.checkCancellation()
        try LocalBackupZIP.write(inputs, to: archive)
    }

    /// Hashes a regular file without loading it into a single Data allocation.
    public static func digest(file: URL) throws -> (bytes: UInt64, sha256: String) {
        try Task.checkCancellation()
        let source = try Reader(file)
        var checksum = SHA256()
        var remaining = source.bytes
        while remaining > 0 {
            try Task.checkCancellation()
            let amount = Int(min(UInt64(chunkSize), remaining))
            try autoreleasepool {
                let data = try source.read(count: amount)
                checksum.update(data: data)
            }
            remaining -= UInt64(amount)
        }
        try source.checkUnchanged()
        try Task.checkCancellation()
        return (source.bytes, checksum.finalize().map { String(format: "%02x", $0) }.joined())
    }

    /// Copies a directory into an independent export snapshot. Missing roots
    /// represent empty categories. Symbolic links are deliberately omitted.
    /// Exclusions are relative file/directory paths, with directories excluding
    /// all descendants. Hidden regular files are included.
    public static func collect(root: URL, category: LocalBackupCategory, rootID: String, into staging: URL,
                               excluding: [String] = []) throws -> [Asset] {
        try Task.checkCancellation()
        try requireFileURL(root)
        try requireFileURL(staging)
        guard safeRoot(rootID) else { throw Failure.invalid("无效的备份根目录标识") }
        let exclusions = excluding.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        guard exclusions.allSatisfy(safePath) else { throw Failure.invalid("无效的备份排除路径") }
        guard let metadata = try attributes(root) else { return [] }
        guard metadata.st_mode & S_IFMT == S_IFDIR else { throw Failure.invalid("备份根必须是实际目录") }
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let stagePath = staging.resolvingSymlinksInPath().standardizedFileURL.path
        guard stagePath != rootPath, !stagePath.hasPrefix(rootPath + "/") else {
            throw Failure.invalid("暂存目录不能位于备份来源内")
        }
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try requireDirectory(staging)
        let temporary = staging.appendingPathComponent(".collect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var committed: [URL] = []
        var complete = false
        defer {
            try? FileManager.default.removeItem(at: temporary)
            if !complete { for file in committed { try? FileManager.default.removeItem(at: file) } }
        }
        var enumerationError: Error?
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
            errorHandler: { _, error in enumerationError = error; return false }) else {
            throw Failure.invalid("无法读取备份目录")
        }
        var assets: [Asset] = []
        var paths = PathTree()
        let lexicalRoot = root.standardizedFileURL.path
        for case let file as URL in enumerator {
            try Task.checkCancellation()
            let absolute = file.standardizedFileURL.path
            guard absolute.hasPrefix(lexicalRoot + "/") else { throw Failure.invalid("文件超出备份目录") }
            let relative = String(absolute.dropFirst(lexicalRoot.count + 1))
            guard safePath(relative) else { throw Failure.invalid("来源包含无效文件路径") }
            guard let info = try attributes(file) else { throw Failure.invalid("备份时来源文件消失") }
            let type = info.st_mode & S_IFMT
            if exclusions.contains(where: { relative == $0 || relative.hasPrefix($0 + "/") }) {
                if type == S_IFDIR { enumerator.skipDescendants() }
                continue
            }
            // Foundation does not descend symlinks. Calling skipDescendants
            // on a non-directory can instead skip the next real directory.
            if type == S_IFLNK { continue }
            if type == S_IFDIR { continue }
            guard type == S_IFREG else { throw Failure.invalid("来源包含非普通文件") }
            try paths.insert(relative)
            let target = temporary.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try copySnapshot(from: file, to: target)
            let checksum = try digest(file: target)
            assets.append(Asset(category: category, root: rootID, path: relative,
                                archivePath: "assets/\(rootID)/\(relative)",
                                bytes: checksum.bytes, sha256: checksum.sha256))
        }
        if let enumerationError { throw enumerationError }
        assets.sort { $0.path < $1.path }
        for asset in assets {
            try Task.checkCancellation()
            let destination = try prepareFile(in: staging, path: asset.archivePath)
            guard try attributes(destination) == nil else { throw Failure.invalid("暂存文件重复") }
            try FileManager.default.moveItem(at: temporary.appendingPathComponent(asset.path), to: destination)
            committed.append(destination)
        }
        try Task.checkCancellation()
        complete = true
        return assets
    }

    public enum Failure: LocalizedError {
        case version
        case invalid(String)
        case checksum(String)
        public var errorDescription: String? {
            switch self {
            case .version: "请选择受支持的映匣 iOS 备份包。"
            case .invalid(let reason): "备份包无效：\(reason)。"
            case .checksum(let path): "备份文件校验失败：\(path)。"
            }
        }
    }

    private static let manifestName = "manifest.json"
    private static let chunkSize = 1_048_576

    private static func validate(_ manifest: Manifest) throws {
        guard manifest.schema == 2, manifest.app == "Yingxia-iOS" else { throw Failure.version }
        guard manifest.createdAt.timeIntervalSinceReferenceDate.isFinite else { throw Failure.invalid("无效的备份日期") }
        if let path = manifest.containerPath {
            guard path.hasPrefix("/"), !path.contains("\0"), !path.contains("\\"),
                  path.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }) else {
                throw Failure.invalid("无效的原应用目录")
            }
        }
        let categories = manifest.categories
        let payload = manifest.payload
        func require(_ present: Bool, any allowed: Set<LocalBackupCategory>) throws {
            guard !present || !categories.isDisjoint(with: allowed) else {
                throw Failure.invalid("内容属于未选择的备份类别")
            }
        }
        try require(!payload.history.isEmpty, any: [.history])
        try require(!payload.favorites.isEmpty, any: [.favorites])
        try require(!payload.settings.isEmpty, any: [.settings])
        try require(!payload.subscriptions.isEmpty || !payload.sourceGroups.isEmpty || !payload.sources.isEmpty
                    || !payload.documents.isEmpty || payload.sourceRecords != nil, any: [.sources, .python])
        try require(payload.liveSubscriptions != nil || payload.liveSnapshot != nil, any: [.liveSubscriptions])
        try validateSettings(manifest.settings)
        try validateSettings(payload.settings)
        var destinations = PathTree()
        var archived = PathTree()
        try archived.insert(manifestName)
        for asset in manifest.files {
            try Task.checkCancellation()
            guard categories.contains(asset.category), safeRoot(asset.root), safePath(asset.path),
                  safePath(asset.archivePath), asset.sha256.utf8.count == 64,
                  asset.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw Failure.invalid("无效的文件清单")
            }
            try destinations.insert(asset.root + "/" + asset.path)
            try archived.insert(asset.archivePath)
        }
    }

    private static func validateSettings(_ settings: [String: Data]) throws {
        for (key, data) in settings {
            try Task.checkCancellation()
            guard !key.isEmpty, !key.contains("\0") else { throw Failure.invalid("无效的设置名称") }
            var format = PropertyListSerialization.PropertyListFormat.binary
            let object = try PropertyListSerialization.propertyList(from: data, options: [], format: &format)
            guard format == .binary, let values = object as? [String: Any], values.count == 1,
                  values["value"] != nil else { throw Failure.invalid("无效的设置值") }
        }
    }

    private static func verify(_ asset: Asset, file: URL) throws {
        let actual = try digest(file: file)
        guard actual.bytes == asset.bytes, actual.sha256 == asset.sha256 else { throw Failure.checksum(asset.path) }
    }

    private static func safeRoot(_ root: String) -> Bool {
        !root.isEmpty && root != "." && root != ".." && root.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 46 || $0 == 95
        }
    }

    private static func safePath(_ path: String) -> Bool {
        !path.isEmpty && path.utf8.count <= Int(UInt16.max) && !path.hasPrefix("/")
            && !path.contains("\\") && !path.contains("\0") && !path.contains(":")
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".."
            }
    }

    /// Rejects destination aliases on both case-sensitive and insensitive disks,
    /// including parent directory aliases and file/directory conflicts.
    private struct PathTree {
        struct Node { let spelling: String; let directory: Bool }
        var nodes: [String: Node] = [:]
        mutating func insert(_ path: String) throws {
            guard safePath(path) else { throw Failure.invalid("无效的文件路径") }
            let parts = path.components(separatedBy: "/")
            var prefix = ""
            for (index, part) in parts.enumerated() {
                prefix = prefix.isEmpty ? part : prefix + "/" + part
                let key = prefix.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive,
                                                                              locale: Locale(identifier: "en_US_POSIX"))
                let directory = index < parts.count - 1
                if let prior = nodes[key] {
                    guard directory && prior.directory && prior.spelling.utf8.elementsEqual(prefix.utf8) else {
                        throw Failure.invalid("文件路径重复或互相冲突")
                    }
                } else {
                    nodes[key] = Node(spelling: prefix, directory: directory)
                }
            }
        }
    }

    private static func file(in directory: URL, path: String) throws -> URL {
        guard safePath(path) else { throw Failure.invalid("无效的文件路径") }
        var parent = directory
        for part in path.split(separator: "/").dropLast() {
            parent.appendPathComponent(String(part), isDirectory: true)
            try requireDirectory(parent)
        }
        return directory.appendingPathComponent(path)
    }

    private static func prepareFile(in directory: URL, path: String) throws -> URL {
        guard safePath(path) else { throw Failure.invalid("无效的文件路径") }
        var parent = directory
        for part in path.split(separator: "/").dropLast() {
            parent.appendPathComponent(String(part), isDirectory: true)
            if try attributes(parent) == nil {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }
            try requireDirectory(parent)
        }
        return directory.appendingPathComponent(path)
    }

    private static func copySnapshot(from source: URL, to destination: URL) throws {
        try Task.checkCancellation()
        let reader = try Reader(source)
        // APFS cloning gives an independent copy-on-write snapshot without
        // duplicating large caches. Other filesystems use the chunked fallback.
        let cloned = destination.path.withCString { fclonefileat(reader.handle.fileDescriptor, AT_FDCWD, $0, 0) } == 0
        if !cloned {
            let descriptor = destination.path.withCString {
                Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            }
            guard descriptor >= 0 else { throw posixError(destination) }
            let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? output.close() }
            var remaining = reader.bytes
            while remaining > 0 {
                try Task.checkCancellation()
                let amount = Int(min(UInt64(chunkSize), remaining))
                try autoreleasepool { try output.write(contentsOf: reader.read(count: amount)) }
                remaining -= UInt64(amount)
            }
        }
        try reader.checkUnchanged()
        try Task.checkCancellation()
    }

    private final class Reader {
        let handle: FileHandle
        let bytes: UInt64
        let original: stat
        let url: URL
        init(_ file: URL) throws {
            try requireFileURL(file)
            let descriptor = file.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK) }
            guard descriptor >= 0 else { throw posixError(file) }
            var info = stat()
            guard fstat(descriptor, &info) == 0 else {
                let error = posixError(file); Darwin.close(descriptor); throw error
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
                Darwin.close(descriptor); throw Failure.invalid("需要普通文件")
            }
            handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            bytes = UInt64(info.st_size)
            original = info
            url = file
        }
        deinit { try? handle.close() }
        func read(count: Int) throws -> Data {
            var result = Data()
            result.reserveCapacity(count)
            while result.count < count {
                try Task.checkCancellation()
                guard let chunk = try handle.read(upToCount: count - result.count), !chunk.isEmpty else {
                    throw Failure.invalid("读取时文件已截断")
                }
                result.append(chunk)
            }
            return result
        }
        func checkUnchanged() throws {
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0 else { throw posixError(url) }
            guard info.st_size == original.st_size,
                  info.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
                  info.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec,
                  info.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
                  info.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec else {
                throw Failure.invalid("备份时来源文件发生变化")
            }
        }
    }

    private static func attributes(_ url: URL) throws -> stat? {
        var metadata = stat()
        guard url.path.withCString({ lstat($0, &metadata) }) == 0 else {
            if errno == ENOENT { return nil }
            throw posixError(url)
        }
        return metadata
    }

    private static func requireFileURL(_ url: URL) throws {
        guard url.isFileURL else { throw Failure.invalid("需要本地文件 URL") }
    }

    private static func requireDirectory(_ url: URL) throws {
        guard let metadata = try attributes(url), metadata.st_mode & S_IFMT == S_IFDIR else {
            throw Failure.invalid("需要实际目录")
        }
    }

    private static func requireEmptyDestination(_ url: URL) throws {
        if let metadata = try attributes(url) {
            guard metadata.st_mode & S_IFMT == S_IFDIR,
                  try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty else {
                throw Failure.invalid("解包目录必须为空")
            }
        }
    }

    private static func publish(_ source: URL, to destination: URL) throws {
        guard source.path.withCString({ from in destination.path.withCString { to in Darwin.rename(from, to) } }) == 0 else {
            throw posixError(destination)
        }
    }

    private static func posixError(_ url: URL) -> NSError {
        let code = errno
        return NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: url.path])
    }
}
