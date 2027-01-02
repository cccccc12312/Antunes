import Foundation

struct ArtistRef: Codable, Hashable, Identifiable {
    private(set) var qqMid: String?
    let id: Int
    let name: String

    init(id: Int, name: String) {
        self.id = id
        self.name = name
    }

    init(id: Int, name: String, qqMid: String?) {
        self.id = id
        self.name = name
        self.qqMid = qqMid
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        qqMid = try? c.decode(String.self, forKey: .qqMid)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
    }
}

struct AlbumRef: Codable, Hashable, Identifiable {
    private(set) var qqMid: String?
    let id: Int
    let name: String
    private(set) var picUrl: String?

    func fillingQQArtwork(from source: AlbumRef) -> AlbumRef {
        guard picUrl?.isEmpty != false, source.picUrl?.isEmpty == false, id > 0, id == source.id else { return self }
        if let current = qqMid, !current.isEmpty, let other = source.qqMid, !other.isEmpty, current != other { return self }
        var copy = self
        copy.picUrl = source.picUrl
        if qqMid?.isEmpty != false { copy.qqMid = source.qqMid }
        return copy
    }

    init(id: Int, name: String, picUrl: String?) {
        self.id = id
        self.name = name
        self.picUrl = picUrl
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        qqMid = try? c.decode(String.self, forKey: .qqMid)
        id = (try? c.decode(Int.self, forKey: .id)) ?? 0
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        picUrl = try? c.decode(String.self, forKey: .picUrl)
    }
}

/// A unified track model that decodes both the "v3" song shape (`ar`/`al`/`dt`)
/// and the legacy shape (`artists`/`album`/`duration`).
struct Track: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
    let platformSong: ProviderSong?
    let artists: [ArtistRef]
    private(set) var album: AlbumRef
    private(set) var preferActiveOfficial = false
    let durationMS: Int
    let alias: [String]
    let transNames: [String]
    let fee: Int
    let mvID: Int
    let trackNo: Int
    let disc: String?
    let noCopyright: Bool
    /// Cloud-disk song marker (`pc` field present).
    let isCloud: Bool
    /// Some endpoints (cloudsearch) embed the privilege in the track itself.
    let embeddedPrivilege: TrackPrivilege?

    var artistNames: String { artists.map(\.name).joined(separator: " / ") }
    var duration: TimeInterval { TimeInterval(durationMS) / 1000 }
    var subtitle: String? { transNames.first ?? alias.first }

    func preferringActiveOfficial(_ value: Bool) -> Track {
        var copy = self
        copy.preferActiveOfficial = value
        return copy
    }

    func fillingQQArtwork(from source: AlbumRef) -> Track {
        var copy = self
        copy.album = album.fillingQQArtwork(from: source)
        return copy
    }

    func preservingCover(from previous: Track) -> Track {
        guard id == previous.id, album.picUrl?.isEmpty != false,
              previous.album.id > 0, album.id == 0 || album.id == previous.album.id,
              let cover = previous.album.picUrl, !cover.isEmpty else { return self }
        var updated = self
        updated.album = album.id == 0 ? previous.album : AlbumRef(id: album.id, name: album.name, picUrl: cover)
        return updated
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, platformSong, preferActiveOfficial
        case ar, artists
        case al, album
        case dt, duration
        case alia, alias
        case tns, fee, mv, no, cd, noCopyrightRcmd, pc, privilege
    }

    /// 无平台归属的曲目：platformSong 为 nil。
    init(id: Int, name: String, artists: [ArtistRef], album: AlbumRef, durationMS: Int) {
        self.id = id
        self.name = name
        self.platformSong = nil
        self.artists = artists
        self.album = album
        self.durationMS = durationMS
        self.alias = []
        self.transNames = []
        self.fee = 0
        self.mvID = 0
        self.trackNo = 0
        self.disc = nil
        self.noCopyright = false
        self.isCloud = false
        self.embeddedPrivilege = nil
    }

    init(id: Int, song: ProviderSong, artists: [ArtistRef], album: AlbumRef) {
        self.id = id
        self.name = song.name
        self.platformSong = song
        self.artists = artists
        self.album = album
        self.durationMS = Int(song.duration * 1000)
        self.alias = []
        self.transNames = []
        self.fee = song.fee == 0 ? 0 : 1
        self.mvID = 0
        self.trackNo = 0
        self.disc = nil
        self.noCopyright = false
        self.isCloud = song.kugouCloud != nil
        self.embeddedPrivilege = nil
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        platformSong = try? c.decode(ProviderSong.self, forKey: .platformSong)
        preferActiveOfficial = (try? c.decode(Bool.self, forKey: .preferActiveOfficial)) == true
        artists = (try? c.decode([ArtistRef].self, forKey: .ar))
            ?? (try? c.decode([ArtistRef].self, forKey: .artists)) ?? []
        album = (try? c.decode(AlbumRef.self, forKey: .al))
            ?? (try? c.decode(AlbumRef.self, forKey: .album))
            ?? AlbumRef(id: 0, name: "", picUrl: nil)
        durationMS = (try? c.decode(Int.self, forKey: .dt))
            ?? (try? c.decode(Int.self, forKey: .duration)) ?? 0
        alias = (try? c.decode([String].self, forKey: .alia))
            ?? (try? c.decode([String].self, forKey: .alias)) ?? []
        transNames = (try? c.decode([String].self, forKey: .tns)) ?? []
        fee = (try? c.decode(Int.self, forKey: .fee)) ?? 0
        mvID = (try? c.decode(Int.self, forKey: .mv)) ?? 0
        trackNo = (try? c.decode(Int.self, forKey: .no)) ?? 0
        disc = try? c.decode(String.self, forKey: .cd)
        noCopyright = c.contains(.noCopyrightRcmd)
            && (try? c.decodeNil(forKey: .noCopyrightRcmd)) == false
        isCloud = c.contains(.pc) && (try? c.decodeNil(forKey: .pc)) == false
        embeddedPrivilege = try? c.decode(TrackPrivilege.self, forKey: .privilege)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(platformSong, forKey: .platformSong)
        if preferActiveOfficial { try c.encode(true, forKey: .preferActiveOfficial) }
        try c.encode(artists, forKey: .ar)
        try c.encode(album, forKey: .al)
        try c.encode(durationMS, forKey: .dt)
        try c.encode(alias, forKey: .alia)
        try c.encode(transNames, forKey: .tns)
        try c.encode(fee, forKey: .fee)
        try c.encode(mvID, forKey: .mv)
        try c.encode(trackNo, forKey: .no)
        try c.encodeIfPresent(disc, forKey: .cd)
        if isCloud { try c.encode([String: String](), forKey: .pc) }
        if noCopyright { try c.encode([String: String](), forKey: .noCopyrightRcmd) }
        try c.encodeIfPresent(embeddedPrivilege, forKey: .privilege)
    }
}

