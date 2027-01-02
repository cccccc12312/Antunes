import Foundation

/// 通过用户启用的自定义音源脚本解析音频直链与测量延迟。
enum CustomSourceResolver {
    static let searchablePlatforms = ["wy", "tx", "kg", "kw"]
    static let browserUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
    static let tokenOrder = [
        "128k", "320k", "flac", "flac24bit",
        "hires", "dolby", "viper_clear", "atmos",
        "jyeffect", "viper_atmos", "atmos_2", "atmos_plus",
        "sky", "viper_tape", "master", "jymaster",
    ]
    static let minimumBitrate: Double = 96_000
    static let preferenceWindow: TimeInterval = 8

    struct ResolvedStream: Sendable {
        let url: URL
        let quality: String
        let scriptName: String
        let sourcePlatform: String
        let isFLAC: Bool
        var format: OfflineAudioFormat? = nil
        var bitrateKbps: Double? = nil
    }

    enum ResolveError: LocalizedError {
        case noStream(String)
        case noMatch

        var errorDescription: String? {
            switch self {
            case .noStream(let msg): return msg
            case .noMatch: return String(localized: "未匹配到歌曲", bundle: AppLanguage.bundle)
            }
        }
    }

    private static let probeSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 6
        return URLSession(configuration: configuration)
    }()

    /// 并行询问所有已启用的脚本，列表靠前的优先胜出。
    static func resolve(track: Track, quality: AudioQuality) async -> ResolvedStream? {
        let scripts = await MainActor.run {
            CustomSourceStore.shared.enabledSources.map { (id: $0.id, name: $0.name) }
        }
        guard !scripts.isEmpty else { return nil }

        enum Outcome: Sendable { case found(ResolvedStream), failed }
        enum Event: Sendable { case finished(Int, Outcome), windowEnded }

        return await withTaskGroup(of: Event.self) { group in
            for (index, script) in scripts.enumerated() {
                group.addTask {
                    do {
                        let (runtime, capabilities) = try await CustomSourceStore.shared.runtime(for: script.id)
                        let stream = try await resolveSingle(track: track, quality: quality, scriptName: script.name,
                                                             runtime: runtime, capabilities: capabilities)
                        return .finished(index, .found(stream))
                    } catch {
                        return .finished(index, .failed)
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(preferenceWindow * 1_000_000_000))
                return .windowEnded
            }
            defer { group.cancelAll() }

            var outcomes: [Outcome?] = Array(repeating: nil, count: scripts.count)
            var takesAny = false
            for await event in group {
                switch event {
                case .finished(let idx, let outcome): outcomes[idx] = outcome
                case .windowEnded: takesAny = true
                }
                for outcome in outcomes {
                    if case .found(let stream)? = outcome { return stream }
                    if outcome == nil, !takesAny { break }
                }
                if !outcomes.contains(where: { $0 == nil }) { break }
            }
            return nil
        }
    }

    struct Candidate: Identifiable, Sendable {
        let sourceID: String
        let sourceName: String
        let platform: String
        let token: String
        let quality: AudioQuality
        let selectionTier: AudioQuality
        let stream: ResolvedStream
        let format: OfflineAudioFormat
        let byteCount: Int64
        var bitrateKbps: Double? = nil
        var id: String { "\(sourceID)|\(platform)|\(token)" }

        var menuOption: MenuOption {
            MenuOption(sourceID: sourceID, sourceName: sourceName, platform: platform, token: token,
                       quality: quality, byteCount: byteCount > 0 ? byteCount : nil,
                       format: format.rawValue.uppercased(), bitrateKbps: bitrateKbps)
        }
    }

    struct MenuOption: Codable, Identifiable, Sendable {
        let sourceID: String
        let sourceName: String
        let platform: String
        let token: String
        let quality: AudioQuality
        var previous: Bool? = nil
        /// 这一档文件的字节数、容器格式与码率；老缓存里没有这些项时按 nil 显示。
        var byteCount: Int64? = nil
        var format: String? = nil
        var bitrateKbps: Double? = nil
        var id: String { "\(sourceID)|\(platform)|\(token)" }
        var requestedTier: AudioQuality {
            CustomSourceResolver.queryTier(for: token) ?? (quality == .higher ? .exhigh : quality)
        }
    }

    static func menuTier(for candidate: Candidate) -> AudioQuality {
        candidate.menuOption.requestedTier
    }

    // Only merge aliases of the same requested tier. Different requests can
    // share a measured tier without being the same menu option.
    static func menuCandidates(_ candidates: [Candidate]) -> [Candidate] {
        var rows: [Candidate] = []
        var indices: [[String]: Int] = [:]
        for candidate in candidates {
            let tier = menuTier(for: candidate)
            let key = [candidate.sourceID, candidate.platform, tier.rawValue]
            if let index = indices[key] {
                if candidate.quality.qualityRank == tier.qualityRank, rows[index].quality.qualityRank != tier.qualityRank {
                    rows[index] = candidate
                }
            } else {
                indices[key] = rows.count
                rows.append(candidate)
            }
        }
        return rows
    }

    static func queryTier(for token: String) -> AudioQuality? {
        guard tokenOrder.contains(token.lowercased()) else { return nil }
        return quality(forToken: token)
    }

    static func settingsTiers(capabilities: [LXScriptRuntime.Capabilities?]) -> [AudioQuality] {
        let matchable = searchablePlatforms + ["kw", "qs", "qsvip"]
        let tokens = capabilities.compactMap { $0 }.flatMap { declared in matchable.flatMap { declared[$0] ?? [] } }
        let supported = Set(tokens.compactMap(queryTier(for:)))
        if supported.isEmpty, capabilities.contains(where: { $0?.isEmpty != false }) {
            return [.standard, .exhigh, .lossless, .hires]
        }
        return AudioQuality.allCases.filter { supported.contains($0) }
    }

    // Keep the source request separate from what the returned file can prove.
    static func selectionTier(requested: AudioQuality, measured: AudioQuality, isMP4: Bool, bitrate: Double?) -> AudioQuality {
        if requested == .jymaster, measured == .hires { return requested }
        if (requested == .sky || requested == .jyeffect),
           measured == .lossless || measured == .hires || (isMP4 && (bitrate ?? 0) >= 240_000) {
            return requested
        }
        return measured
    }

    private struct LookupKey: Hashable, Sendable {
        let scope: String
        let origin: MusicPlatform
        let trackID: Int
        let scripts: [String]
    }

    private actor DiscoveryHistory {
        struct MatchKey: Hashable { let track: LookupKey; let platform: String }
        private var matches: [MatchKey: (ContinuousClock.Instant, Data)] = [:]
        private var options: [LookupKey: [(ContinuousClock.Instant, MenuOption)]] = [:]
        private let ttl = Duration.seconds(600)

        func catalog(_ key: LookupKey, platform: String) -> Data? {
            let known = matches[.init(track: key, platform: platform)]
            return known.flatMap { $0.0.duration(to: .now) < ttl ? $0.1 : nil }
        }

        func keepCatalog(_ data: Data, for key: LookupKey, platform: String) {
            matches[.init(track: key, platform: platform)] = (.now, data)
            if matches.count > 240, let oldest = matches.min(by: { $0.value.0 < $1.value.0 })?.key { matches[oldest] = nil }
        }

        func keepOptions(_ rows: [MenuOption], for key: LookupKey) {
            guard !rows.isEmpty else { return }
            let now = ContinuousClock.now
            let ids = Set(rows.map(\.id))
            let old = options[key, default: []].filter { $0.0.duration(to: now) < ttl && !ids.contains($0.1.id) }
            options[key] = rows.map { (now, $0) } + old
            if options.count > 80, let oldest = options.min(by: {
                ($0.value.first?.0 ?? now) < ($1.value.first?.0 ?? now)
            })?.key { options[oldest] = nil }
        }

        func previousOptions(for key: LookupKey) -> [MenuOption] {
            options[key, default: []].filter { $0.0.duration(to: .now) < ttl }.map { $0.1 }
        }
    }

    private static let history = DiscoveryHistory()

    @MainActor private static func lookupContext(_ track: Track) -> (MusicPlatform, LookupKey?) {
        let origin = track.platformSong?.source.platform ?? (QQMusicAuth.shared.trackMeta(for: track.id) == nil ? .netease : .qq)
        let key = AccountStore.shared.offlineScope.map { scope in
            LookupKey(scope: scope, origin: origin, trackID: track.id,
                      scripts: CustomSourceStore.shared.enabledSources.map { "\($0.id):\($0.importedAt.timeIntervalSinceReferenceDate)" })
        }
        return (origin, key)
    }

    private static func catalogMusicInfo(platform: String, track: Track, origin: MusicPlatform,
                                         key: LookupKey?) async throws -> [String: Any]? {
        if let key, let data = await history.catalog(key, platform: platform),
           let cached = try JSONSerialization.jsonObject(with: data) as? [String: Any] { return cached }
        let found = try await musicInfo(platform: platform, track: track, origin: origin)
        if let key, let found, let data = try? JSONSerialization.data(withJSONObject: found),
           await lookupContext(track).1 == key { await history.keepCatalog(data, for: key, platform: platform) }
        return found
    }

    static func qualityMenu(track: Track, onVerified: (@MainActor @Sendable (MenuOption) -> Void)? = nil) async -> [MenuOption] {
        let (_, key) = await lookupContext(track)
        let fresh = menuCandidates(await scanCandidates(track: track, ceiling: nil, stopAtExact: false, onVerified: onVerified)).map(\.menuOption)
        guard let key else { return fresh }
        guard !Task.isCancelled, await lookupContext(track).1 == key else { return [] }
        let previous = await history.previousOptions(for: key)
        var seen = Set(fresh.map { [$0.sourceID, $0.platform, $0.requestedTier.rawValue] })
        return fresh + previous.compactMap { row in
            guard seen.insert([row.sourceID, row.platform, row.requestedTier.rawValue]).inserted else { return nil }
            var cached = row
            cached.previous = true
            return cached
        }
    }

    /// Query each declared tier without the normal playback quality fallback.
    /// `onCandidate` 在每一行通过验证的瞬间回调，播放链路用它做到「命中即播」：起播不必等整轮扫描结束。
    static func availableQualities(track: Track, ceiling: AudioQuality? = nil,
                                    exactTier: AudioQuality? = nil,
                                    firstFoundOnly: Bool = false,
                                    onCandidate: (@MainActor @Sendable (Candidate) -> Void)? = nil) async -> [Candidate] {
        let effectiveFirstOnly = exactTier == nil && firstFoundOnly
        let effectiveStopAtExact = exactTier != nil || (ceiling != nil && !effectiveFirstOnly)
        return await scanCandidates(track: track, ceiling: ceiling, exactTier: exactTier,
                                    stopAtExact: effectiveStopAtExact,
                                    firstFoundOnly: effectiveFirstOnly, onCandidate: onCandidate)
    }

    private static func scanCandidates(track: Track, ceiling: AudioQuality?, exactTier: AudioQuality? = nil,
                                       stopAtExact: Bool,
                                       firstFoundOnly: Bool = false,
                                       onVerified: (@MainActor @Sendable (MenuOption) -> Void)? = nil,
                                       onCandidate: (@MainActor @Sendable (Candidate) -> Void)? = nil) async -> [Candidate] {
        let scripts = await MainActor.run { CustomSourceStore.shared.enabledSources.map { (id: $0.id, name: $0.name) } }
        let (origin, key) = await lookupContext(track)
        let targetRank = exactTier?.qualityRank ?? ceiling?.qualityRank
        let probeScript: @Sendable ((id: String, name: String)) async -> [Candidate] = { script in
            guard !Task.isCancelled,
                  let (runtime, capabilities) = try? await CustomSourceStore.shared.runtime(for: script.id) else { return [] }
            let platforms = candidatePlatforms(for: origin, declared: capabilities)
            // 与 Android 的 `scanVerified` 同一套提前返回：`firstFoundOnly` 时第一个有结果的平台到手就收工，
            // 不再 join 其余平台；`stopAtExact` 时按档位精确命中才收工。
            return await orderedPlatformResults(platforms, stop: { row in
                guard stopAtExact, let targetRank else { return false }
                return row.selectionTier.qualityRank >= targetRank
            }, stopOnFirstNonEmpty: firstFoundOnly) { platform in
                await probePlatform(platform, track: track, origin: origin, key: key, runtime: runtime,
                                    declared: capabilities[platform] ?? [], sourceID: script.id, sourceName: script.name,
                                    ceiling: ceiling, exactTier: exactTier, stopAtExact: stopAtExact, firstFoundOnly: firstFoundOnly,
                                    onVerified: onVerified, onCandidate: onCandidate)
            }
        }
        var qualities: [Candidate] = []
        if onVerified != nil {
            qualities = await orderedPlatformResults(scripts, stop: { _ in false }, probe: probeScript)
        } else {
            for script in scripts {
                let rows = await probeScript(script)
                qualities.append(contentsOf: rows)
                // 每个脚本只探到第一个成功的平台为止（与 Coda 的 firstFoundOnly 一致）。
                if firstFoundOnly, !rows.isEmpty { break }
                if stopAtExact, let targetRank, rows.contains(where: { $0.selectionTier.qualityRank >= targetRank }) { break }
            }
        }
        guard !Task.isCancelled else { return [] }
        if let key {
            guard await lookupContext(track).1 == key else { return [] }
            await history.keepOptions(menuCandidates(qualities).map(\.menuOption), for: key)
        }
        return qualities
    }

    private static func orderedPlatformResults<Input: Sendable, Row: Sendable>(
        _ inputs: [Input], stop: @Sendable (Row) -> Bool, stopOnFirstNonEmpty: Bool = false,
        probe: @escaping @Sendable (Input) async -> [Row]
    ) async -> [Row] {
        await withTaskGroup(of: (Int, [Row]).self) { group in
            for (index, input) in inputs.enumerated() {
                group.addTask { (index, await probe(input)) }
            }
            // Return rows in configured order; each verified row can reach the picker sooner.
            var ready: [Int: [Row]] = [:]
            var next = 0
            var result: [Row] = []
            for await (index, rows) in group {
                if Task.isCancelled { group.cancelAll(); break }
                // 先到先得：不等配置顺序里更靠前的平台，第一个非空结果到手就收工（对齐 Android `take()`）。
                if stopOnFirstNonEmpty, !rows.isEmpty {
                    group.cancelAll()
                    result.append(contentsOf: rows)
                    return result
                }
                ready[index] = rows
                while let batch = ready.removeValue(forKey: next) {
                    result.append(contentsOf: batch)
                    next += 1
                    if let last = batch.last, stop(last) {
                        group.cancelAll()
                        return result
                    }
                }
            }
            return result
        }
    }

    private static func probePlatform(_ platform: String, track: Track, origin: MusicPlatform, key: LookupKey?, runtime: LXScriptRuntime,
                                      declared: [String], sourceID: String, sourceName: String, ceiling: AudioQuality?,
                                      exactTier: AudioQuality? = nil,
                                      stopAtExact: Bool, firstFoundOnly: Bool,
                                      onVerified: (@MainActor @Sendable (MenuOption) -> Void)?,
                                      onCandidate: (@MainActor @Sendable (Candidate) -> Void)? = nil) async -> [Candidate] {
        guard !Task.isCancelled, let info = try? await catalogMusicInfo(platform: platform, track: track, origin: origin, key: key) else { return [] }
        let known = tokenOrder.reversed().compactMap { key in declared.first { $0.lowercased() == key } }
        let baseTokens = known.isEmpty ? ["flac24bit", "flac", "320k", "128k"] : known
        var candidateTokens: [String]
        if let exactTier {
            candidateTokens = baseTokens.filter { tok in
                guard let req = queryTier(for: tok) else { return false }
                return req.qualityRank >= exactTier.qualityRank && (ceiling == nil || req.qualityRank <= ceiling!.qualityRank)
            }
            if candidateTokens.isEmpty { return [] }
        } else if let ceiling {
            let underCeiling = baseTokens.filter { tok in
                guard let req = queryTier(for: tok) else { return true }
                return req.qualityRank <= ceiling.qualityRank
            }
            candidateTokens = underCeiling.isEmpty ? [baseTokens.last!] : underCeiling
        } else {
            candidateTokens = baseTokens
        }
        var rows: [Candidate] = []
        for token in candidateTokens {
            if Task.isCancelled { break }
            let address: String
            do {
                address = try await runtime.musicURL(platform: platform, quality: token, musicInfo: info)
            } catch {
                // 脚本自报的失败（配额用尽、Key 失效…）记下来，进音质面板时能说明为什么缺档。
                let message = error.localizedDescription
                await MainActor.run { CustomSourceStore.shared.notePlaybackFailure(id: sourceID, message: message) }
                continue
            }
            await MainActor.run { CustomSourceStore.shared.clearPlaybackFailure(id: sourceID) }
            guard let url = LXScriptRuntime.url(address), url.host != nil,
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { continue }
            guard let probed = try? await audioFile(at: url, durationMS: track.durationMS),
                  let resolved = probeCandidate(url: url, token: token, track: track, sourceID: sourceID,
                                                sourceName: sourceName, platform: platform,
                                                audioResult: probed, allowUnprobedFallback: true) else { continue }
            rows.append(resolved)
            rememberStream(resolved.stream, key: streamKey(track: track, sourceID: sourceID, platform: platform, token: token))
            if onVerified != nil || onCandidate != nil, !Task.isCancelled, await lookupContext(track).1 == key {
                // 先给播放链路：命中这一行就够起播，扫描随后继续但不再切播。
                await onCandidate?(resolved)
                if let onVerified { await onVerified(resolved.menuOption) }
            }
            // 播放链路只要拿到本平台最高可用档就停，剩下的档位不再向脚本要地址。
            if firstFoundOnly { break }
            if stopAtExact, resolved.selectionTier.qualityRank == ceiling?.qualityRank { break }
        }
        return rows
    }

    /// 刚探测通过的流：面板点选时直接复用，省掉二次取链 + 二次探测（慢，且易撞配额/链接过期）。
    private static let verifiedLock = NSLock()
    private static var verifiedStreams: [String: (stream: ResolvedStream, at: Date)] = [:]
    private static let verifiedTTL: TimeInterval = 180

    static func streamKey(track: Track, sourceID: String, platform: String, token: String) -> String {
        "\(track.id)|\(sourceID)|\(platform)|\(token.lowercased())"
    }

    static func rememberStream(_ stream: ResolvedStream, key: String) {
        verifiedLock.lock()
        verifiedStreams[key] = (stream, Date())
        if verifiedStreams.count > 500 {
            let cutoff = Date().addingTimeInterval(-verifiedTTL)
            verifiedStreams = verifiedStreams.filter { $0.value.at > cutoff }
        }
        verifiedLock.unlock()
    }

    static func verifiedStream(key: String) -> ResolvedStream? {
        verifiedLock.lock()
        defer { verifiedLock.unlock() }
        guard let hit = verifiedStreams[key], Date().timeIntervalSince(hit.at) < verifiedTTL else { return nil }
        return hit.stream
    }

    static func bestAvailable(track: Track, upTo quality: AudioQuality) async -> Candidate? {
        let results = await availableQualities(track: track, ceiling: quality, firstFoundOnly: true)
        return results.max { $0.selectionTier.qualityRank < $1.selectionTier.qualityRank }
    }

    #if os(iOS)
    static func sharedAudio(track: Track, quality: AudioQuality, accountScope: String,
                            selected: ResolvedStream? = nil, createIfMissing: Bool = true,
                            allowsMetered: Bool = true) async throws -> CustomSourceAudioFiles.Clip? {
        guard !track.isCloud, track.platformSong?.kugouCloud == nil else { return nil }
        let (origin, scripts, cacheEnabled) = await MainActor.run {
            (track.platformSong?.source.rawValue ?? (QQMusicAuth.shared.trackMeta(for: track.id) == nil ? "netease" : "qq"),
             CustomSourceStore.shared.enabledSources.map { "\($0.id):\($0.importedAt.timeIntervalSinceReferenceDate)" },
             SettingsManager.shared.enableAudioCache)
        }
        guard !scripts.isEmpty else { return nil }
        let tier = quality == .higher ? AudioQuality.exhigh : quality
        let key = CustomSourceAudioFiles.Key(scope: accountScope, platform: origin, trackID: track.id, quality: tier, scripts: scripts)
        guard createIfMissing || selected != nil else {
            guard cacheEnabled else { return nil }
            return try await CustomSourceAudioFiles.shared.acquire(key, allowDiskCache: true, fetch: nil)
        }
        return try await CustomSourceAudioFiles.shared.acquire(key, replace: selected != nil, allowDiskCache: cacheEnabled) { directory in
            func requireScope() async throws {
                try Task.checkCancellation()
                let isCurrent = await MainActor.run {
                    (AccountStore.shared.offlineScope ?? AccountStore.guestScope) == accountScope &&
                    CustomSourceStore.shared.enabledSources.map { "\($0.id):\($0.importedAt.timeIntervalSinceReferenceDate)" } == scripts
                }
                guard isCurrent else { throw CancellationError() }
            }
            try await requireScope()
            let first: ResolvedStream?
            if let selected { first = selected }
            else { first = await bestAvailable(track: track, upTo: tier)?.stream }
            guard let first else { throw OfflineAudioError.unavailable }
            try await requireScope()
            do {
                return try await fetchSharedAudio(first, track: track, ceiling: tier, scope: accountScope,
                                                  directory: directory, allowsMetered: allowsMetered)
            } catch {
                if selected != nil { throw error }
                try await requireScope()
                var attempted: Set<URL> = [first.url]
                let alternatives = await scanCandidates(track: track, ceiling: tier, stopAtExact: false)
                    .sorted { $0.selectionTier.qualityRank > $1.selectionTier.qualityRank }
                for candidate in alternatives where attempted.insert(candidate.stream.url).inserted {
                    try await requireScope()
                    if let clip = try? await fetchSharedAudio(candidate.stream, track: track, ceiling: candidate.selectionTier,
                                                               scope: accountScope, directory: directory, allowsMetered: allowsMetered) { return clip }
                }
                throw error
            }
        }
    }

    private static func fetchSharedAudio(_ stream: ResolvedStream, track: Track, ceiling: AudioQuality, scope: String,
                                         directory: URL, allowsMetered: Bool) async throws -> CustomSourceAudioFiles.Clip {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.allowsCellularAccess = allowsMetered
        configuration.allowsExpensiveNetworkAccess = allowsMetered
        configuration.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: stream.url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let (temporary, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse,
              let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (4096...(600 * 1024 * 1024)).contains(size) else { throw OfflineAudioError.incomplete }
        let completeRange = http.statusCode == 206 &&
            http.value(forHTTPHeaderField: "Content-Range")?.lowercased() == "bytes 0-\(size - 1)/\(size)"
        guard http.statusCode == 200 || completeRange,
              http.expectedContentLength <= 0 || http.expectedContentLength == Int64(size) else {
            throw OfflineAudioError.incomplete
        }
        let format = stream.format ?? (stream.isFLAC ? .flac : .mp3)
        let uuid = UUID()
        let local = directory.appendingPathComponent(uuid.uuidString).appendingPathExtension(format.rawValue)
        try FileManager.default.moveItem(at: temporary, to: local)
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at: local) } }
        let storedTier = AudioQuality(rawValue: stream.quality) ?? ceiling
        let inspected = try await downloadResource(url: local, track: track, quality: storedTier, source: stream.sourcePlatform, accountScope: scope)
        guard inspected.descriptor.identity.format == format else { throw OfflineAudioError.invalidAudio }
        let identity = OfflineAudioIdentity(accountScope: scope, trackID: track.id, source: Upstream.tag,
                                             quality: storedTier.rawValue, format: format, contentMD5: Data(uuid.uuidString.utf8).md5Hex())
        let descriptor = OfflineAudioDescriptor(identity: identity, byteCount: Int64(size), duration: track.duration,
                                                preservesDeclaredQuality: true)
        try descriptor.validate()
        try OfflineAudioValidator.validate(url: local, descriptor: descriptor)
        keep = true
        return CustomSourceAudioFiles.Clip(url: local, descriptor: descriptor, script: stream.scriptName, platform: stream.sourcePlatform)
    }
    #endif

    static func downloadResource(url: URL, track: Track, quality: AudioQuality, source: String,
                                 accountScope: String) async throws -> OfflineAudioResource {
        let size: Int64
        let header: [UInt8]
        if url.isFileURL {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            header = Array(try file.read(upToCount: 42) ?? Data())
            size = Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        } else {
            guard let (file, _) = try await audioFile(at: url, durationMS: track.durationMS),
                  let count = file.byteCount, count > 0 else { throw OfflineAudioError.unavailable }
            header = Array(file.header)
            size = Int64(count)
        }
        let flac = header.starts(with: "fLaC".utf8)
        let mp4 = header.count >= 8 && header[4..<8].elementsEqual("ftyp".utf8)
        let mp3 = header.starts(with: "ID3".utf8) || (header.count >= 2 && header[0] == 0xff && header[1] & 0xe0 == 0xe0 && header[1] & 0x06 != 0)
        guard size > 0, flac || mp4 || mp3 else { throw OfflineAudioError.invalidAudio }
        let format: OfflineAudioFormat = flac ? .flac : mp4 ? .m4a : .mp3
        let served = quality
        let key = Data("saved:\(source):\(track.id):\(served.rawValue):\(Int64(size))".utf8).md5Hex()
        let identity = OfflineAudioIdentity(accountScope: accountScope, trackID: track.id, source: Upstream.tag,
                                            quality: served.rawValue, format: format, contentMD5: key)
        let descriptor = OfflineAudioDescriptor(identity: identity, byteCount: size, duration: track.duration)
        try descriptor.validate()
        return OfflineAudioResource(descriptor: descriptor, url: url)
    }

    static func resolve(track: Track, candidate: MenuOption) async -> ResolvedStream? {
        let enabled = await MainActor.run { CustomSourceStore.shared.enabledSources.contains { $0.id == candidate.sourceID } }
        guard enabled else { return nil }
        if let hit = verifiedStream(key: streamKey(track: track, sourceID: candidate.sourceID,
                                                   platform: candidate.platform, token: candidate.token)) { return hit }
        guard let (runtime, capabilities) = try? await CustomSourceStore.shared.runtime(for: candidate.sourceID),
              capabilities[candidate.platform] != nil else { return nil }
        let (origin, key) = await lookupContext(track)
        guard candidatePlatforms(for: origin, declared: capabilities).contains(candidate.platform),
              let info = try? await catalogMusicInfo(platform: candidate.platform, track: track, origin: origin, key: key),
              let address = try? await runtime.musicURL(platform: candidate.platform, quality: candidate.token, musicInfo: info) else { return nil }
        guard let url = LXScriptRuntime.url(address), url.host != nil,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let probed = try? await audioFile(at: url, durationMS: track.durationMS),
              let resolved = probeCandidate(url: url, token: candidate.token, track: track, sourceID: candidate.sourceID,
                                            sourceName: candidate.sourceName, platform: candidate.platform,
                                            audioResult: probed, allowUnprobedFallback: true) else { return nil }
        if let key {
            guard await lookupContext(track).1 == key else { return nil }
            await history.keepOptions([resolved.menuOption], for: key)
        }
        return resolved.stream
    }

    private static func probeCandidate(url: URL, token: String, track: Track, sourceID: String,
                                       sourceName: String, platform: String,
                                       audioResult: (file: Probe, bitrate: Double?)?,
                                       allowUnprobedFallback: Bool) -> Candidate? {
        let returnedTier = queryTier(for: token) ?? quality(forToken: token)
        if let (file, bitrate) = audioResult {
            guard let detected = deliveredTier(file, bitrate: bitrate, token: token) else { return nil }
            let tier = queryTier(for: token) ?? detected
            let kbps: Double? = bitrate.map { $0 / 1000.0 }
                ?? ((file.byteCount ?? 0) > 0 && track.durationMS > 10_000
                    ? Double(file.byteCount!) * 8.0 / Double(track.durationMS)
                    : nil)
            let isFlac = file.isFLAC || file.isFlacURLOrMime(url: url)
            let format: OfflineAudioFormat = isFlac ? .flac : (file.isMP4 || file.isAAC || file.isM4AHint(url: url)) ? .m4a : .mp3
            let stream = ResolvedStream(url: url, quality: tier.rawValue, scriptName: sourceName,
                                        sourcePlatform: platform, isFLAC: isFlac, format: format, bitrateKbps: kbps)
            return Candidate(sourceID: sourceID, sourceName: sourceName, platform: platform, token: token,
                             quality: tier, selectionTier: tier, stream: stream, format: format,
                             byteCount: Int64(file.byteCount ?? 0), bitrateKbps: kbps)
        }
        guard allowUnprobedFallback else { return nil }
        let ext = url.pathExtension.lowercased()
        let highTiers: Set<AudioQuality> = [.lossless, .hires, .jyeffect, .sky, .jymaster]
        let isFlac = ext == "flac" || highTiers.contains(returnedTier)
        let format: OfflineAudioFormat = isFlac ? .flac : (ext == "m4a" || ext == "mp4" || ext == "aac" ? .m4a : .mp3)
        let stream = ResolvedStream(url: url, quality: returnedTier.rawValue, scriptName: sourceName,
                                    sourcePlatform: platform, isFLAC: isFlac, format: format, bitrateKbps: nil)
        return Candidate(sourceID: sourceID, sourceName: sourceName, platform: platform, token: token,
                         quality: returnedTier, selectionTier: returnedTier, stream: stream, format: format,
                         byteCount: 0, bitrateKbps: nil)
    }

    private static func resolveSingle(track: Track, quality: AudioQuality, scriptName: String,
                                      runtime: LXScriptRuntime, capabilities: LXScriptRuntime.Capabilities) async throws -> ResolvedStream {
        let origin: MusicPlatform = await MainActor.run {
            if let src = track.platformSong?.source { return MusicPlatform(rawValue: src.rawValue) ?? .netease }
            if QQMusicAuth.shared.trackMeta(for: track.id) != nil { return .qq }
            return .netease
        }
        let platforms = candidatePlatforms(for: origin, declared: capabilities)
        guard !platforms.isEmpty else { throw ResolveError.noStream("脚本不支持可匹配的平台") }

        var firstError: Error?
        for platform in platforms {
            guard let info = try? await musicInfo(platform: platform, track: track, origin: origin) else { continue }
            for token in tokens(for: quality, declared: capabilities[platform] ?? []) {
                try Task.checkCancellation()
                do {
                    let address = try await runtime.musicURL(platform: platform, quality: token, musicInfo: info)
                    return try await verifyStream(address, durationMS: max(0, Int(track.duration * 1000)),
                                                  requestedToken: token, scriptName: scriptName, sourcePlatform: platform)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    firstError = firstError ?? error
                    if case LXScriptRuntime.RuntimeError.requestTimedOut = error { break }
                }
            }
        }
        throw firstError ?? ResolveError.noMatch
    }

    static func candidatePlatforms(for origin: MusicPlatform, declared: LXScriptRuntime.Capabilities) -> [String] {
        let own: String? = switch origin {
        case .netease: "wy"
        case .qq: "tx"
        case .kugou: "kg"
        case .bodian: "kw"
        case .qishui: declared["qs"] != nil ? "qs" : (declared["qsvip"] != nil ? "qsvip" : "qs")
        case .spotify, .appleMusic: "wy"
        }
        let order = (own.map { [$0] } ?? []) + searchablePlatforms.filter { $0 != own }
        return order.filter { declared[$0] != nil }
    }

    static func quality(forToken token: String) -> AudioQuality {
        switch token.lowercased() {
        case "128k": return .standard
        case "320k": return .exhigh
        case "flac": return .lossless
        case "flac24bit", "hires": return .hires
        case "jyeffect", "atmos", "dolby", "viper_clear": return .jyeffect
        case "sky", "atmos_plus", "atmos_2", "viper_atmos": return .sky
        case "jymaster", "master", "viper_tape": return .jymaster
        default: return .exhigh
        }
    }

    static func tierTokens(for quality: AudioQuality) -> [String] {
        switch quality {
        case .standard: return ["128k"]
        case .higher, .exhigh: return ["320k"]
        case .lossless: return ["flac"]
        case .hires: return ["flac24bit", "hires"]
        case .jyeffect: return ["jyeffect", "atmos", "viper_clear", "dolby"]
        case .sky: return ["sky", "atmos_plus", "atmos_2", "viper_atmos", "atmos", "dolby"]
        case .jymaster: return ["jymaster", "master", "viper_tape"]
        }
    }

    private static func tierLadder(for quality: AudioQuality) -> [AudioQuality] {
        switch quality {
        case .jymaster: return [.jymaster, .sky, .jyeffect, .hires, .lossless, .exhigh, .standard]
        case .sky: return [.sky, .jyeffect, .hires, .lossless, .exhigh, .standard]
        case .jyeffect: return [.jyeffect, .hires, .lossless, .exhigh, .standard]
        case .hires: return [.hires, .lossless, .exhigh, .standard]
        case .lossless: return [.lossless, .exhigh, .standard]
        case .higher, .exhigh: return [.exhigh, .standard]
        case .standard: return [.standard]
        }
    }

    static func token(for quality: AudioQuality, declared: [String]) -> String {
        tokens(for: quality, declared: declared).first ?? "320k"
    }

    static func tokens(for quality: AudioQuality, declared: [String]) -> [String] {
        let ladder = tierLadder(for: quality)
        if !declared.isEmpty {
            // 脚本声明的标记大小写不统一（`Master` / `Hires` / `JYMASTER` 都见过），
            // 而 `quality(forToken:)` 是按小写判档的。这里也按小写比对，
            // 否则母带档匹配不上、ladder 直接落到环绕声（表现为「超清母带被降为高清环绕声」）。
            // 比对用小写，回传给脚本的仍是它自己声明的原样标记。
            var canonical: [String: String] = [:]
            for token in declared where canonical[token.lowercased()] == nil {
                canonical[token.lowercased()] = token
            }
            var out: [String] = []
            var seen = Set<String>()
            for tier in ladder {
                for tok in tierTokens(for: tier) where canonical[tok] != nil && seen.insert(tok).inserted {
                    if let token = canonical[tok] { out.append(token) }
                }
            }
            if !out.isEmpty { return out }
            if let lowest = tokenOrder.first(where: { canonical[$0] != nil }), let token = canonical[lowest] {
                return [token]
            }
            return [declared[0]]
        }
        var out: [String] = []
        var seen = Set<String>()
        let defaults: [AudioQuality: [String]] = [
            .jymaster: ["jymaster", "master"],
            .sky: ["sky", "atmos_plus"],
            .jyeffect: ["jyeffect", "atmos"],
            .hires: ["flac24bit"],
            .lossless: ["flac"],
            .exhigh: ["320k"],
            .standard: ["128k"],
        ]
        for tier in ladder {
            for tok in (defaults[tier] ?? tierTokens(for: tier)) where seen.insert(tok).inserted {
                out.append(tok)
            }
        }
        return out
    }

    private static func interval(_ durationMS: Int) -> String {
        let seconds = max(0, durationMS / 1000)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private static func baseInfo(name: String, artists: String, album: String, durationMS: Int, platform: String) -> [String: Any] {
        [
            "name": name,
            "singer": artists,
            "albumName": album,
            "interval": interval(durationMS),
            "source": platform,
            "img": "",
            "albumId": "",
            "types": [] as [Any],
            "_types": [:] as [String: Any],
            "typeUrl": [:] as [String: Any],
        ]
    }

    private static func musicInfo(platform: String, track: Track, origin: MusicPlatform) async throws -> [String: Any]? {
        let durationMS = max(0, Int(track.duration * 1000))
        let queries = PlaybackTrackMatch.searchQueries(for: track)
        let fallbackQueries = !origin.hasOfficialAudioStream ? PlaybackTrackMatch.crossScriptFallbackQueries(for: track) : []
        var info = baseInfo(name: track.name, artists: track.artistNames, album: track.album.name,
                            durationMS: durationMS, platform: platform)
        switch platform {
        case "wy":
            if origin == .netease, track.id > 0 {
                info["songmid"] = String(track.id)
                return info
            }
            for (passQueries, crossScript) in [(queries, false), (fallbackQueries, true)] where !passQueries.isEmpty {
                for q in passQueries {
                    let res = try? await MusicAPI.search(q, type: .songs, limit: 10, useActivePlatform: false)
                    if let found = res?.songs?.first(where: { PlaybackTrackMatch.matches(track, $0, allowCrossScriptArtist: crossScript) }) {
                        info["songmid"] = String(found.id)
                        return info
                    }
                }
            }
            return nil
        case "tx":
            if origin == .qq, let meta = await MainActor.run(body: { QQMusicAuth.shared.trackMeta(for: track.id) }) {
                info["songmid"] = meta.mid
                info["strMediaMid"] = meta.mediaMid.isEmpty ? meta.mid : meta.mediaMid
                info["songId"] = track.id
                return info
            }
            for (passQueries, crossScript) in [(queries, false), (fallbackQueries, true)] where !passQueries.isEmpty {
                for q in passQueries {
                    let songs = await QQMusicAuth.shared.searchSongs(query: q, limit: 10)
                    if let found = songs.first(where: { PlaybackTrackMatch.matches(track, $0, allowCrossScriptArtist: crossScript) }),
                       let meta = await MainActor.run(body: { QQMusicAuth.shared.trackMeta(for: found.id) }) {
                        info["songmid"] = meta.mid
                        info["strMediaMid"] = meta.mediaMid.isEmpty ? meta.mid : meta.mediaMid
                        info["songId"] = found.id
                        return info
                    }
                }
            }
            return nil
        case "kg":
            if origin == .kugou, let hash = track.platformSong?.kugouHash, !hash.isEmpty {
                let aa = track.platformSong?.kugouAlbumAudioId ?? ""
                info["hash"] = hash.uppercased()
                info["songmid"] = aa.isEmpty ? hash.uppercased() : aa
                info["albumAudioId"] = aa
                return info
            }
            for q in queries {
                let songs = (try? await KugouMusicAPI.shared.searchSongs(keyword: q, limit: 10)) ?? []
                if let found = songs.first(where: {
                    PlaybackTrackMatch.matches(track, title: $0.name, artist: $0.artists, durationMS: $0.duration * 1000)
                }), let hash = found.kugouHash, !hash.isEmpty {
                    let aa = found.kugouAlbumAudioId ?? ""
                    info["hash"] = hash.uppercased()
                    info["songmid"] = aa.isEmpty ? hash.uppercased() : aa
                    info["albumAudioId"] = aa
                    return info
                }
            }
            return nil
        case "kw":
            if origin == .bodian, let rid = track.platformSong?.bodian?.musicID, !rid.isEmpty {
                info["songmid"] = rid
                return info
            }
            let bd = await BodianMusicAPI()
            for q in queries {
                let songs = (try? await bd.searchSongs(keyword: q, limit: 10, offset: 0).songs) ?? []
                if let rid = songs.first(where: {
                    PlaybackTrackMatch.matches(track, title: $0.name, artist: $0.artists, durationMS: $0.duration * 1_000)
                })?.bodian?.musicID, !rid.isEmpty {
                    info["songmid"] = rid
                    return info
                }
            }
            return nil
        case "qs", "qsvip":
            if origin == .qishui, let tid = track.platformSong?.qishui?.trackID, !tid.isEmpty {
                info["songmid"] = tid
                return info
            }
            for q in queries {
                let res = try? await QishuiMusicAPI.shared.search(keyword: q, playlists: false, limit: 10, offset: 0)
                if let found = res?.songs.first(where: {
                    PlaybackTrackMatch.matches(track, title: $0.name, artist: $0.artists, durationMS: $0.duration * 1000)
                }), let tid = found.qishui?.trackID, !tid.isEmpty {
                    info["songmid"] = tid
                    return info
                }
            }
            return nil
        default:
            return nil
        }
    }

    // MARK: - Probe & Latency

    private enum ProbeResult { case file(Probe), refused(Int), notAudio, unknown }

    private struct Probe {
        let header: Data
        let byteCount: Double?
        let mimeType: String
        var isMP4: Bool { header.count >= 8 && header.dropFirst(4).prefix(4).elementsEqual(Data("ftyp".utf8)) }
        var isFLAC: Bool {
            if header.count >= 4 && header.prefix(4).elementsEqual(Data("fLaC".utf8)) { return true }
            if header.range(of: Data("fLaC".utf8)) != nil { return true }
            return false
        }
        var isAAC: Bool {
            let head = Array(header.prefix(4))
            return head.count >= 2 && head[0] == 0xff && (head[1] & 0xf6) == 0xf0
        }
        var isOGG: Bool { header.count >= 4 && header.prefix(4).elementsEqual(Data("OggS".utf8)) }
        var isWAV: Bool { header.count >= 4 && header.prefix(4).elementsEqual(Data("RIFF".utf8)) }
        func isFlacURLOrMime(url: URL) -> Bool {
            isFLAC || mimeType.contains("flac") || url.pathExtension.lowercased() == "flac"
        }
        func isM4AHint(url: URL) -> Bool {
            isMP4 || isAAC || mimeType.contains("mp4") || mimeType.contains("aac") || ["m4a", "mp4", "aac"].contains(url.pathExtension.lowercased())
        }
    }

    private static func deliveredTier(_ file: Probe, bitrate: Double?, token: String) -> AudioQuality? {
        if file.isFLAC { return AudioQualityCheck.flacTier(header: file.header) ?? .lossless }
        let head = Array(file.header.prefix(3))
        let isMP3 = head.starts(with: "ID3".utf8) || (head.count >= 2 && head[0] == 0xff && head[1] & 0xe0 == 0xe0 && head[1] & 0x06 != 0)
        if isMP3 && file.mimeType.contains("flac") { return .lossless }
        guard file.isMP4 || isMP3 || file.isAAC || file.isOGG || file.isWAV else { return nil }
        return AudioQualityCheck.lossyTier(bitrate: bitrate) ?? (token.lowercased() == "320k" ? .exhigh : .standard)
    }

    private static func verifyStream(_ address: String, durationMS: Int, requestedToken: String,
                                     scriptName: String, sourcePlatform: String) async throws -> ResolvedStream {
        guard let url = LXScriptRuntime.url(address), url.host != nil else {
            throw ResolveError.noStream("返回的播放地址无效")
        }
        let requestedQuality = Self.quality(forToken: requestedToken)
        let fallbackQuality = requestedQuality.rawValue
        let highTiers: Set<AudioQuality> = [.lossless, .hires, .jyeffect, .sky, .jymaster]
        guard let (file, bitrate) = try await audioFile(at: url, durationMS: durationMS) else {
            let isFlac = url.pathExtension.lowercased() == "flac" || highTiers.contains(requestedQuality)
            return ResolvedStream(url: url, quality: fallbackQuality, scriptName: scriptName, sourcePlatform: sourcePlatform, isFLAC: isFlac)
        }
        let level = requestedQuality.rawValue
        let kbps: Double? = bitrate.map { $0 / 1000.0 }
            ?? ((file.byteCount ?? 0) > 0 && durationMS > 10_000
                ? Double(file.byteCount!) * 8.0 / Double(durationMS)
                : nil)
        let format: OfflineAudioFormat = file.isFLAC ? .flac : file.isMP4 ? .m4a : .mp3
        let flacLevels: Set<String> = ["lossless", "hires", "jyeffect", "sky", "jymaster"]
        let isFlac = file.isFLAC || (!file.isMP4 && flacLevels.contains(level))
        return ResolvedStream(url: url, quality: level, scriptName: scriptName, sourcePlatform: sourcePlatform, isFLAC: isFlac, format: format, bitrateKbps: kbps)
    }

    private static func audioFile(at url: URL, durationMS: Int) async throws -> (file: Probe, bitrate: Double?)? {
        var result = await probe(url, ranged: true)
        if case .refused = result { result = await probe(url, ranged: false) }
        else if case .notAudio = result { result = await probe(url, ranged: false) }
        else if case .unknown = result { result = await probe(url, ranged: false) }
        let file: Probe
        switch result {
        case .file(let found): file = found
        case .refused(let status): throw ResolveError.noStream("播放地址已失效（HTTP \(status)）")
        case .notAudio: throw ResolveError.noStream("返回的不是音频文件")
        case .unknown: return nil
        }
        let seconds = Double(durationMS) / 1000
        let bitrate: Double? = (file.byteCount != nil && seconds > 10) ? (file.byteCount! * 8 / seconds) : nil
        let minimum = file.isMP4 ? minimumBitrate / 2 : minimumBitrate
        if let bitrate, bitrate < minimum { throw ResolveError.noStream("仅提供试听片段") }
        if seconds >= 60 {
            let actualDuration: Double?
            if let flacSec = AudioQualityCheck.flacDuration(header: file.header) {
                actualDuration = flacSec
            } else {
                actualDuration = await AudioQualityCheck.remoteDuration(url: url, timeoutSeconds: 4)
            }
            if let actualDuration, AudioQualityCheck.isDurationMismatch(actual: actualDuration, expected: seconds) {
                throw ResolveError.noStream("媒体时长不符（疑似广告或试听片段）")
            }
        }
        return (file, bitrate)
    }

    static func measureLatency(runtime: LXScriptRuntime, capabilities: LXScriptRuntime.Capabilities) async throws -> Int {
        let platforms = (searchablePlatforms + ["kw"]).filter { capabilities[$0] != nil }
        guard !platforms.isEmpty else { throw ResolveError.noStream("脚本不支持可匹配的平台") }

        var firstError: Error?
        for platform in platforms {
            try Task.checkCancellation()
            do {
                var info = baseInfo(name: "海阔天空", artists: "Beyond", album: "海阔天空", durationMS: 326_000, platform: platform)
                switch platform {
                case "wy": info["songmid"] = "347230"
                case "kw": info["songmid"] = "5886682"
                case "tx":
                    info["songmid"] = "0003ZpE43y0mph"
                    info["strMediaMid"] = "0003ZpE43y0mph"
                    info["songId"] = 102_065_756
                case "kg":
                    let songs = (try? await KugouMusicAPI.shared.searchSongs(keyword: "海阔天空 Beyond", limit: 5)) ?? []
                    guard let hash = songs.first?.kugouHash, !hash.isEmpty else { throw ResolveError.noMatch }
                    let aa = songs.first?.kugouAlbumAudioId ?? ""
                    info["hash"] = hash.uppercased()
                    info["songmid"] = aa.isEmpty ? hash.uppercased() : aa
                    info["albumAudioId"] = aa
                default: continue
                }
                let tok = token(for: .standard, declared: capabilities[platform] ?? [])
                let clock = ContinuousClock()
                let start = clock.now
                let address = try await runtime.musicURL(platform: platform, quality: tok, musicInfo: info)
                guard let url = LXScriptRuntime.url(address), url.host != nil else {
                    throw ResolveError.noStream("返回的播放地址无效")
                }
                guard try await audioFile(at: url, durationMS: 326_000) != nil else {
                    throw ResolveError.noStream("音频服务器没有返回数据")
                }
                let elapsed = (clock.now - start).components
                return max(1, Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                firstError = firstError ?? error
                if case LXScriptRuntime.RuntimeError.requestTimedOut = error { break }
            }
        }
        throw firstError ?? ResolveError.noMatch
    }

    private static func probe(_ url: URL, ranged: Bool) async -> ProbeResult {
        var request = URLRequest(url: url, timeoutInterval: 8)
        if ranged { request.setValue("bytes=0-41", forHTTPHeaderField: "Range") }
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (bytes, response) = try? await probeSession.bytes(for: request),
              let http = response as? HTTPURLResponse else { return .unknown }
        guard (200...299).contains(http.statusCode) else {
            return (400...499).contains(http.statusCode) ? .refused(http.statusCode) : .unknown
        }
        let type = http.mimeType?.lowercased() ?? ""
        if type == "text/html" || type == "application/json" { return .notAudio }
        var header = Data()
        do {
            for try await byte in bytes {
                header.append(byte)
                if header.count == 42 { break }
            }
        } catch { return .unknown }
        let total: Double?
        if http.statusCode == 206,
           let range = http.value(forHTTPHeaderField: "Content-Range"),
           let size = range.split(separator: "/").last.flatMap({ Double($0) }) {
            total = size
        } else if http.statusCode == 200, http.expectedContentLength > 0 {
            total = Double(http.expectedContentLength)
        } else {
            total = nil
        }
        return .file(Probe(header: header, byteCount: total, mimeType: type))
    }
}
