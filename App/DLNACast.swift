#if os(iOS)
import Foundation
import Network
import Perception
import TVCore
import UIKit

/// Build 112: DLNA/UPnP casting + SenPlayer handoff, from the player's
/// casting panel. LAN only: discovery is SSDP on the local network, the
/// stream is relayed through a token-guarded HTTP server on this device
/// (spider streams usually live behind a 127.0.0.1 proxy the TV cannot
/// reach), and连播 polls the renderer and pushes the next episode.
struct DLNARenderer: Identifiable, Hashable, Sendable {
    let name: String
    let controlURL: URL
    let serviceType: String
    var id: String { controlURL.absoluteString }
}

@MainActor @Perceptible final class DLNACastController {
    private(set) var renderers: [DLNARenderer] = []
    private(set) var discovering = false
    private(set) var castingTo: String?
    private(set) var castingTitle: String?
    private(set) var issue: String?

    @PerceptionIgnored private let relay = DLNARelay()
    @PerceptionIgnored private var discoveryTask: Task<Void, Never>?
    @PerceptionIgnored private var pollTask: Task<Void, Never>?
    @PerceptionIgnored private var renderer: DLNARenderer?
    @PerceptionIgnored private var current: Channel?
    @PerceptionIgnored private var nextProvider: (@MainActor (Channel) async -> Channel?)?
    @PerceptionIgnored private var castStarted = Date.distantPast
    @PerceptionIgnored private var sawPlaying = false
    @PerceptionIgnored private var lastRelTime = 0.0
    @PerceptionIgnored private var lastDuration = 0.0

    // MARK: Discovery

