import Foundation
import Testing
@testable import KumoneCore

@Suite("KuGou official playback response")
struct KugouPlaybackParityTests {
    private let full = "https://cdn.example/full"
    private let backup = "https://cdn.example/backup"

    @Test func savedAlbumsUseTheMusicLibraryIDInsteadOfTheAccountListID() {
        let album: [String: Any] = ["listid": 73, "source": 2, "musiclib_id": "2048", "name": "Album"]
        #expect(KugouMusicAPI.savedAlbumID(album) == "2048")
        #expect(KugouMusicAPI.mapPlaylist(album, accountUserID: "42") == nil)
        #expect(KugouMusicAPI.savedAlbumID(["musiclib_id": 2048]) == "2048")
        #expect(KugouMusicAPI.savedAlbumID(["source": 2, "listid": 73]) == nil)
        let list: [String: Any] = ["listid": 73, "source": 1, "musiclib_id": 0, "name": "Playlist"]
        #expect(KugouMusicAPI.mapPlaylist(list, accountUserID: "42")?.isOwned == true)
        #expect(KugouMusicAPI.savedAlbumID(list) == nil)
    }

    @Test func signedInResponsePrefersTheRootURLAndAllowsNestedFallback() {
        let response: [String: Any] = ["status": "1", "error_code": 0, "url": [full], "data": ["play_url": backup]]
        #expect(KugouMusicAPI.isAuthorizedPlayback(response))
        #expect(KugouMusicAPI.playbackURL(in: response) == full)
        #expect(KugouMusicAPI.playbackURL(in: ["status": 1, "data": ["url": [backup]]]) == backup)
    }

    @Test func aURLIsNotPermissionAndTrialFlagsSurviveMixedResponseShapes() {
        #expect(!KugouMusicAPI.isAuthorizedPlayback(["status": 1, "error_code": 20018, "url": [full]]))
        #expect(!KugouMusicAPI.isAuthorizedPlayback(["url": [full]]))
        #expect(KugouMusicAPI.isPreviewPlayback(["is_free_part": 1, "data": ["is_free_part": 0]]))
        #expect(KugouMusicAPI.isPreviewPlayback(["data": ["freeTrialInfo": ["end": 30]]]))
        #expect(!KugouMusicAPI.isPreviewPlayback(["freeTrialInfo": NSNull(), "data": ["is_free_part": 0]]))
    }

    @Test func formDecodingPreservesTheSignedQueryValue() throws {
        let url = try #require(KugouMusicAPI.requestURL(baseURL: "https://gateway.example",
                                                       path: "/v5/url", params: ["token": "fixture+a/b="]))
        let encoded = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        #expect(encoded.replacingOccurrences(of: "+", with: " ").removingPercentEncoding == "token=fixture+a/b=")
    }
}
