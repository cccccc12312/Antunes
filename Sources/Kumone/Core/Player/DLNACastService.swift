#if os(iOS)
import Darwin
import Foundation
import Network
import os

struct DLNADevice: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let name: String
    let host: String
    let port: Int
    let locationURL: URL
    let avTransportControlURL: URL
    let renderingControlURL: URL?
    var isManual: Bool = false
}

/// 局域网 DLNA 投送服务：SSDP 组播/单播发现 + 手动 IP 探测 + UPnP AVTransport SOAP 控制 + 本地音频 HTTP 代理。
@MainActor
final class DLNACastService: ObservableObject {
    static let shared = DLNACastService()

    private static let log = Logger(subsystem: "sb.moe.kumone", category: "dlna")
    private static let manualDevicesKey = "antunes.dlna.manualDevices.v1"

    @Published private(set) var devices: [DLNADevice] = []
    @Published private(set) var connectedDevice: DLNADevice?
    @Published private(set) var isScanning = false
    @Published private(set) var isConnectingID: String?
    @Published private(set) var isAddingManual = false
    @Published var statusMessage: String?

    private var manualDevices: [DLNADevice] = []
    private var discoveredDevices: [DLNADevice] = []
    private var scanTask: Task<Void, Never>?
    private var castTask: Task<Void, Never>?
    private var lastCastKey: String?
    private let localServer = DLNALocalHTTPServer()

    private init() {
        loadManualDevices()
        rebuildDeviceList()
    }

    var isCasting: Bool { connectedDevice != nil }

    // MARK: - Discovery

    func startScan() {
        scanTask?.cancel()
        isScanning = true
        statusMessage = nil
        scanTask = Task { [weak self] in
            guard let self else { return }
            let locations = await Self.discoverSSDPLocations(timeout: 2.4)
            guard !Task.isCancelled else { return }
            var found: [DLNADevice] = []
            var seen = Set<String>()
            await withTaskGroup(of: DLNADevice?.self) { group in
                for url in locations {
                    group.addTask { await Self.fetchDeviceDescription(from: url, isManual: false) }
                }
                for await device in group {
                    guard let device, seen.insert(device.id).inserted else { continue }
                    found.append(device)
                }
            }
            guard !Task.isCancelled else { return }
            self.discoveredDevices = found.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            self.rebuildDeviceList()
            self.isScanning = false
        }
    }