    func discover() {
        guard !discovering else { return }
        discovering = true; issue = nil
        discoveryTask?.cancel()
        discoveryTask = Task { [weak self] in
            let locations = await DLNADiscovery.search()
            var found: [DLNARenderer] = []
            for location in locations {
                if let renderer = await DLNADiscovery.describe(location),
                   !found.contains(where: { $0.id == renderer.id }) {
                    found.append(renderer)
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.renderers = found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            self.discovering = false
            Diagnostics.shared.record(.info, "dlna", "discovery locations=\(locations.count) renderers=\(found.count)")
            if found.isEmpty {
                self.issue = "未发现 DLNA 设备。确认设备已开启 DLNA 投屏（如 4XVR 设置里的「DLNA投屏」开关）且与本机同一 Wi-Fi，或在下方手动输入设备 IP。"
            }
        }
    }

    /// Manual fallback: ask the typed IP directly with unicast M-SEARCH
    /// (the reply carries the real description URL, whatever port/path the
    /// renderer uses — 4XVR included), then probe common description paths
    /// in parallel if it stays silent.
    func addManual(host: String) {
        let host = host.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return }
        discovering = true; issue = nil
        Task { [weak self] in
            var renderer: DLNARenderer?
            for location in await DLNADiscovery.search(hosts: [host]) {
                if let found = await DLNADiscovery.describe(location) { renderer = found; break }
            }
            if renderer == nil {
                let ports = [49152, 49153, 49154, 4004, 1900, 8080, 8200, 1400, 2870, 8008,
                             9080, 7777, 9000, 55001, 60000, 10243, 38400]
                let paths = ["/description.xml", "/dmr.xml", "/rootDesc.xml", "/upnp/description.xml",
                             "/DeviceDescription.xml", "/description/device.xml", "/ssdp/device-desc.xml",
                             "/upnp/devices/MediaRenderer/description.xml"]
                renderer = await withTaskGroup(of: DLNARenderer?.self) { group in
                    for port in ports {
                        for path in paths {
                            guard let url = URL(string: "http://\(host):\(port)\(path)") else { continue }
                            group.addTask { await DLNADiscovery.describe(url, timeout: 1.5) }
                        }
                    }
                    for await found in group where found != nil {
                        group.cancelAll()
                        return found
                    }
                    return nil
                }
            }
            guard let self else { return }
            self.discovering = false
            if let renderer {
                if !self.renderers.contains(where: { $0.id == renderer.id }) {
                    self.renderers.append(renderer)
                }
                UserDefaults.standard.set(host, forKey: "dlnaManualHost")
            } else {
                self.issue = "在 \(host) 未找到 DLNA 渲染器，确认 IP 正确且设备已开启 DLNA 投屏开关（如 4XVR 设置里的「DLNA投屏」）。"
            }
        }
    }

    // MARK: Casting

    func cast(_ channel: Channel, position: Double, to renderer: DLNARenderer,
              nextProvider: @escaping @MainActor (Channel) async -> Channel?) {
        stopPolling()
        self.renderer = renderer
        self.nextProvider = nextProvider
        issue = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.push(channel, position: position)
                self.castingTo = renderer.name
                self.startPolling()
            } catch {
                self.issue = "投屏失败：\(error.localizedDescription)"
                Diagnostics.shared.failure("dlna", "cast", error)
            }
        }
    }

    func stopCasting() {
        stopPolling()
        if let renderer {
            Task { try? await DLNASOAP.action(renderer, "Stop", arguments: [("InstanceID", "0")]) }
        }
        castingTo = nil; castingTitle = nil; renderer = nil; current = nil
        relay.stop()
    }

    private func push(_ channel: Channel, position: Double) async throws {
        guard let renderer else { throw DLNAError.noRenderer }
        let url = try await relay.url(for: channel)
        let mime = DLNARelay.mime(for: channel.url)
        let didl = Self.didl(title: channel.name, url: url, mime: mime)
        try await DLNASOAP.action(renderer, "SetAVTransportURI", arguments: [
            ("InstanceID", "0"), ("CurrentURI", url.absoluteString), ("CurrentURIMetaData", didl)
        ])
        try await DLNASOAP.action(renderer, "Play", arguments: [("InstanceID", "0"), ("Speed", "1")])
        if position > 5 {
            try? await Task.sleep(for: .milliseconds(800))
            try? await DLNASOAP.action(renderer, "Seek", arguments: [
                ("InstanceID", "0"), ("Unit", "REL_TIME"), ("Target", Self.clock(position))
            ])
        }
        current = channel
        castingTitle = channel.name
        castStarted = Date(); sawPlaying = false; lastRelTime = position; lastDuration = 0
        Diagnostics.shared.record(.info, "dlna", "pushed title=\(channel.name) mime=\(mime) pos=\(Int(position))")
    }

    /// 连播: poll transport state; a renderer that was playing and stops at
    /// (near) the end gets the next episode pushed, like WebHTV's cast连播.
    private func startPolling() {
        stopPolling()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, let renderer = self.renderer, let current = self.current else { return }
                let state = try? await DLNASOAP.action(renderer, "GetTransportInfo",
                                                       arguments: [("InstanceID", "0")])
                let transport = state?["CurrentTransportState"] ?? ""
                if transport == "PLAYING" { self.sawPlaying = true }
                if let info = try? await DLNASOAP.action(renderer, "GetPositionInfo",
                                                         arguments: [("InstanceID", "0")]) {
                    if let rel = info["RelTime"].flatMap(Self.parseClock) { self.lastRelTime = rel }
                    if let dur = info["TrackDuration"].flatMap(Self.parseClock), dur > 0 { self.lastDuration = dur }
                }
                let elapsed = Date().timeIntervalSince(self.castStarted)
                let nearEnd = self.lastDuration > 0 && self.lastRelTime >= self.lastDuration - 20
                let endedUnknown = self.lastDuration == 0 && elapsed > 90
                guard transport == "STOPPED", self.sawPlaying, elapsed > 20, nearEnd || endedUnknown else { continue }
                guard let next = await self.nextProvider?(current) else {
                    Diagnostics.shared.record(.info, "dlna", "ended, no next episode")
                    self.stopCasting()
                    return
                }
                Diagnostics.shared.record(.info, "dlna", "auto-next \(next.name)")
                do { try await self.push(next, position: 0) }
                catch {
                    self.issue = "连播下一集失败：\(error.localizedDescription)"
                    self.stopCasting()
                    return
                }
            }
        }
    }

    private func stopPolling() { pollTask?.cancel(); pollTask = nil }

    static func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }

    static func parseClock(_ text: String) -> Double? {
        let parts = text.split(separator: ":").compactMap { Double($0) }
        guard parts.count == 3 else { return nil }
        return parts[0] * 3600 + parts[1] * 60 + parts[2]
    }

    private static func didl(title: String, url: URL, mime: String) -> String {
        let esc = { (s: String) in s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;") }
        return """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" \
        xmlns:dc="http://purl.org/dc/elements/1.1/" \
        xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">\
        <item id="0" parentID="-1" restricted="1"><dc:title>\(esc(title))</dc:title>\
        <upnp:class>object.item.videoItem</upnp:class>\
        <res protocolInfo="http-get:*:\(mime):DLNA.ORG_OP=01;DLNA.ORG_FLAGS=01700000000000000000000000000000">\(esc(url.absoluteString))</res>\
        </item></DIDL-Lite>
        """
    }
}

