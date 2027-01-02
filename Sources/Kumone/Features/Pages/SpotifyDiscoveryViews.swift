import SwiftUI

@MainActor
final class SpotifyHomeViewModel: ObservableObject {
    static let shared = SpotifyHomeViewModel()

    @Published var data = ExtraPlatformRouter.SpotifyHomeData()
    @Published var isLoading = false
    @Published var errorMessage: String?

    private var loadedScope: String?
    private var loadedAt: Date = .distantPast

    private init() {}

    func load(scope: String, force: Bool = false) async {
        if !force, loadedScope == scope, Date().timeIntervalSince(loadedAt) < 180,
           (!data.madeForYou.isEmpty || !data.playlists.isEmpty || !data.similarSongs.isEmpty) {
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            let fetched = try await ExtraPlatformRouter.shared.spotifyHomeDiscovery(refresh: force)
            data = fetched
            loadedScope = scope
            loadedAt = Date()
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }
}

struct SpotifyHomeView: View {
    private let embedded: Bool

    init(embedded: Bool = false) {
        self.embedded = embedded
    }

    @ObservedObject private var model = SpotifyHomeViewModel.shared
    @AppStorage(HomeFeedBlock.blocksKey) private var homeFeedBlocks = ""

    private var showsMultiPlatformFeed: Bool {
        HomeFeedBlock.sanitized(homeFeedBlocks, active: .spotify).count > 1
    }

    @MainActor private func asSelf<T>(_ body: () async throws -> T) async rethrows -> T {
        try await ProviderPlatformOverride.runHome(as: embedded ? .spotify : nil, body)
    }

    private var recommendationScope: String {
        ProviderPlatformOverride.homeScope(for: .spotify)
    }

    var body: some View {
        if embedded {
            homeContent
        } else if showsMultiPlatformFeed {
            HomeFeedBlocksShelf()
        } else {
            ScrollView { homeContent }
                .navigationTitle("推荐")
        }
    }

    /// 推荐页聚焦「个性化」：快捷入口 + 为你打造分组 + 相似歌曲 + 新专辑（精选/编辑分类在探索页展示）
    private var homeContent: some View {
        LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
            ExtraFeatureShortcutsRow(
                platform: .spotify,
                showsDaily: true,
                showsFM: true
            )

            if model.isLoading && model.data.madeForYou.isEmpty && model.data.playlists.isEmpty && model.data.similarSongs.isEmpty {
                ProgressView().frame(maxWidth: .infinity, minHeight: 200)
            } else if let error = model.errorMessage, model.data.madeForYou.isEmpty && model.data.playlists.isEmpty {
                ErrorStateView(message: error) {
                    Task { await asSelf { await model.load(scope: recommendationScope, force: true) } }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            } else {
                if !model.data.madeSections.isEmpty {
                    ForEach(model.data.madeSections) { shelf in
                        ExtraPlaylistShelf(title: LocalizedStringKey(shelf.title), playlists: shelf.playlists, platform: .spotify)
                    }
                } else if !model.data.madeForYou.isEmpty {
                    ExtraPlaylistShelf(title: "为你打造", playlists: model.data.madeForYou, platform: .spotify)
                } else if !model.data.playlists.isEmpty {
                    ExtraPlaylistShelf(title: "推荐歌单", playlists: model.data.playlists, platform: .spotify)
                }
                if !model.data.similarSongs.isEmpty {
                    ExtraSongShelf(title: "和你喜欢的歌相似", tracks: model.data.similarSongs)
                }
                if !model.data.newAlbums.isEmpty {
                    ExtraAlbumShelf(title: "新专辑", albums: model.data.newAlbums)
                }
            }
            if !embedded { PlayerClearanceSpacer() }
        }
        .padding(.top, embedded ? 0 : 12)
        .task(id: recommendationScope) {
            await asSelf { await model.load(scope: recommendationScope) }
        }
    }
}

struct SpotifyExploreView: View {
    @ObservedObject private var model = SpotifyHomeViewModel.shared
    @Environment(\.openDestination) private var openDestination
    @State private var selectedCategory: String = "__all__"

    private var recommendationScope: String {
        ProviderPlatformOverride.homeScope(for: .spotify)
    }

    @MainActor private func asSpotify<T>(_ body: () async throws -> T) async rethrows -> T {
        try await ProviderPlatformOverride.runHome(as: .spotify, body)
    }

    private var exploreShelves: [ExtraPlatformRouter.SpotifyHomeShelf] {
        if !model.data.homeSections.isEmpty { return model.data.homeSections }
        if !model.data.playlists.isEmpty {
            return [ExtraPlatformRouter.SpotifyHomeShelf(id: "sp-rec", title: L("精选歌单"), playlists: model.data.playlists)]
        }
        return model.data.madeSections
    }

    private var categoryTabs: [(id: String, title: String)] {
        var tabs: [(String, String)] = [("__all__", L("全部精选"))]
        for shelf in exploreShelves {
            tabs.append((shelf.id, shelf.title))
        }
        if !model.data.newAlbums.isEmpty {
            tabs.append(("__albums__", L("新专辑")))
        }
        return tabs
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                if model.isLoading && model.data.madeForYou.isEmpty && model.data.playlists.isEmpty {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                } else if let error = model.errorMessage, model.data.madeForYou.isEmpty && model.data.playlists.isEmpty {
                    ErrorStateView(message: error) {
                        Task { await asSpotify { await model.load(scope: recommendationScope, force: true) } }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                } else {
                    if categoryTabs.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(categoryTabs, id: \.id) { tab in
                                    let active = selectedCategory == tab.id
                                    Button {
                                        selectedCategory = tab.id
                                    } label: {
                                        Text(tab.title)
                                            .font(.subheadline.weight(active ? .semibold : .regular))
                                            .foregroundStyle(active ? Theme.onAccent : .primary)
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 7)
                                            .background(active ? Theme.brandColors(.spotify).first ?? Theme.accent : Color.secondary.opacity(0.14), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, Theme.Layout.contentInset)
                        }
                    }

                    if selectedCategory == "__albums__" {
                        CardGrid {
                            ForEach(model.data.newAlbums) { album in
                                Button {
                                    openDestination(.album(album.id))
                                } label: {
                                    CoverCardBody(
                                        coverURL: URL(string: album.picUrl ?? ""),
                                        title: album.name,
                                        subtitle: album.artistName
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, Theme.Layout.contentInset)
                    } else if let chosen = exploreShelves.first(where: { $0.id == selectedCategory }) {
                        CardGrid {
                            ForEach(chosen.playlists) { playlist in
                                Button {
                                    openDestination(.recommendedPlaylist(playlist.id, .spotify))
                                } label: {
                                    CoverCardBody(
                                        coverURL: URL(string: playlist.coverURL ?? ""),
                                        title: playlist.name,
                                        playCount: playlist.playCount
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, Theme.Layout.contentInset)
                    } else {
                        ForEach(exploreShelves) { shelf in
                            ExtraPlaylistShelf(title: LocalizedStringKey(shelf.title), playlists: shelf.playlists, platform: .spotify)
                        }
                        if !model.data.newAlbums.isEmpty {
                            ExtraAlbumShelf(title: "新专辑", albums: model.data.newAlbums)
                        }
                    }
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, 12)
        }
        .navigationTitle("探索")
        .task(id: recommendationScope) {
            await asSpotify { await model.load(scope: recommendationScope) }
        }
    }
}
