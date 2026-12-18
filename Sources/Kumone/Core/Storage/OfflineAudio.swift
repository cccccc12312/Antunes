import CryptoKit
import Foundation
import UniformTypeIdentifiers

enum OfflineAudioError: Error, Equatable {
    case invalidResource, unavailable, incomplete, invalidResponse, changedResource
    case checksumMismatch, invalidAudio, busy, retained, insufficientSpace
    case database(String)
    /// 服务端只给了试听片段：会员到期、付费单曲、该曲没有更高授权。
    case needsMembership
    /// 云盘曲目（酷狗云盘等）没有可直链下载的音频。
    case cloudUnsupported
    /// 平台只提供预览（汽水部分曲目），拿不到整曲。
    case previewOnly
}

enum OfflineAudioFormat: String, Codable, CaseIterable {
    case mp3, m4a, flac

    var contentType: String {
        UTType(filenameExtension: rawValue)?.identifier ?? "public.audio"
    }

    /// Whether a transfer's Content-Type could carry audio at all. It cannot
    /// tell the formats apart: the CDN serves FLAC as `audio/mpeg` (#147). The
    /// MD5 and a full decode in `OfflineAudioValidator` prove the file; this
    /// only turns away an error page before it is hashed.
    func accepts(mimeType: String?) -> Bool {
        guard let type = mimeType?.lowercased().split(separator: ";").first?
            .trimmingCharacters(in: .whitespaces), !type.isEmpty else { return true }
        return type.hasPrefix("audio/") || type == "application/octet-stream" || type == "video/mp4"
    }
}

/// Stable identity excludes signed/expiring CDN URLs. An MD5 from the source
/// identifies the expected representation; SHA256 is used for local filenames.
struct OfflineAudioIdentity: Codable, Hashable {
    let accountScope: String
    let trackID: Int
    let source: String
    let quality: String
    let format: OfflineAudioFormat
    let contentMD5: String

    var id: String {
        let fields = [accountScope, String(trackID), source, quality, format.rawValue, contentMD5]
        let data = Data(fields.map { "\($0.utf8.count):\($0)" }.joined().utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    var scopeDirectory: String {
        SHA256.hash(data: Data(accountScope.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct OfflineAudioDescriptor: Codable, Equatable {
    let identity: OfflineAudioIdentity
    let byteCount: Int64
    let duration: TimeInterval
    /// Only populated for a real upstream checksum, never a synthetic resource identifier.
    var checksumMD5: String? = nil
    /// 自定义音源下载时保留脚本声明的返回音质标识，不被本地实测覆盖。
    var preservesDeclaredQuality: Bool? = nil

    var supportsLocalPlayback: Bool {
        identity.source == Upstream.tag || identity.source == MusicAPI.playbackSourceTag
    }

    // 文件参数能识别有损降档，但不能据此把官方 SQ 升为 Hi-Res，或把母带改成普通 FLAC。
    func localQuality(measured: String?) -> String {
        let declared = identity.quality
        guard preservesDeclaredQuality != true, let measured, let actual = AudioQuality(rawValue: measured) else { return declared }
        guard let tier = AudioQuality(rawValue: declared) else { return measured }
        if actual.qualityRank >= AudioQuality.lossless.qualityRank && tier.qualityRank >= AudioQuality.lossless.qualityRank {
            return declared
        }
        return AudioQuality.confirmedTier(measured: measured, declared: declared)
    }

    func validate() throws {
        guard !identity.accountScope.isEmpty, identity.trackID > 0,
              !identity.source.isEmpty, !identity.quality.isEmpty,
              identity.contentMD5.count == 32,
              identity.contentMD5.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              byteCount > 0, byteCount <= 2_000_000_000,
              duration.isFinite, duration > 0 else { throw OfflineAudioError.invalidResource }
    }
}

struct OfflineAudioResource {
    let descriptor: OfflineAudioDescriptor
    let url: URL
    var headers: [String: String] = [:]
    var sharedCustomFile: CustomSourceAudioFiles.Clip? = nil
}

struct OfflineAudioRecord: Codable {
    /// `partial` only appears in indexes written by earlier builds, which
    /// streamed audio into the store; it is retired on the next launch.
    enum State: String, Codable { case partial, verifying, complete, missing, deleting }
    let descriptor: OfflineAudioDescriptor
    var state: State = .verifying
    var retainedBy: Set<String> = []
    /// Orders the offline "recently played" list.
    var lastPlayed: Date?
    var verifiedModificationDate: Date?
    var measuredQuality: String? = nil
    var localQuality: String { descriptor.localQuality(measured: measuredQuality) }
    var id: String { descriptor.identity.id }
}

struct OfflinePlaybackLease {
    let token: UUID
    let descriptor: OfflineAudioDescriptor
    let url: URL
    var measuredQuality: String? = nil
    var localQuality: String { descriptor.localQuality(measured: measuredQuality) }
}