enum DLNAError: LocalizedError {
    case noRenderer, http(Int), badResponse
    var errorDescription: String? {
        switch self {
        case .noRenderer: "未选择投屏设备"
        case .http(let code): "电视返回 HTTP \(code)"
        case .badResponse: "电视响应无法解析"
        }
    }
}

// MARK: - SSDP discovery

enum DLNADiscovery {
    /// SSDP M-SEARCH. Build 112 sent only to the multicast group and the
    /// subnet broadcast; on iOS multicast needs the
    /// com.apple.developer.networking.multicast entitlement (absent in this
    /// unsigned build, so those packets never leave), and most renderers
    /// listen on the multicast group only, so broadcast goes unheard —
    /// Sam's Quest 4XVR was invisible. Build 113 therefore also unicasts
    /// M-SEARCH to every host in the local subnet: a renderer's UDP 1900
    /// socket answers unicast searches too, and unicast needs only the
    /// local-network permission. `hosts` restricts the sweep to typed IPs.
    static func search(hosts: [String]? = nil) async -> [URL] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: searchBlocking(hosts: hosts))
            }
        }
    }

    private static func searchBlocking(hosts: [String]?) -> [URL] {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var broadcast: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcast, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let targets = ["urn:schemas-upnp-org:device:MediaRenderer:1",
                       "urn:schemas-upnp-org:device:MediaRenderer:2",
                       "urn:schemas-upnp-org:service:AVTransport:1",
                       "upnp:rootdevice", "ssdp:all"]
        func send(_ host: String, _ target: String) {
            let message = "M-SEARCH * HTTP/1.1\r\nHOST: \(host):1900\r\n" +
                "MAN: \"ssdp:discover\"\r\nMX: 2\r\n" +
                "USER-AGENT: iOS UPnP/1.1 Yingxia/1.0\r\nST: \(target)\r\n\r\n"
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(1900).bigEndian
            addr.sin_addr.s_addr = inet_addr(host)
            _ = message.withCString { ptr in
                withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, ptr, strlen(ptr), 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
        let sweep = hosts ?? subnetHosts()
        for round in 0..<2 {
            if hosts == nil {
                for host in ["239.255.255.250", "255.255.255.255"] {
                    for target in targets { send(host, target) }
                }
            }
            for host in sweep {
                send(host, targets[0])
                send(host, targets[4])
            }
            if round == 0 { usleep(400_000) }
        }
        var locations: [URL] = []
        var replies = 0
        let deadline = Date().addingTimeInterval(hosts == nil ? 4.5 : 3)
        var buffer = [UInt8](repeating: 0, count: 8192)
        while Date() < deadline {
            let count = recv(fd, &buffer, buffer.count, 0)
            guard count > 0 else { continue }
            replies += 1
            let text = String(decoding: buffer[..<count], as: UTF8.self)
            for line in text.split(separator: "\r\n") {
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2, parts[0].lowercased() == "location",
                      let url = URL(string: parts[1].trimmingCharacters(in: .whitespaces)),
                      !locations.contains(url) else { continue }
                locations.append(url)
            }
        }
        Diagnostics.shared.record(.info, "dlna",
            "search sweep=\(sweep.count) replies=\(replies) locations=\(locations.count)")
        return locations
    }

    /// Every usable host address in the Wi-Fi subnet (capped to the /24
    /// containing this device on wider subnets).
    private static func subnetHosts() -> [String] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(interfaces) }
        var chosen: (address: UInt32, mask: UInt32)?
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET),
                  let maskAddr = current.pointee.ifa_netmask else { continue }
            let name = String(cString: current.pointee.ifa_name)
            let address = UInt32(bigEndian: addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr.s_addr
            })
            let mask = UInt32(bigEndian: maskAddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr.s_addr
            })
            guard address != 0, (address >> 24) != 127, mask != 0 else { continue }
            if name == "en0" { chosen = (address, mask); break }
            if chosen == nil { chosen = (address, mask) }
        }
        guard let (address, rawMask) = chosen else { return [] }
        let mask = rawMask | 0xFFFFFF00  // cap the sweep at a /24
        let network = address & mask
        let broadcast = network | ~mask
        guard broadcast > network + 1 else { return [] }
        return ((network + 1)..<broadcast).filter { $0 != address }.map {
            "\($0 >> 24 & 0xFF).\($0 >> 16 & 0xFF).\($0 >> 8 & 0xFF).\($0 & 0xFF)"
        }
    }

    /// Fetch a device description and pull the AVTransport control URL.
    static func describe(_ location: URL, timeout: Double = 4) async -> DLNARenderer? {
        var request = URLRequest(url: location, timeoutInterval: timeout)
        request.setValue("Yingxia/1.0 UPnP/1.0", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let xml = String(data: data, encoding: .utf8),
              xml.contains("AVTransport") else { return nil }
        let name = tag(xml, "friendlyName") ?? location.host ?? "DLNA 设备"
        // The AVTransport service block carries its own controlURL.
        guard let serviceRange = xml.range(of: "AVTransport"),
              let control = tag(String(xml[serviceRange.lowerBound...]), "controlURL") else { return nil }
        let base = tag(xml, "URLBase").flatMap(URL.init(string:)) ?? location
        guard let controlURL = URL(string: control, relativeTo: base)?.absoluteURL else { return nil }
        let serviceType = tag(String(xml[serviceRange.lowerBound...]), "serviceType")
            ?? "urn:schemas-upnp-org:service:AVTransport:1"
        return DLNARenderer(name: name, controlURL: controlURL, serviceType: serviceType)
    }

    /// First `<name>…</name>` value, tolerating namespace prefixes and
    /// attributes some renderers emit (`<upnp:controlURL …>`).
    private static func tag(_ xml: String, _ name: String) -> String? {
        var searchFrom = xml.startIndex
        while let open = xml.range(of: "<", range: searchFrom..<xml.endIndex),
              let gt = xml.range(of: ">", range: open.upperBound..<xml.endIndex) {
            let inside = xml[open.upperBound..<gt.lowerBound]
            let element = inside.split(separator: " ").first.map(String.init) ?? ""
            if element == name || element.hasSuffix(":\(name)") {
                guard let close = xml.range(of: "</", range: gt.upperBound..<xml.endIndex) else { return nil }
                let value = xml[gt.upperBound..<close.lowerBound]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : value
            }
            searchFrom = gt.upperBound
        }
        return nil
    }
}

