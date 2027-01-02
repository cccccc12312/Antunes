import SwiftUI

@MainActor
final class AppleMusicHomeViewModel: ObservableObject {
    static let shared = AppleMusicHomeViewModel()

    @Published var data = ExtraPlatformRouter.AppleMusicHomeData()
    @Published var isLoading = false
    @Published var errorMessage: String?

    private var loadedScope: String?
    private var loadedAt: Date = .distantPast

    private init() {}

    func load(scope: String, force: Bool = false) async {
        if !force, loadedScope == scope, Date().timeIntervalSince(loadedAt) < 180,
           (!data.sections.isEmpty || !data.playlistSections.isEmpty || !data.playlists.isEmpty || !data.songs.isEmpty) {
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            let fetched = try await ExtraPlatformRouter.shared.appleMusicHomeDiscovery(refresh: force)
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

struct AppleMusicHomeView: View {
    private let embedded: Bool

    init(embedded: Bool = false) {
        self.embedded = embedded
    }

    @ObservedObject private var model = AppleMusicHomeViewModel.shared
    @AppStorage(HomeFeedBlock.blocksKey) private var homeFeedBlocks = ""

    private var showsMultiPlatformFeed: Bool {
        HomeFeedBlock.sanitized(homeFeedBlocks, active: .appleMusic).count > 1
    }

    @MainActor private func asSelf<T>(_ body: () async throws -> T) async rethrows -> T {
        try await ProviderPlatformOverride.runHome(as: embedded ? .appleMusic : nil, body)
    }

    private var recommendationScope: String {
        ProviderPlatformOverride.homeScope(for: .appleMusic)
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

    /// 推荐页聚焦「个性化推荐与当下热歌」：快捷入口 + 为你推荐分组 + 热门歌曲 + 热门专辑（榜单与曲风分类歌单在探索页展示）
    private var homeContent: some View {
        LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
            ExtraFeatureShortcutsRow(
                platform: .appleMusic,
                showsDaily: true,
                showsFM: true
            )

            if model.isLoading && model.data.sections.isEmpty && model.data.playlistSections.isEmpty && model.data.songs.isEmpty {
                ProgressView().frame(maxWidth: .infinity, minHeight: 200)
            } else if let error = model.errorMessage, model.data.sections.isEmpty && model.data.playlistSections.isEmpty && model.data.songs.isEmpty {
                ErrorStateView(message: error) {
                    Task { await asSelf { await model.load(scope: recommendationScope, force: true) } }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            } else {
                if !model.data.sections.isEmpty {
                    ForEach(model.data.sections) { shelf in
                        ExtraPlaylistShelf(title: LocalizedStringKey(shelf.title), playlists: shelf.playlists, platform: .appleMusic)
                    }
                    if model.data.sections.count < 2, !model.data.playlistSections.isEmpty {
                        ForEach(model.data.playlistSections.prefix(2)) { shelf in
                            ExtraPlaylistShelf(title: LocalizedStringKey(shelf.title), playlists: shelf.playlists, platform: .appleMusic)
                        }
                    }
                } else if !model.data.playlistSections.isEmpty {
                    ForEach(model.data.playlistSections.prefix(3)) { shelf in
                        ExtraPlaylistShelf(title: LocalizedStringKey(shelf.title), playlists: shelf.playlists, platform: .appleMusic)
                    }
                }
                if !model.data.songs.isEmpty {
                    ExtraSongShelf(title: "热门歌曲", tracks: model.data.songs)
                }
                if !model.data.albums.isEmpty {
                    ExtraAlbumShelf(title: "热门专辑", albums: model.data.albums)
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

struct AppleMusicExploreView: View {
    @ObservedObject private var model = AppleMusicHomeViewModel.shared
    @Environment(\.openDestination) private var openDestination
    @State private var selectedCategory: String = "__all__"

    private var recommendationScope: String {
        ProviderPlatformOverride.homeScope(for: .appleMusic)
    }

    @MainActor private func asAppleMusic<T>(_ body: () async throws -> T) async rethrows -> T {
        try await ProviderPlatformOverride.runHome(as: .appleMusic, body)
    }

    private var exploreShelves: [ExtraPlatformRouter.AppleMusicHomeShelf] {
        if !model.data.playlistSections.isEmpty { return model.data.playlistSections }
        if !model.data.playlists.isEmpty {
            return [ExtraPlatformRouter.AppleMusicHomeShelf(id: "am-top", title: L("热门歌单"), playlists: model.data.playlists)]
        }
        return model.data.sections
    }

    private var categoryTabs: [(id: String, title: String)] {
        var tabs: [(String, String)] = [("__all__", L("全部"))]
        for shelf in exploreShelves {
            tabs.append((shelf.id, shelf.title))
        }
        if !model.data.albums.isEmpty {
            tabs.append(("__albums__", L("热门专辑")))
        }
        return tabs
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                if model.isLoading && model.data.sections.isEmpty && model.data.playlistSections.isEmpty && model.data.playlists.isEmpty {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                } else if let error = model.errorMessage, model.data.sections.isEmpty && model.data.playlistSections.isEmpty && model.data.playlists.isEmpty {
                    ErrorStateView(message: error) {
                        Task { await asAppleMusic { await model.load(scope: recommendationScope, force: true) } }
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
                                            .background(active ? Theme.brandColors(.appleMusic).first ?? Theme.accent : Color.secondary.opacity(0.14), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, Theme.Layout.contentInset)
                        }
                    }

                    if selectedCategory == "__albums__" {
                        CardGrid {
                            ForEach(model.data.albums) { album in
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
                                    openDestination(.recommendedPlaylist(playlist.id, .appleMusic))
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
                            ExtraPlaylistShelf(title: LocalizedStringKey(shelf.title), playlists: shelf.playlists, platform: .appleMusic)
                        }
                        if !model.data.albums.isEmpty {
                            ExtraAlbumShelf(title: "热门专辑", albums: model.data.albums)
                        }
                    }
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, 12)
        }
        .navigationTitle("探索")
        .task(id: recommendationScope) {
            await asAppleMusic { await model.load(scope: recommendationScope) }
        }
    }
}
