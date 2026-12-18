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
    @PerceptionIgnored private var lastTransport = ""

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
        castStarted = Date(); sawPlaying = false; lastRelTime = position; lastDuration = 0; lastTransport = ""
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
                    if let rel = info["RelTime"].flatMap(Self.parseClock) {
                        if rel > self.lastRelTime + 1 { self.sawPlaying = true }
                        self.lastRelTime = rel
                    }
                    if let dur = info["TrackDuration"].flatMap(Self.parseClock), dur > 0 { self.lastDuration = dur }
                }
                if transport != self.lastTransport {
                    self.lastTransport = transport
                    Diagnostics.shared.record(.info, "dlna",
                        "transport=\(transport) rel=\(Int(self.lastRelTime)) dur=\(Int(self.lastDuration)) sawPlaying=\(self.sawPlaying)")
                }
                let elapsed = Date().timeIntervalSince(self.castStarted)
                let nearEnd = self.lastDuration > 0 && self.lastRelTime >= self.lastDuration - 20
                let endedUnknown = self.lastDuration == 0 && elapsed > 90
                // 4XVR-class renderers end as STOPPED or NO_MEDIA_PRESENT;
                // some park at PAUSED_PLAYBACK on the last frame.
                let ended = transport == "STOPPED" || transport == "NO_MEDIA_PRESENT"
                    || (transport == "PAUSED_PLAYBACK" && nearEnd)
                guard ended, self.sawPlaying, elapsed > 20, nearEnd || endedUnknown else { continue }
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

    // Build 114: ported from upstream jo32 DLNA.swift collectLocations.
    // Differences from 113 that mattered: unicast M-SEARCH carries no MX
    // (UPnP 1.1; some renderers ignore unicast searches with MX), sends go
    // out in batches of 32 interleaved with reads (113 blasted ~1000
    // packets then read, losing replies to a full receive buffer), the
    // socket is bound with IP_MULTICAST_IF pinned to the LAN interface
    // (VPN default route otherwise swallows it), interface choice is
    // en*/bridge up+non-loopback, and neighbours cover up to a /22.
    // Upstream signed builds also carry the multicast entitlement
    // (com.apple.developer.networking.multicast, Apple-approved managed
    // capability); this unsigned build cannot, so unicast always runs.
    private static func searchBlocking(hosts: [String]?) -> [URL] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var any = sockaddr_in()
        any.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        any.sin_family = sa_family_t(AF_INET)
        any.sin_addr = in_addr(s_addr: INADDR_ANY)
        _ = withUnsafePointer(to: &any) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var rcvbuf: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, socklen_t(MemoryLayout<Int32>.size))
        let interface = localInterface()
        if let interface {
            var outgoing = in_addr(s_addr: inet_addr(interface.address))
            setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &outgoing, socklen_t(MemoryLayout<in_addr>.size))
        }
        var ttl: UInt8 = 2
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))

        func send(_ text: String, to host: String) -> Bool {
            var destination = sockaddr_in()
            destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            destination.sin_family = sa_family_t(AF_INET)
            destination.sin_port = in_port_t(1900).bigEndian
            destination.sin_addr = in_addr(s_addr: inet_addr(host))
            let bytes = Array(text.utf8)
            return withUnsafePointer(to: &destination) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            } == bytes.count
        }
        // Build 115: WebHTV (jUPnP) discovers 4XVR where 114 could not.
        // jUPnP searches ST: ssdp:all with HOST: 239.255.255.250:1900 and
        // MX, and its registry also hears NOTIFY ssdp:alive. 114 unicast
        // only MediaRenderer:1 with HOST set to the target's own address
        // and no MX — renderers that validate HOST against the multicast
        // address, or only answer ssdp:all/rootdevice, stay silent. So
        // every host now gets the jUPnP-shaped packet (HOST always the
        // multicast address, MX: 2) for ssdp:all plus MediaRenderer:1,
        // and we try joining the multicast group to hear NOTIFY too
        // (may still be refused without the entitlement; logged).
        func message(st: String) -> String {
            ["M-SEARCH * HTTP/1.1", "HOST: 239.255.255.250:1900",
             "MAN: \"ssdp:discover\"", "MX: 2", "ST: \(st)",
             "USER-AGENT: iOS/17 UPnP/1.1 Yingxia/1.0", "", ""].joined(separator: "\r\n")
        }
        let searchTypes = ["ssdp:all", "urn:schemas-upnp-org:device:MediaRenderer:1"]
        var membership: Int32 = 0
        if let interface {
            var group = ip_mreq()
            group.imr_multiaddr = in_addr(s_addr: inet_addr("239.255.255.250"))
            group.imr_interface = in_addr(s_addr: inet_addr(interface.address))
            membership = setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &group,
                                    socklen_t(MemoryLayout<ip_mreq>.size))
            if membership != 0 {
                Diagnostics.shared.record(.info, "dlna", "multicast join refused errno=\(errno)")
            }
        }

        var multicastOK = false
        if hosts == nil {
            multicastOK = send(message(st: "ssdp:all"), to: "239.255.255.250")
            if multicastOK { _ = send(message(st: "ssdp:all"), to: "239.255.255.250") }
            else { Diagnostics.shared.record(.info, "dlna", "multicast search not sent errno=\(errno)") }
        }
        var unicast = hosts ?? interface.map { neighbours(of: $0.address, netmask: $0.netmask) } ?? []
        let sweepCount = unicast.count
        var refused = 0, refusal: Int32 = 0
        var locations: [URL] = [], seen = Set<String>(), replies = 0
        let deadline = Date().addingTimeInterval(hosts == nil ? 6 : 3)
        var buffer = [UInt8](repeating: 0, count: 8192)
        while Date() < deadline {
            if !unicast.isEmpty {
                for host in unicast.prefix(32) {
                    for st in searchTypes where !send(message(st: st), to: host) {
                        refused += 1
                        if refusal == 0 { refusal = errno }
                    }
                }
                unicast.removeFirst(min(32, unicast.count))
            }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, unicast.isEmpty ? 200 : 20) > 0 else { continue }
            let count = recv(fd, &buffer, buffer.count, 0)
            guard count > 0 else { continue }
            replies += 1
            let text = String(decoding: buffer[0..<count], as: UTF8.self)
            guard text.hasPrefix("HTTP/1.1 200") || text.hasPrefix("HTTP/1.0 200") || text.hasPrefix("NOTIFY")
            else { continue }
            for line in text.components(separatedBy: "\n") {
                guard let colon = line.firstIndex(of: ":"),
                      line[..<colon].trimmingCharacters(in: .whitespaces)
                        .caseInsensitiveCompare("LOCATION") == .orderedSame else { continue }
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if let url = URL(string: value), url.scheme == "http", url.host != nil,
                   seen.insert(url.absoluteString).inserted {
                    locations.append(url)
                }
            }
        }
        Diagnostics.shared.record(.info, "dlna",
            "search sweep=\(sweepCount) refused=\(refused) errno=\(refusal) replies=\(replies) locations=\(locations.count) multicast=\(multicastOK ? "sent" : "blocked") join=\(membership == 0 ? "ok" : "refused") interface=\(interface?.address ?? "none")")
        return locations
    }

    /// Upstream neighbours(): networks larger than a /22 cut to the /24
    /// around this device; includes this device itself.
    private static func neighbours(of address: String, netmask: String) -> [String] {
        func number(_ text: String) -> UInt32? {
            let parts = text.split(separator: ".").compactMap { UInt32($0) }
            guard parts.count == 4, parts.allSatisfy({ $0 < 256 }) else { return nil }
            return parts.reduce(0) { $0 << 8 | $1 }
        }
        guard let own = number(address), var mask = number(netmask), mask != 0 else { return [] }
        if ~mask > 1023 { mask = 0xFFFF_FF00 }
        let network = own & mask, last = network | ~mask
        guard last > network + 1 else { return [] }
        return (network + 1..<last).map { "\($0 >> 24).\($0 >> 16 & 255).\($0 >> 8 & 255).\($0 & 255)" }
    }

    /// Upstream localInterface(): Wi-Fi/Ethernet (en*/bridge), up,
    /// non-loopback; a VPN tunnel is never chosen.
    private static func localInterface() -> (address: String, netmask: String)? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var found: [(name: String, address: String, netmask: String)] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  let mask = entry.ifa_netmask,
                  entry.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            let name = String(cString: entry.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            found.append((name, numeric(address), numeric(mask)))
        }
        found.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return found.first.map { ($0.address, $0.netmask) }
    }

    private static func numeric(_ address: UnsafeMutablePointer<sockaddr>) -> String {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { return "" }
        return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Fetch a device description and pull the AVTransport control URL.
    /// Upstream parses with XMLParser (embedded-device services included);
    /// 113's string scan could pick a wrong controlURL.
    static func describe(_ location: URL, timeout: Double = 4) async -> DLNARenderer? {
        var request = URLRequest(url: location, timeoutInterval: timeout)
        request.setValue("Yingxia/1.0 UPnP/1.1", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        let reader = DescriptionReader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        guard parser.parse() || reader.services.contains(where: { $0.type.contains("AVTransport") }),
              let service = reader.services.first(where: { $0.type.contains(":service:AVTransport:") }),
              !service.control.isEmpty else { return nil }
        let base = reader.urlBase.flatMap(URL.init(string:)) ?? location
        guard let controlURL = resolve(service.control, against: base) else { return nil }
        let name = reader.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return DLNARenderer(name: name.isEmpty ? (location.host ?? "DLNA 设备") : name,
                            controlURL: controlURL, serviceType: service.type)
    }

    /// Upstream resolve(): not URL(string:relativeTo:) — some TVs name
    /// theirs `_urn:..._control`, which reads as a URL scheme.
    private static func resolve(_ control: String, against base: URL) -> URL? {
        let control = control.trimmingCharacters(in: .whitespacesAndNewlines)
        if control.lowercased().hasPrefix("http://") || control.lowercased().hasPrefix("https://") {
            return URL(string: control)
        }
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        let parts = control.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(parts[0]).removingPercentEncoding ?? String(parts[0])
        if path.hasPrefix("/") { components.path = path }
        else {
            let directory = components.path.hasSuffix("/")
                ? components.path : (components.path as NSString).deletingLastPathComponent
            components.path = (directory.hasSuffix("/") ? directory : directory + "/") + path
        }
        components.query = parts.count > 1 ? String(parts[1]) : nil
        components.fragment = nil
        return components.url
    }
}

/// Upstream DescriptionReader: root name/model/UDN + every service.
private final class DescriptionReader: NSObject, XMLParserDelegate {
    struct Service { var type = "", control = "" }
    var name = "", model = "", udn = ""
    var urlBase: String?
    var services: [Service] = []
    private var service: Service?
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        text = ""
        if Self.local(element) == "service" { service = Service() }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?,
                qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch Self.local(element) {
        case "friendlyName" where name.isEmpty: name = value
        case "modelName" where model.isEmpty: model = value
        case "UDN" where udn.isEmpty: udn = value
        case "URLBase": urlBase = value
        case "serviceType": service?.type = value
        case "controlURL": service?.control = value
        case "service": if let service { services.append(service) }; service = nil
        default: break
        }
        text = ""
    }
    static func local(_ name: String) -> String { name.split(separator: ":").last.map(String.init) ?? name }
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