// MARK: - SOAP

enum DLNASOAP {
    @discardableResult
    static func action(_ renderer: DLNARenderer, _ name: String,
                       arguments: [(String, String)]) async throws -> [String: String] {
        let esc = { (s: String) in s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;") }
        let args = arguments.map { "<\($0.0)>\(esc($0.1))</\($0.0)>" }.joined()
        let body = """
        <?xml version="1.0" encoding="utf-8"?>\
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" \
        s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">\
        <s:Body><u:\(name) xmlns:u="\(renderer.serviceType)">\(args)</u:\(name)></s:Body></s:Envelope>
        """
        var request = URLRequest(url: renderer.controlURL, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(renderer.serviceType)#\(name)\"", forHTTPHeaderField: "SOAPACTION")
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw DLNAError.http(code) }
        let xml = String(decoding: data, as: UTF8.self)
        var fields: [String: String] = [:]
        for field in ["CurrentTransportState", "RelTime", "TrackDuration", "CurrentURI"] {
            if let open = xml.range(of: "<\(field)>"),
               let close = xml.range(of: "</\(field)>", range: open.upperBound..<xml.endIndex) {
                fields[field] = String(xml[open.upperBound..<close.lowerBound])
            }
        }
        return fields
    }
}

// MARK: - LAN relay

/// Token-guarded HTTP relay on the LAN: the TV fetches
/// http://<this device>:<port>/<token>/stream?u=<encoded upstream>, and
/// HLS playlists are rewritten so segments come back through the relay.
/// Upstream may be the spider's 127.0.0.1 proxy or a direct CDN address;
/// channel headers are applied upstream. Nothing is exposed beyond the
/// LAN and the token rotates per cast session.
final class DLNARelay: @unchecked Sendable {
    private let queue = DispatchQueue(label: "yingxia.dlna.relay")
    private var listener: NWListener?
    private var token = ""
    private var port: UInt16 = 0
    private var headers: [String: String] = [:]

