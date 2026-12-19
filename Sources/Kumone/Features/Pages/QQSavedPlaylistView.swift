import SwiftUI

/// 「其他已登录 QQ 账号」的歌单入口：直接用完整的歌单页渲染，
/// 只把曲目来源换成该账号自己的凭证（不切换当前会话）。
///
/// 版式、操作条（播放全部 / 选择 / 下载 / 横屏双栏 / 歌单内查找）与自家 QQ 歌单页完全一致；
/// 下载按钮始终存在，走当前「播放来源」设置（官方音源或自定义音源）。
/// 因为不是当前账号的歌单，改名/换封面/删除/收藏这些写操作不出现。
struct QQSavedPlaylistView: View {
    let dissid: String
    let title: String
    let accountUin: String
    let credentials: [String: String]
    let coverURL: String?
    var accountName: String? = nil
    var dirid: Int? = nil

    var body: some View {
        detailView
    }

    private var detailView: QQPlaylistDetailView {
        var view = QQPlaylistDetailView(
            playlist: QQMusicAuth.PlaylistSummary(
                id: dissid,
                name: title,
                coverURL: coverURL ?? "",
                trackCount: 0,
                isToplist: false,
                dirid: dirid ?? 0
            ),
            credentialsOverride: credentials, accountUinOverride: accountUin,
            ownerNameOverride: accountName ?? "QQ 音乐"
        )
        view.canRemoveSavedTracks = dirid != nil
        return view
    }
}