    func stopScan() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
    }

    func addManualDevice(input rawInput: String) async -> Bool {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            statusMessage = String(localized: "请输入音箱 IP 地址", bundle: AppLanguage.bundle)
            return false
        }
        isAddingManual = true
        statusMessage = nil
        defer { isAddingManual = false }

        if let device = await Self.probeManualTarget(trimmed) {
            manualDevices.removeAll { $0.id == device.id || ($0.host == device.host && $0.port == device.port) }
            manualDevices.append(device)
            saveManualDevices()
            rebuildDeviceList()
            statusMessage = String(localized: "已添加「\(device.name)」", bundle: AppLanguage.bundle)
            return true
        } else {
            statusMessage = String(localized: "未在 \(trimmed) 发现支持 DLNA 的音箱，请确认已开启 DLNA 且在同一 Wi-Fi", bundle: AppLanguage.bundle)
            return false
        }
    }

    func removeManualDevice(_ device: DLNADevice) {
        if connectedDevice?.id == device.id {
            disconnect()
        }
        manualDevices.removeAll { $0.id == device.id }
        saveManualDevices()
        rebuildDeviceList()
    }

    // MARK: - Connection & Playback Control

    func toggleDevice(_ device: DLNADevice) {
        if connectedDevice?.id == device.id {
            disconnect()
        } else {
            connect(to: device)
        }
    }

    func connect(to device: DLNADevice) {
        castTask?.cancel()
        isConnectingID = device.id
        statusMessage = nil
        let previous = connectedDevice

        castTask = Task { [weak self] in
            guard let self else { return }
            if let previous, previous.id != device.id {
                try? await Self.sendSOAP(controlURL: previous.avTransportControlURL,
                                         action: "Stop",
                                         body: "<InstanceID>0</InstanceID>")
            }
            guard !Task.isCancelled else { return }
            self.connectedDevice = device
            self.isConnectingID = nil
            self.lastCastKey = nil
            PlayerService.shared.setDLNAMuted(true)

            let player = PlayerService.shared
            if let track = player.currentTrack, let stream = player.playbackStream(for: track.id) {
                await self.castStream(stream, track: track, to: device, startAt: player.progress, autoPlay: player.isPlaying)
            } else if player.currentTrack != nil {
                self.statusMessage = String(localized: "已连接「\(device.name)」，等待音频就绪", bundle: AppLanguage.bundle)
            } else {
                self.statusMessage = String(localized: "已连接「\(device.name)」", bundle: AppLanguage.bundle)
            }
        }
    }

    func disconnect() {
        castTask?.cancel()
        castTask = nil
        isConnectingID = nil
        lastCastKey = nil
        let target = connectedDevice
        connectedDevice = nil
        PlayerService.shared.setDLNAMuted(false)
        localServer.stop()
        if let target {
            Task.detached {
                try? await Self.sendSOAP(controlURL: target.avTransportControlURL,
                                         action: "Stop",
                                         body: "<InstanceID>0</InstanceID>")
            }
        }
    }

    // MARK: - PlayerService Hooks

    func onPlaybackStreamChanged(_ stream: PlayerService.PlaybackStream?, track: Track?, isPlaying: Bool, position: TimeInterval) {
        guard let device = connectedDevice, let stream, let track else { return }
        let key = "\(device.id)|\(track.id)|\(stream.url.absoluteString)|\(stream.localFileURL?.path ?? "")"
        guard key != lastCastKey else { return }
        castTask?.cancel()
        castTask = Task { [weak self] in
            guard let self else { return }
            await self.castStream(stream, track: track, to: device, startAt: position, autoPlay: isPlaying)
        }
    }

    func onPlayingChanged(_ playing: Bool) {
        guard let device = connectedDevice else { return }
        let action = playing ? "Play" : "Pause"
        let body = playing
            ? "<InstanceID>0</InstanceID><Speed>1</Speed>"
            : "<InstanceID>0</InstanceID>"
        Task.detached {
            try? await Self.sendSOAP(controlURL: device.avTransportControlURL, action: action, body: body)
        }
    }

    func onSeeked(to seconds: TimeInterval) {
        guard let device = connectedDevice else { return }
        let target = Self.formatDLNATime(seconds)
        let body = "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>\(target)</Target>"
        Task.detached {
            try? await Self.sendSOAP(controlURL: device.avTransportControlURL, action: "Seek", body: body)
        }
    }

    // MARK: - Cast Execution

    private func castStream(_ stream: PlayerService.PlaybackStream, track: Track, to device: DLNADevice, startAt: TimeInterval, autoPlay: Bool) async {
        let resolvedURL: URL?
        let mimeType = Self.mimeType(for: stream)
        if let local = stream.localFileURL ?? (stream.url.isFileURL ? stream.url : nil) {
            resolvedURL = localServer.serve(fileURL: local, contentType: mimeType)
        } else {
            resolvedURL = stream.url
        }

        guard let castURL = resolvedURL else {
            statusMessage = String(localized: "无法为本地音频建立局域网连接，请确认已接入 Wi-Fi", bundle: AppLanguage.bundle)
            return
        }

        let key = "\(device.id)|\(track.id)|\(stream.url.absoluteString)|\(stream.localFileURL?.path ?? "")"
        let metadata = Self.buildDIDLMetadata(track: track, mediaURL: castURL, mimeType: mimeType)
        let setURIBody = """
        <InstanceID>0</InstanceID>
        <CurrentURI>\(Self.xmlEscape(castURL.absoluteString))</CurrentURI>
        <CurrentURIMetaData>\(Self.xmlEscape(metadata))</CurrentURIMetaData>
        """
        do {
            try? await Self.sendSOAP(controlURL: device.avTransportControlURL,
                                     action: "Stop",
                                     body: "<InstanceID>0</InstanceID>")
            try await Self.sendSOAP(controlURL: device.avTransportControlURL,
                                    action: "SetAVTransportURI",
                                    body: setURIBody)
            if autoPlay {
                try await Self.sendSOAP(controlURL: device.avTransportControlURL,
                                        action: "Play",
                                        body: "<InstanceID>0</InstanceID><Speed>1</Speed>")
                if startAt >= 2 {
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled else { return }
                    let seekBody = "<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>\(Self.formatDLNATime(startAt))</Target>"
                    try? await Self.sendSOAP(controlURL: device.avTransportControlURL,
                                             action: "Seek",
                                             body: seekBody)
                }
            }
            lastCastKey = key
            statusMessage = nil
        } catch {
            Self.log.warning("DLNA cast failed: \(error.localizedDescription, privacy: .public)")
            statusMessage = String(localized: "投送到「\(device.name)」失败：\(error.localizedDescription)", bundle: AppLanguage.bundle)
        }
    }

    // MARK: - Persistence & Merging

    private func rebuildDeviceList() {
        var combined: [DLNADevice] = []
        var seen = Set<String>()
        for dev in discoveredDevices {
            if seen.insert(dev.id).inserted { combined.append(dev) }
        }
        for dev in manualDevices {
            if seen.insert(dev.id).inserted { combined.append(dev) }
        }
        devices = combined
    }

    private func loadManualDevices() {
        guard let data = UserDefaults.standard.data(forKey: Self.manualDevicesKey),
              let saved = try? JSONDecoder().decode([DLNADevice].self, from: data) else { return }
        manualDevices = saved
    }

    private func saveManualDevices() {
        guard let data = try? JSONEncoder().encode(manualDevices) else { return }
        UserDefaults.standard.set(data, forKey: Self.manualDevicesKey)
    }

    // MARK: - SSDP & Probing (Nonisolated Networking)

    nonisolated private static func discoverSSDPLocations(timeout: TimeInterval) async -> [URL] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let urls = performSSDPSearch(targetHost: "239.255.255.250", timeout: timeout)
                continuation.resume(returning: urls)
            }
        }
    }

    nonisolated private static func performSSDPSearch(targetHost: String, timeout: TimeInterval) -> [URL] {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var ttl: UInt8 = 2
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))

        var tv = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(1900).bigEndian
        inet_pton(AF_INET, targetHost, &addr.sin_addr)

        let targets = [
            "urn:schemas-upnp-org:service:AVTransport:1",
            "urn:schemas-upnp-org:device:MediaRenderer:1",
        ]
        for st in targets {
            let payload = "M-SEARCH * HTTP/1.1\r\nHOST: \(targetHost):1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: \(st)\r\n\r\n"
            payload.withCString { ptr in
                withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        _ = Darwin.sendto(fd, ptr, strlen(ptr), 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        var locations = Set<URL>()
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while Date() < deadline {
            let n = Darwin.recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { continue }
            guard let text = String(bytes: buffer[0..<n], encoding: .utf8)
                ?? String(bytes: buffer[0..<n], encoding: .isoLatin1) else { continue }
            for line in text.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.lowercased().hasPrefix("location:") {
                    let raw = trimmed.dropFirst("location:".count).trimmingCharacters(in: .whitespaces)
                    if let url = URL(string: raw), url.scheme?.lowercased() == "http" {
                        locations.insert(url)
                    }
                }
            }
        }
        return Array(locations)
    }

    nonisolated private static func probeManualTarget(_ input: String) async -> DLNADevice? {
        // 支持直接输入完整 description URL
        if input.lowercased().hasPrefix("http://"), let url = URL(string: input) {
            if let device = await fetchDeviceDescription(from: url, isManual: true) {
                return device
            }
        }
        let parts = input.split(separator: ":", maxSplits: 1).map(String.init)
        let host = parts[0]
        let explicitPort = parts.count > 1 ? Int(parts[1]) : nil

        // 1. 先向目标 IP 发单播 SSDP M-SEARCH（对小爱音箱、Sonos 等最准确）
        let unicastLocations: [URL] = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: performSSDPSearch(targetHost: host, timeout: 1.4))
            }
        }
        for loc in unicastLocations {
            if let device = await fetchDeviceDescription(from: loc, isManual: true) {
                return device
            }
        }

        // 2. 常见 DLNA / 小爱音箱 description XML 端口与路径并发探测
        var candidates: [URL] = []
        let paths = ["/description.xml", "/desc.xml", "/upnp/desc.xml", "/xml/device_description.xml", "/dmr/description.xml", "/rootDesc.xml"]
        let ports = explicitPort.map { [$0] } ?? [49152, 49153, 49154, 38400, 1400, 5200, 8080, 9197, 1990]
        for port in ports {
            for path in paths {
                if let u = URL(string: "http://\(host):\(port)\(path)") {
                    candidates.append(u)
                }
            }
        }
        return await withTaskGroup(of: DLNADevice?.self) { group in
            for url in candidates {
                group.addTask { await fetchDeviceDescription(from: url, isManual: true) }
            }
            for await result in group {
                if let result {
                    group.cancelAll()
                    return result
                }
            }
            return nil
        }
    }

    nonisolated private static func fetchDeviceDescription(from locationURL: URL, isManual: Bool) async -> DLNADevice? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.5
        config.timeoutIntervalForResource = 3.5
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(from: locationURL)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let xml = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                return nil
            }
            return parseDeviceXML(xml, locationURL: locationURL, isManual: isManual)
        } catch {
            return nil
        }
    }

    nonisolated private static func parseDeviceXML(_ xml: String, locationURL: URL, isManual: Bool) -> DLNADevice? {
        func firstTag(_ tag: String, in text: String) -> String? {
            let pattern = "<(?:[a-zA-Z0-9_-]+:)?\(tag)[^>]*>([\\s\\S]*?)</(?:[a-zA-Z0-9_-]+:)?\(tag)>"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { return nil }
            return text[range].trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let servicePattern = "<(?:[a-zA-Z0-9_-]+:)?service[^>]*>([\\s\\S]*?)</(?:[a-zA-Z0-9_-]+:)?service>"
        guard let serviceRegex = try? NSRegularExpression(pattern: servicePattern, options: [.caseInsensitive]) else { return nil }
        let matches = serviceRegex.matches(in: xml, range: NSRange(xml.startIndex..., in: xml))

        var avControl: URL?
        var rcControl: URL?
        for match in matches {
            guard let range = Range(match.range(at: 1), in: xml) else { continue }
            let block = String(xml[range])
            let serviceType = firstTag("serviceType", in: block)?.lowercased() ?? ""
            guard let controlPath = firstTag("controlURL", in: block), !controlPath.isEmpty,
                  let resolved = URL(string: controlPath, relativeTo: locationURL)?.absoluteURL else { continue }
            if serviceType.contains("avtransport") {
                avControl = resolved
            } else if serviceType.contains("renderingcontrol") {
                rcControl = resolved
            }
        }
        guard let avControl else { return nil }
        let name = xmlUnescape(firstTag("friendlyName", in: xml) ?? locationURL.host ?? String(localized: "DLNA 音箱", bundle: AppLanguage.bundle))
        let udn = firstTag("UDN", in: xml) ?? avControl.absoluteString
        return DLNADevice(
            id: udn,
            name: name,
            host: locationURL.host ?? "",
            port: locationURL.port ?? 80,
            locationURL: locationURL,
            avTransportControlURL: avControl,
            renderingControlURL: rcControl,
            isManual: isManual
        )
    }

    // MARK: - SOAP Transport

    nonisolated private static func sendSOAP(controlURL: URL, action: String, body: String) async throws {
        let service = "urn:schemas-upnp-org:service:AVTransport:1"
        let envelope = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
        <s:Body>
        <u:\(action) xmlns:u="\(service)">
        \(body)
        </u:\(action)>
        </s:Body>
        </s:Envelope>
        """
        var request = URLRequest(url: controlURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 6
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(service)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        request.httpBody = Data(envelope.utf8)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "DLNACast", code: code, userInfo: [NSLocalizedDescriptionKey: String(localized: "设备响应异常 (\(code))", bundle: AppLanguage.bundle)])
        }
    }

    nonisolated private static func mimeType(for stream: PlayerService.PlaybackStream) -> String {
        switch stream.format {
        case .flac: return "audio/flac"
        case .m4a: return "audio/mp4"
        case .mp3: return "audio/mpeg"
        case nil:
            let ext = (stream.localFileURL ?? stream.url).pathExtension.lowercased()
            if ext == "flac" { return "audio/flac" }
            if ext == "m4a" || ext == "aac" { return "audio/mp4" }
            return "audio/mpeg"
        }
    }

    nonisolated private static func buildDIDLMetadata(track: Track, mediaURL: URL, mimeType: String) -> String {
        let title = xmlEscape(track.name)
        let artist = xmlEscape(track.artistNames)
        let album = xmlEscape(track.album.name)
        let artTag: String
        if let pic = track.album.picUrl, !pic.isEmpty {
            artTag = "<upnp:albumArtURI>\(xmlEscape(pic))</upnp:albumArtURI>"
        } else {
            artTag = ""
        }
        return """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">
        <item id="\(track.id)" parentID="0" restricted="1">
        <dc:title>\(title)</dc:title>
        <upnp:artist>\(artist)</upnp:artist>
        <upnp:album>\(album)</upnp:album>
        \(artTag)
        <upnp:class>object.item.audioItem.musicTrack</upnp:class>
        <res protocolInfo="http-get:*:\(mimeType):*">\(xmlEscape(mediaURL.absoluteString))</res>
        </item>
        </DIDL-Lite>
        """
    }

    nonisolated private static func formatDLNATime(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let h = clamped / 3600
        let m = (clamped % 3600) / 60
        let s = clamped % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }

    nonisolated private static func xmlEscape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    nonisolated private static func xmlUnescape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}

/// 轻量级局域网 HTTP 静态文件服务：仅在投送本地离线/缓存音频时启用，支持 HTTP Range 拖动进度。
private final class DLNALocalHTTPServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "antunes.dlna.http", qos: .utility)
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var currentFile: (token: String, url: URL, contentType: String)?

    func serve(fileURL: URL, contentType: String) -> URL? {
        guard let wifiIP = Self.wifiIPv4Address() else { return nil }
        let token = UUID().uuidString
        let ext = fileURL.pathExtension.isEmpty ? "mp3" : fileURL.pathExtension
        queue.sync {
            self.currentFile = (token, fileURL, contentType)
            self.ensureListenerLocked()
        }
        guard port > 0 else { return nil }
        return URL(string: "http://\(wifiIP):\(port)/\(token).\(ext)")
    }

    func stop() {
        queue.async {
            self.currentFile = nil
            self.listener?.cancel()
            self.listener = nil
            self.port = 0
        }
    }

    private func ensureListenerLocked() {
        if listener != nil, port > 0 { return }
        listener?.cancel()
        guard let newListener = try? NWListener(using: .tcp, on: .any) else { return }
        let semaphore = DispatchSemaphore(value: 0)
        newListener.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                self?.port = newListener.port?.rawValue ?? 0
                semaphore.signal()
            } else if case .failed = state {
                semaphore.signal()
            }
        }
        newListener.newConnectionHandler = { [weak self] conn in
            self?.handle(connection: conn)
        }
        newListener.start(queue: queue)
        listener = newListener
        _ = semaphore.wait(timeout: .now() + 1.5)
    }

    private func handle(connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let req = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            self.respond(to: req, on: connection)
        }
    }

    private func respond(to request: String, on connection: NWConnection) {
        let lines = request.components(separatedBy: "\r\n")
        let firstLine = lines.first ?? ""
        let parts = firstLine.split(separator: " ")
        let method = parts.first.map(String.init) ?? "GET"
        let path = parts.count > 1 ? String(parts[1]) : "/"

        guard let served = currentFile, path.contains(served.token),
              let attrs = try? FileManager.default.attributesOfItem(atPath: served.url.path),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value, fileSize > 0 else {
            let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(notFound.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        var start: Int64 = 0
        var end: Int64 = fileSize - 1
        var isPartial = false
        if let rangeLine = lines.first(where: { $0.lowercased().hasPrefix("range:") }),
           let eq = rangeLine.firstIndex(of: "=") {
            let spec = rangeLine[rangeLine.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            if let s = Int64(bounds.first ?? "") {
                start = max(0, min(s, fileSize - 1))
                isPartial = true
            }
            if bounds.count > 1, let e = Int64(bounds[1]) {
                end = max(start, min(e, fileSize - 1))
            }
        }
        let length = end - start + 1
        let statusLine = isPartial ? "HTTP/1.1 206 Partial Content" : "HTTP/1.1 200 OK"
        var header = "\(statusLine)\r\nContent-Type: \(served.contentType)\r\nAccept-Ranges: bytes\r\nContent-Length: \(length)\r\nConnection: close\r\n"
        if isPartial {
            header += "Content-Range: bytes \(start)-\(end)/\(fileSize)\r\n"
        }
        header += "\r\n"

        guard method != "HEAD" else {
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            guard error == nil, let self else { connection.cancel(); return }
            self.streamFile(url: served.url, offset: start, remaining: length, on: connection)
        })
    }

    private func streamFile(url: URL, offset: Int64, remaining: Int64, on connection: NWConnection) {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            connection.cancel()
            return
        }
        do {
            try handle.seek(toOffset: UInt64(offset))
        } catch {
            try? handle.close()
            connection.cancel()
            return
        }
        func sendNext(_ left: Int64) {
            if left <= 0 {
                try? handle.close()
                connection.cancel()
                return
            }
            let chunkSize = Int(min(left, 65536))
            let chunk = (try? handle.read(upToCount: chunkSize)) ?? Data()
            if chunk.isEmpty {
                try? handle.close()
                connection.cancel()
                return
            }
            connection.send(content: chunk, completion: .contentProcessed { error in
                if error != nil {
                    try? handle.close()
                    connection.cancel()
                } else {
                    sendNext(left - Int64(chunk.count))
                }
            })
        }
        sendNext(remaining)
    }

    private static func wifiIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var fallback: String?
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            guard let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: interface.ifa_name)
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: hostname)
            if name == "en0" { return ip }
            if fallback == nil, !ip.hasPrefix("127.") { fallback = ip }
        }
        return fallback
    }
}
#endif