    func url(for channel: Channel) async throws -> URL {
        headers = channel.headers
        if listener == nil { try await start() }
        guard let host = Self.lanAddress() else { throw DLNAError.badResponse }
        let encoded = Data(channel.url.absoluteString.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let ext = channel.url.pathExtension.isEmpty ? "mp4" : channel.url.pathExtension
        return URL(string: "http://\(host):\(port)/\(token)/stream.\(ext)?u=\(encoded)")!
    }

    func stop() {
        listener?.cancel(); listener = nil; port = 0
    }

    private func start() async throws {
        token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let server = try NWListener(using: .tcp)
        listener = server
        server.newConnectionHandler = { [weak self] connection in
            connection.start(queue: DispatchQueue.global(qos: .userInitiated))
            self?.receive(connection, buffer: Data())
        }
        port = try await withCheckedThrowingContinuation { continuation in
            let box = ResumeOnce<UInt16>(continuation)
            server.stateUpdateHandler = { state in
                switch state {
                case .ready: box.resume(.success(server.port?.rawValue ?? 0))
                case .failed(let error): box.resume(.failure(error))
                case .cancelled: box.resume(.failure(CancellationError()))
                default: break
                }
            }
            server.start(queue: queue)
        }
    }

    private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }
        func resume(_ result: Result<T, Error>) {
            lock.lock(); let pending = continuation; continuation = nil; lock.unlock()
            pending?.resume(with: result)
        }
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, complete, _ in
            guard let self else { connection.cancel(); return }
            var bytes = buffer
            if let data { bytes.append(data) }
            guard let headEnd = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                if complete || bytes.count > 65536 { connection.cancel() }
                else { self.receive(connection, buffer: bytes) }
                return
            }
            let head = String(decoding: bytes[..<headEnd.lowerBound], as: UTF8.self)
            Task { await self.serve(connection, head: head) }
        }
    }

    private func serve(_ connection: NWConnection, head: String) async {
        defer { connection.cancel() }
        let lines = head.split(separator: "\r\n").map(String.init)
        guard let requestLine = lines.first else { return }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" || parts[0] == "HEAD",
              let target = URL(string: "http://relay\(parts[1])"),
              target.path.hasPrefix("/\(token)/"),
              let encoded = URLComponents(url: target, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "u" })?.value,
              let upstream = Self.decode(encoded) else {
            return respond(connection, status: 403, type: "text/plain", body: Data("forbidden".utf8))
        }
        var request = URLRequest(url: upstream, timeoutInterval: 30)
        request.httpMethod = String(parts[0])
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        for line in lines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let name = kv[0].lowercased()
            if name == "range" || name == "user-agent" {
                if headers.keys.allSatisfy({ $0.lowercased() != name }) {
                    request.setValue(kv[1].trimmingCharacters(in: .whitespaces), forHTTPHeaderField: String(kv[0]))
                }
            }
        }
        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 502
            var type = http?.value(forHTTPHeaderField: "Content-Type") ?? Self.mime(for: upstream)
            let isPlaylist = type.contains("mpegurl") || upstream.pathExtension.lowercased() == "m3u8"
            if isPlaylist && status == 200 {
                var data = Data()
                for try await byte in bytes { data.append(byte) }
                let rewritten = rewritePlaylist(String(decoding: data, as: UTF8.self), base: upstream)
                type = "application/vnd.apple.mpegurl"
                return respond(connection, status: 200, type: type, body: Data(rewritten.utf8))
            }
            var head = "HTTP/1.1 \(status) OK\r\nContent-Type: \(type)\r\nAccept-Ranges: bytes\r\n"
            if let length = http?.value(forHTTPHeaderField: "Content-Length") {
                head += "Content-Length: \(length)\r\n"
            }
            if let range = http?.value(forHTTPHeaderField: "Content-Range") {
                head += "Content-Range: \(range)\r\n"
            }
            head += "Connection: close\r\n\r\n"
            await send(connection, Data(head.utf8))
            if parts[0] == "HEAD" { return }
            var chunk = Data()
            chunk.reserveCapacity(65536)
            for try await byte in bytes {
                chunk.append(byte)
                if chunk.count >= 65536 {
                    await send(connection, chunk)
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            if !chunk.isEmpty { await send(connection, chunk) }
        } catch {
            respond(connection, status: 502, type: "text/plain", body: Data("upstream failed".utf8))
        }
    }

    private func rewritePlaylist(_ text: String, base: URL) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                // URI="..." attributes (keys, alternate renditions).
                guard let start = trimmed.range(of: "URI=\""),
                      let end = trimmed.range(of: "\"", range: start.upperBound..<trimmed.endIndex) else {
                    return String(line)
                }
                let uri = String(trimmed[start.upperBound..<end.lowerBound])
                guard let absolute = URL(string: uri, relativeTo: base)?.absoluteURL else { return String(line) }
                return trimmed.replacingCharacters(in: start.upperBound..<end.lowerBound,
                                                   with: relayURL(for: absolute).absoluteString)
            }
            guard !trimmed.isEmpty, let absolute = URL(string: trimmed, relativeTo: base)?.absoluteURL else {
                return String(line)
            }
            return relayURL(for: absolute).absoluteString
        }.joined(separator: "\n")
    }

    private func relayURL(for upstream: URL) -> URL {
        let encoded = Data(upstream.absoluteString.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let host = Self.lanAddress() ?? "127.0.0.1"
        let ext = upstream.pathExtension.isEmpty ? "ts" : upstream.pathExtension
        return URL(string: "http://\(host):\(port)/\(token)/stream.\(ext)?u=\(encoded)")!
    }

    private func respond(_ connection: NWConnection, status: Int, type: String, body: Data) {
        let head = "HTTP/1.1 \(status) OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }

    private func send(_ connection: NWConnection, _ data: Data) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: data, completion: .contentProcessed { _ in continuation.resume() })
        }
    }

    private static func decode(_ encoded: String) -> URL? {
        var text = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        guard let data = Data(base64Encoded: text) else { return nil }
        return URL(string: String(decoding: data, as: UTF8.self))
    }

    static func mime(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "m3u8": "application/vnd.apple.mpegurl"
        case "mp4", "m4v": "video/mp4"
        case "mkv": "video/x-matroska"
        case "ts": "video/mp2t"
        case "flv": "video/x-flv"
        case "mov": "video/quicktime"
        case "avi": "video/x-msvideo"
        case "mp3": "audio/mpeg"
        default: "video/mp4"
        }
    }

    static func lanAddress() -> String? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        var fallback: String?
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: current.pointee.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if name == "en0" { return ip }
            if fallback == nil, !ip.hasPrefix("127.") { fallback = ip }
        }
        return fallback
    }
}

// MARK: - SenPlayer

enum SenPlayerHandoff {
    @MainActor static var installed: Bool {
        URL(string: "senplayer://").map { UIApplication.shared.canOpenURL($0) } ?? false
    }

    /// senplayer://x-callback-url/play?url=<enc>&name=<enc>&User-Agent=<enc>
    /// The stream address goes as-is: on the same device even the spider's
    /// 127.0.0.1 proxy is reachable from SenPlayer.
    @MainActor static func open(_ channel: Channel) -> Bool {
        var components = URLComponents()
        components.scheme = "senplayer"
        components.host = "x-callback-url"
        components.path = "/play"
        var items = [URLQueryItem(name: "url", value: channel.url.absoluteString),
                     URLQueryItem(name: "name", value: channel.name)]
        if let ua = channel.headers.first(where: { $0.key.lowercased() == "user-agent" })?.value {
            items.append(URLQueryItem(name: "User-Agent", value: ua))
        }
        components.queryItems = items
        guard let url = components.url else { return false }
        UIApplication.shared.open(url)
        Diagnostics.shared.record(.info, "senplayer", "open title=\(channel.name)")
        return true
    }
}
#endif
