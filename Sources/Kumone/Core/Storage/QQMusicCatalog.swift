import Foundation

/// QQ's song rows nest album data, while album search returns a flat row.
/// Keep the navigation MID separate from the picture MID.
struct QQAlbumArtwork {
    let mid: String
    let cover: String

    init(_ row: [String: Any], albumResult: Bool = false) {
        let album = albumResult ? row : (row["album"] as? [String: Any] ?? [:])
        func values(_ source: [String: Any], _ keys: [String]) -> [String] {
            keys.compactMap { (source[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0 != "0" && $0.lowercased() != "null" }
        }
        let keys = ["albumMID", "albumMid", "albummid", "album_mid"]
        let identifiers = albumResult ? values(row, keys + ["mid"]) : values(album, ["mid"] + keys) + values(row, keys)
        let pictureKeys = ["albumPMid", "albumPMID", "albumPmid", "albumpmid"]
        let pictures = values(album, ["pmid", "pMid"] + pictureKeys) + values(row, pictureKeys)
        let validID: (String) -> Bool = { $0.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        } }
        let albumID = identifiers.first(where: validID) ?? ""
        mid = albumID
        let directKeys = ["albumPic", "albumPicUrl", "albumPicURL", "album_pic", "albumpic"]
        let nestedLinks = values(album, directKeys + ["picUrl", "picurl", "cover", "coverUrl", "coverURL", "pic"])
        let links = albumResult ? nestedLinks : nestedLinks + values(row, directKeys + ["picUrl", "coverUrl", "coverURL", "cover"])
        for link in links {
            let raw = link.hasPrefix("//") ? "https:" + link : link
            guard var parts = URLComponents(string: raw),
                  let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  parts.host?.isEmpty == false, parts.user == nil, parts.password == nil else { continue }
            parts.scheme = "https"
            if let url = parts.url { cover = url.absoluteString; return }
        }
        let imageID = pictures.first(where: validID) ?? albumID
        cover = imageID.isEmpty ? "" : "https://y.gtimg.cn/music/photo_new/T002R800x800M000\(imageID).jpg"
    }
}

extension QQMusicAuth {
    struct PlaylistSummary: Identifiable, Equatable, Hashable, Codable {
        let id: String
        let name: String
        let coverURL: String
        var trackCount: Int
        var isToplist: Bool = false
        var dirid: Int = 0
    }

    struct TrackMeta: Sendable, Equatable, Codable {
        let mid: String
        let mediaMid: String
    }

    struct PlaylistDetail: Sendable {
        let tracks: [Track]
        let playCount: Int
        let description: String
    }

    struct AlbumSummary: Identifiable, Hashable, Sendable, Codable {
        let id: String
        let mid: String
        let name: String
        let artistName: String
        let coverURL: String
    }

    struct ArtistSummary: Identifiable, Hashable, Sendable, Codable {
        let id: String
        let mid: String
        let name: String
        let coverURL: String
    }

    struct AlbumDetail: Sendable {
        let album: AlbumSummary
        let description: String
        let songs: [Track]
    }

    struct ArtistDetail: Sendable {
        let artist: ArtistSummary
        let hotSongs: [Track]
        let albums: [AlbumSummary]
    }
}