/// Playability flags per track, returned in parallel `privileges` arrays.
struct TrackPrivilege: Codable, Hashable {
    let id: Int
    let fee: Int?
    let pl: Int?
    let st: Int?
    let cs: Bool?
    let maxbr: Int?
}

enum TrackPlayability: Hashable {
    case playable
    case vipOnly
    case paidAlbum
    case noCopyright
    case delisted

    var reason: String? {
        switch self {
        case .playable: return nil
        case .vipOnly: return String(localized: "VIP 专属", bundle: AppLanguage.bundle)
        case .paidAlbum: return String(localized: "付费专辑", bundle: AppLanguage.bundle)
        case .noCopyright: return String(localized: "无版权", bundle: AppLanguage.bundle)
        case .delisted: return String(localized: "已下架", bundle: AppLanguage.bundle)
        }
    }
}

extension Track {
    /// Mirrors YesPlayMusic's `isTrackPlayable` decision chain,
    /// with the VIP check widened to cover 黑胶 SVIP (vipType 110 etc).
    func playability(privilege: TrackPrivilege?, isLoggedIn: Bool, vipType: Int) -> TrackPlayability {
        let privilege = privilege ?? embeddedPrivilege
        if let pl = privilege?.pl, pl > 0 { return .playable }
        if isLoggedIn, privilege?.cs == true { return .playable }
        let effectiveFee = privilege?.fee ?? fee
        // VIP 专属/付费专辑一律当作可播：借源可以把这首从别的已登录平台补回来，
        // 灰掉反而让用户点不动、也没机会走跨平台回退。
        if effectiveFee == 1 || effectiveFee == 4 { return .playable }
        // The catalog flag only covers one provider. Let playback exhaust configured sources.
        if noCopyright { return .playable }
        if let st = privilege?.st, st < 0, isLoggedIn { return .delisted }
        return .playable
    }
}

extension Array where Element == Track {
    @discardableResult
    mutating func replaceRecommendation(_ rejected: Track, with replacement: Track) -> Bool {
        guard let index = firstIndex(where: { $0.id == rejected.id }),
              replacement.id != rejected.id,
              !contains(where: { $0.id == replacement.id }) else { return false }
        self[index] = replacement
        return true
    }
}
