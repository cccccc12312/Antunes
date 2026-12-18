import SwiftUI

/// 聚合登录里的 Apple Music 平台页。
///
/// Apple Music 完整播放需要与开发者账号绑定的 MusicKit 权限加订阅，
/// 自签名安装拿不到，第三方也无法真正登录 Apple 账号，所以这里不做
/// 假登录表单：状态如实标注「无需登录 · 试听」，点进来直接搜索
/// Apple 目录、看热门榜单，点播约 30 秒试听（走现有播放器管线）。
struct AppleMusicView: View {
    @ObservedObject private var player = PlayerService.shared

    @State private var query = ""
    @State private var chartSongs: [ApplePreviewSource.Song] = []
    @State private var searchSongs: [ApplePreviewSource.Song]?
    @State private var isLoadingChart = false
    @State private var isSearching = false
    @State private var errorMessage: String?
    @State private var loadGeneration = 0

    private var displayedSongs: [ApplePreviewSource.Song] {
        searchSongs ?? chartSongs
    }

    private var isLoading: Bool { isLoadingChart || isSearching }

    var body: some View {
        VStack(spacing: 12) {
            header
            searchField
            listHeader
            content
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .frame(maxWidth: 560)
        #if os(macOS)
        .frame(minHeight: 480)
        #else
        .frame(minHeight: 420)
        #endif
        .task {
            await loadChart()
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "apple.logo")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Theme.appleAccent, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Apple Music")
                    .font(.headline)
                Text("无需登录 · 目录试听（约 30 秒）")
                    .font(.subheadline)
                    .foregroundStyle(Theme.appleAccent)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Apple Music，无需登录，目录试听，约 30 秒")
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("搜索 Apple 目录歌曲", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                #endif
                .onSubmit { Task { await runSearch() } }
            if !query.isEmpty || searchSongs != nil {
                Button {
                    query = ""
                    searchSongs = nil
                    errorMessage = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索，回到热门榜单")
            }
            Button("搜索") { Task { await runSearch() } }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(query.trimmingCharacters(in: .whitespaces).isEmpty
                                 ? Theme.appleAccent.opacity(0.45) : Theme.appleAccent)
                .buttonStyle(.plain)
                .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || isSearching)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Theme.appleAccent.opacity(0.25), lineWidth: 1))
    }

    private var listHeader: some View {
        HStack(spacing: 8) {
            Text(searchSongs == nil ? "热门歌曲" : "搜索结果")
                .font(.subheadline.weight(.semibold))
            Text("试听约 30 秒，完整播放需 Apple Music 订阅与 MusicKit 权限")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            if !displayedSongs.isEmpty {
                Button {
                    play(displayedSongs, startAt: displayedSongs.first)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text("播放全部")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(Theme.appleAccent)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Theme.appleAccent.opacity(0.14), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("播放全部试听")
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if isLoading && displayedSongs.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text(isSearching ? "正在搜索 Apple 目录…" : "正在加载热门歌曲…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage, displayedSongs.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 26))
                    .foregroundStyle(Theme.appleAccent)
                Text(errorMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("重试") {
                    Task {
                        if searchSongs != nil || !query.isEmpty { await runSearch() }
                        else { await loadChart() }
                    }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.appleAccent)
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 24)
        } else if displayedSongs.isEmpty {
            Text(searchSongs == nil ? "暂无热门歌曲" : "Apple 目录里没找到这首歌")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(displayedSongs) { song in
                        songRow(song, rank: searchSongs == nil
                                ? displayedSongs.firstIndex(of: song).map { $0 + 1 } : nil)
                    }
                }
                .padding(.bottom, 8)
            }
            .scrollIndicators(.hidden)
        }
    }

    private func songRow(_ song: ApplePreviewSource.Song, rank: Int?) -> some View {
        let isCurrent = player.currentTrack?.id == song.trackID
        return Button {
            play(displayedSongs, startAt: song)
        } label: {
            HStack(spacing: 10) {
                if let rank {
                    Text("\(rank)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(rank <= 3 ? Theme.appleAccent : .secondary)
                        .monospacedDigit()
                        .frame(width: 24)
                }
                CachedAsyncImage(url: song.artworkURL, animated: false)
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(isCurrent ? Theme.appleAccent : .primary)
                        .lineLimit(1)
                    Text([song.artist, song.album].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if isCurrent {
                    PlayingIndicator(animating: player.isPlaying)
                }
                Text("试听")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Theme.appleAccent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Theme.appleAccent.opacity(0.14), in: Capsule())
                if song.durationMS > 0 {
                    Text(durationText(song.durationMS))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(song.title)，\(song.artist)，Apple Music 试听约 30 秒\(isCurrent ? "，正在播放" : "")")
        .accessibilityHint("轻点播放试听")
    }

    private func durationText(_ durationMS: Int) -> String {
        let seconds = durationMS / 1000
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func play(_ songs: [ApplePreviewSource.Song], startAt song: ApplePreviewSource.Song?) {
        guard !songs.isEmpty else { return }
        let tracks = songs.map(\.track)
        let start = song.map { target in tracks.first { $0.id == target.trackID } } ?? tracks.first
        player.play(tracks: tracks, source: .none, startAt: start)
        ToastCenter.shared.show(String(localized: "Apple Music 试听，约 30 秒"))
    }

    private func loadChart() async {
        guard chartSongs.isEmpty, !isLoadingChart else { return }
        loadGeneration += 1
        let generation = loadGeneration
        isLoadingChart = true
        defer { if generation == loadGeneration { isLoadingChart = false } }
        do {
            let songs = try await ApplePreviewSource.topSongs()
            guard generation == loadGeneration else { return }
            chartSongs = songs
            if songs.isEmpty { errorMessage = "热门榜单暂时为空，请稍后再试" }
        } catch is CancellationError {
        } catch {
            guard generation == loadGeneration else { return }
            errorMessage = "热门榜单加载失败，请检查网络后重试"
        }
    }

    private func runSearch() async {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        loadGeneration += 1
        let generation = loadGeneration
        isSearching = true
        errorMessage = nil
        defer { if generation == loadGeneration { isSearching = false } }
        do {
            let songs = try await ApplePreviewSource.searchCatalog(term: term)
            guard generation == loadGeneration else { return }
            searchSongs = songs
        } catch is CancellationError {
        } catch {
            guard generation == loadGeneration else { return }
            searchSongs = []
            errorMessage = "搜索失败，请检查网络后重试"
        }
    }
}
