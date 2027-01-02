<div align="center">

<img src="docs/app-icon.png" width="120" alt="Antunes" />

# Antunes

聚合音乐客户端 · 一处听七家 · Android / iOS

网易云音乐 · QQ 音乐 · 酷狗音乐 · 汽水音乐 · 波点音乐 · Spotify · Apple Music

</div>

<p align="center">
  <a href="#界面预览">界面预览</a> ·
  <a href="#功能">功能</a> ·
  <a href="#下载">下载</a> ·
  <a href="#构建">构建</a> ·
  <a href="#支持-antunes">支持 Antunes</a>
</p>

## 简介

Antunes 是一个**聚合音乐客户端**：七个平台的曲库收进同一个界面，一套界面同时产出 Android 与 iOS 两端。原生接入 Spotify 与 Apple Music，支持内置网页登录、个性化推荐、探索、音乐库与歌词，并通过跨平台借源补齐播放。默认样子很轻——搜索、推荐、播放，三样就够听歌；也可以很重，重到什么程度由你在设置里一层一层决定。

一句话版本：**开箱是一只干净可靠的播放器，往里加什么、加到多深，全凭你。**

本项目基于 [missuo/kumone](https://github.com/missuo/kumone) 的 iOS 客户端改造而来，多平台聚合、Android 移植、双端界面统一与后续维护由 [Anyu](https://github.com/Anyu1014) 完成。

### 歌手页艺术字 Logo

歌手页自动加载并长期缓存透明艺术字 Logo，无图时自动回落为文字标题。以下截图每排三张，点击任意图片可查看原图。

<table>
  <tr>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/38-artist-logo-bigbang.jpg"><img src="docs/screenshots/38-artist-logo-bigbang.jpg" width="220" alt="BIGBANG 歌手页艺术字 Logo"></a><br>
      <sub>BIGBANG</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/39-artist-logo-exo.jpg"><img src="docs/screenshots/39-artist-logo-exo.jpg" width="220" alt="EXO 歌手页艺术字 Logo"></a><br>
      <sub>EXO</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/40-artist-logo-michael-jackson.jpg"><img src="docs/screenshots/40-artist-logo-michael-jackson.jpg" width="220" alt="Michael Jackson 歌手页艺术字 Logo"></a><br>
      <sub>Michael Jackson</sub>
    </td>
  </tr>
  <tr>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/41-artist-logo-kun.jpg"><img src="docs/screenshots/41-artist-logo-kun.jpg" width="220" alt="蔡徐坤歌手页艺术字 Logo"></a><br>
      <sub>蔡徐坤</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/42-artist-logo-justin-bieber.jpg"><img src="docs/screenshots/42-artist-logo-justin-bieber.jpg" width="220" alt="Justin Bieber 歌手页艺术字 Logo"></a><br>
      <sub>Justin Bieber</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/43-artist-logo-mayday.jpg"><img src="docs/screenshots/43-artist-logo-mayday.jpg" width="220" alt="五月天歌手页艺术字 Logo"></a><br>
      <sub>五月天</sub>
    </td>
  </tr>
  <tr>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/44-artist-logo-leehom.jpg"><img src="docs/screenshots/44-artist-logo-leehom.jpg" width="220" alt="王力宏歌手页艺术字 Logo"></a><br>
      <sub>王力宏</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/45-artist-logo-taylor-swift.jpg"><img src="docs/screenshots/45-artist-logo-taylor-swift.jpg" width="220" alt="Taylor Swift 歌手页艺术字 Logo"></a><br>
      <sub>Taylor Swift</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/46-artist-logo-wang-sulong.jpg"><img src="docs/screenshots/46-artist-logo-wang-sulong.jpg" width="220" alt="汪苏泷歌手页艺术字 Logo"></a><br>
      <sub>汪苏泷</sub>
    </td>
  </tr>
</table>

## 界面预览

整套界面围绕「轻量但不将就」来设计：底栏、迷你播放器与底栏歌词都能自由搭配，点击任意图片可查看原图。

### 多样底栏

<table>
  <tr>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/01-bottom-pill-with-labels.jpg"><img src="docs/screenshots/01-bottom-pill-with-labels.jpg" width="360" alt="仅板块底栏"></a><br>
      <sub>仅板块底栏</sub>
    </td>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/47-solid-bottom-bar.jpg"><img src="docs/screenshots/47-solid-bottom-bar.jpg" width="360" alt="实体底栏"></a><br>
      <sub>实体底栏</sub>
    </td>
  </tr>
  <tr>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/03-bottom-minimal-three.jpg"><img src="docs/screenshots/03-bottom-minimal-three.jpg" width="360" alt="Safari 底栏 · 极简"></a><br>
      <sub>Safari 底栏 · 极简</sub>
    </td>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/04-bottom-labeled-tabs.jpg"><img src="docs/screenshots/04-bottom-labeled-tabs.jpg" width="360" alt="Safari 底栏 · 图标文字"></a><br>
      <sub>Safari 底栏 · 图标文字</sub>
    </td>
  </tr>
  <tr>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/05-account-switcher.jpg"><img src="docs/screenshots/05-account-switcher.jpg" width="360" alt="竖式底栏 · 长按切账号"></a><br>
      <sub>竖式底栏 · 长按切账号</sub>
    </td>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/06-bottom-vertical-dock.jpg"><img src="docs/screenshots/06-bottom-vertical-dock.jpg" width="360" alt="竖式底栏 · 单点切板块"></a><br>
      <sub>竖式底栏 · 单点切板块</sub>
    </td>
  </tr>
  <tr>
    <td colspan="2" align="center" valign="top">
      <a href="docs/screenshots/35-dual-player-dock.jpg"><img src="docs/screenshots/35-dual-player-dock.jpg" width="620" alt="双播放器底栏 · 主副播放器独立控制"></a><br>
      <sub>双播放器底栏 · 主副播放器独立控制</sub>
    </td>
  </tr>
  <tr>
    <td colspan="2" align="center" valign="top">
      <a href="docs/screenshots/02-bottom-miniplayer-lyrics.jpg"><img src="docs/screenshots/02-bottom-miniplayer-lyrics.jpg" width="620" alt="歌词底栏"></a><br>
      <sub>歌词底栏</sub>
    </td>
  </tr>
</table>

### 全平台收藏歌单

<p>把所有已登录账号的收藏汇进一个歌单，按账号筛选，也能移进自己的歌单继续整理。</p>

<table>
  <tr>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/07-favorites-account-picker.jpg"><img src="docs/screenshots/07-favorites-account-picker.jpg" width="250" alt="全平台收藏歌单的账号筛选面板"></a><br>
      <sub>按账号查看收藏</sub>
    </td>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/08-favorites-all-accounts.jpg"><img src="docs/screenshots/08-favorites-all-accounts.jpg" width="250" alt="全平台收藏歌单列表页"></a><br>
      <sub>全部账号 · 统一管理</sub>
    </td>
  </tr>
</table>

### 两种播放器风格

<p>常规播放器与 Apple Music 风格播放器，封面、歌词、进度与底部功能按钮各有性格。</p>

<table>
  <tr>
    <td align="center" valign="top" width="25%">
      <a href="docs/screenshots/09-player-classic-cover.jpg"><img src="docs/screenshots/09-player-classic-cover.jpg" width="180" alt="Apple Music 风格播放器封面页"></a><br>
      <sub>Apple Music 风格 · 封面</sub>
    </td>
    <td align="center" valign="top" width="25%">
      <a href="docs/screenshots/10-player-apple-music-lyrics.jpg"><img src="docs/screenshots/10-player-apple-music-lyrics.jpg" width="180" alt="Apple Music 风格播放器歌词页"></a><br>
      <sub>Apple Music 风格 · 歌词</sub>
    </td>
    <td align="center" valign="top" width="25%">
      <a href="docs/screenshots/11-player-lyrics-font.jpg"><img src="docs/screenshots/11-player-lyrics-font.jpg" width="180" alt="常规播放器歌词页与自定义字体"></a><br>
      <sub>歌词页 · 自定义字体</sub>
    </td>
    <td align="center" valign="top" width="25%">
      <a href="docs/screenshots/12-player-cover-lyrics.jpg"><img src="docs/screenshots/12-player-cover-lyrics.jpg" width="180" alt="默认播放器封面与歌词同屏"></a><br>
      <sub>默认播放器 · 封面与歌词同屏</sub>
    </td>
  </tr>
</table>

### 播放器功能与横屏布局

<p align="center">
  <a href="docs/screenshots/14-player-landscape-controls.jpg"><img src="docs/screenshots/14-player-landscape-controls.jpg" width="660" alt="横屏双栏播放器，封面进度条和胶囊玻璃控制"></a><br>
  <sub>横屏双栏布局 · 封面进度条与胶囊玻璃控制</sub>
</p>

<table>
  <tr>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/13-lyrics-display-settings.jpg"><img src="docs/screenshots/13-lyrics-display-settings.jpg" width="230" alt="歌词显示设置面板"></a><br>
      <sub>歌词样式 · 随手可调</sub>
    </td>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/15-lyrics-source-menu.jpg"><img src="docs/screenshots/15-lyrics-source-menu.jpg" width="230" alt="更多菜单与歌词来源切换"></a><br>
      <sub>歌词来源 · 单曲指定</sub>
    </td>
  </tr>
</table>

### 推荐、精选与评论区

<table>
  <tr>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/18-recommend.jpg"><img src="docs/screenshots/18-recommend.jpg" width="210" alt="推荐页"></a><br>
      <sub>推荐</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/17-featured.jpg"><img src="docs/screenshots/17-featured.jpg" width="210" alt="精选页"></a><br>
      <sub>精选</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/16-comments-panel.jpg"><img src="docs/screenshots/16-comments-panel.jpg" width="210" alt="跨平台评论区"></a><br>
      <sub>评论区 · 跨平台串门</sub>
    </td>
  </tr>
</table>

### 高度自由化：界面自定义

<p>主页、推荐页、底栏和「我的」音乐板块都能按自己的习惯开关与排序。</p>

<table>
  <tr>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/19-home-playlist-display-settings.jpg"><img src="docs/screenshots/19-home-playlist-display-settings.jpg" width="300" alt="主页歌单展示设置"></a><br>
      <sub>主页歌单展示</sub>
    </td>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/20-my-music-sections-settings.jpg"><img src="docs/screenshots/20-my-music-sections-settings.jpg" width="300" alt="我的音乐板块自定义"></a><br>
      <sub>我的音乐板块</sub>
    </td>
  </tr>
  <tr>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/21-recommend-page-sections-settings.jpg"><img src="docs/screenshots/21-recommend-page-sections-settings.jpg" width="300" alt="推荐页板块设置"></a><br>
      <sub>推荐页板块与分组方式</sub>
    </td>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/22-bottom-bar-management-settings.jpg"><img src="docs/screenshots/22-bottom-bar-management-settings.jpg" width="300" alt="底栏管理与图标粗细设置"></a><br>
      <sub>底栏管理与图标粗细</sub>
    </td>
  </tr>
</table>

### 播放器字体、动态封面与锁屏封面

<p>歌词字体和字号随手可调；动态封面与锁屏全屏封面让播放器从点亮屏幕起就进入状态。</p>

<table>
  <tr>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/23-lyrics-style-customization.jpg"><img src="docs/screenshots/23-lyrics-style-customization.jpg" width="360" alt="歌词字体与字号自定义"></a><br>
      <sub>歌词字体 · 字号自定义</sub>
    </td>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/24-lock-screen-lyrics-cover.jpg"><img src="docs/screenshots/24-lock-screen-lyrics-cover.jpg" width="360" alt="锁屏动态歌词与迷你控制栏"></a><br>
      <sub>锁屏 · 动态歌词与控制</sub>
    </td>
  </tr>
  <tr>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/25-lock-screen-full-cover.jpg"><img src="docs/screenshots/25-lock-screen-full-cover.jpg" width="360" alt="锁屏全屏封面"></a><br>
      <sub>锁屏 · 全屏封面</sub>
    </td>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/26-player-dynamic-cover.jpg"><img src="docs/screenshots/26-player-dynamic-cover.jpg" width="360" alt="播放器动态封面"></a><br>
      <sub>播放器 · 动态封面</sub>
    </td>
  </tr>
</table>

### 歌单界面：竖屏与横屏多风格

<p>竖屏支持经典与渐变风格，横屏支持经典、流光与 Cover Flow 三种展示。</p>

<table>
  <tr>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/30-playlist-portrait-classic.jpg"><img src="docs/screenshots/30-playlist-portrait-classic.jpg" width="230" alt="竖屏歌单经典风格"></a><br>
      <sub>竖屏 · 经典</sub>
    </td>
    <td align="center" valign="top" width="50%">
      <a href="docs/screenshots/31-playlist-portrait-gradient.jpg"><img src="docs/screenshots/31-playlist-portrait-gradient.jpg" width="230" alt="竖屏歌单渐变风格"></a><br>
      <sub>竖屏 · 渐变</sub>
    </td>
  </tr>
</table>

<p align="center">
  <a href="docs/screenshots/28-playlist-landscape-classic.jpg"><img src="docs/screenshots/28-playlist-landscape-classic.jpg" width="660" alt="横屏歌单经典风格"></a><br>
  <sub>横屏 · 经典</sub>
</p>

<p align="center">
  <a href="docs/screenshots/27-playlist-landscape-flow.jpg"><img src="docs/screenshots/27-playlist-landscape-flow.jpg" width="660" alt="横屏歌单流光风格"></a><br>
  <sub>横屏 · 流光</sub>
</p>

<p align="center">
  <a href="docs/screenshots/29-playlist-landscape-cover-flow.jpg"><img src="docs/screenshots/29-playlist-landscape-cover-flow.jpg" width="660" alt="横屏歌单 Cover Flow 风格"></a><br>
  <sub>横屏 · Cover Flow</sub>
</p>

### 跨平台管理歌单

<p>歌单跨平台统一管理：任意平台的歌曲都能添加到其他平台的歌单，也能跨平台删除。</p>

<table>
  <tr>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/32-playlist-multi-select-collection.jpg"><img src="docs/screenshots/32-playlist-multi-select-collection.jpg" width="240" alt="批量选择歌曲收藏到歌单"></a><br>
      <sub>跨平台添加 · 批量收藏</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/33-playlist-cross-platform-collection.jpg"><img src="docs/screenshots/33-playlist-cross-platform-collection.jpg" width="240" alt="收藏到其他平台创建的歌单"></a><br>
      <sub>跨平台添加 · 其他平台歌单</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/34-playlist-cross-platform-management.jpg"><img src="docs/screenshots/34-playlist-cross-platform-management.jpg" width="240" alt="从其他平台歌单中移除歌曲"></a><br>
      <sub>跨平台删除</sub>
    </td>
  </tr>
</table>

### 界面风格自定义

<p>三种界面风格自由切换：自建磨砂玻璃可调透明度与背景；全界面原生满血液态玻璃可改背景，横竖屏分别设置；也可以用默认纯色。</p>

<table>
  <tr>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/35-style-custom-frosted-glass.jpg"><img src="docs/screenshots/35-style-custom-frosted-glass.jpg" width="240" alt="自建磨砂玻璃界面风格"></a><br>
      <sub>自建磨砂玻璃 · 可调透明度与背景</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/36-style-native-liquid-glass.jpg"><img src="docs/screenshots/36-style-native-liquid-glass.jpg" width="240" alt="全界面原生满血液态玻璃界面风格"></a><br>
      <sub>原生满血液态玻璃 · 背景可改，横竖屏分别设置</sub>
    </td>
    <td align="center" valign="top" width="33%">
      <a href="docs/screenshots/37-style-default-solid-color.jpg"><img src="docs/screenshots/37-style-default-solid-color.jpg" width="240" alt="默认纯色界面风格"></a><br>
      <sub>默认纯色</sub>
    </td>
  </tr>
</table>


## 功能

- **聚合音源**：七个平台的搜索、歌单、专辑、歌手与每日推荐；Spotify 与 Apple Music 支持内置网页登录并接入音乐库、喜欢、推荐、探索与歌词；「自动 / 官方 / 其他已登录平台 / 自定义音源」四种播放来源，播放页 `...` 菜单与设置页双向实时同步。
- **播放来源说明**：设置里查看各来源的播放路径与适用说明，当前来源单独标注。
- **全平台收藏**：汇总所有已登录账号的「我喜欢的音乐」，按全部账号或单独账号查看，支持搜索、播放全部、随机播放与刷新，并记住上次选中的已登录账号；可移入创建的歌单排序，或移回本地聚合。
- **收藏专辑**：酷狗音乐支持收藏专辑，收藏专辑与歌单分开管理，自建歌单与收藏歌单归属明确。
- **推荐页长按菜单**：推荐页单曲支持长按呼出操作菜单。
- **每日自动刷新**：推荐页、精选页、每日推荐支持每日 0 点与当天首次冷启动时静默自动刷新。
- **聚合搜索与平台联动**：搜索默认跨七平台并发查询，合并并去重歌曲、歌手、专辑与歌单结果，可按平台切换；精选页、搜索平台切换、热门搜索标签及聚合搜索范围均跟随「推荐页板块」的平台开关与排序。QQ 音乐未登录也可使用公开搜索，并自动补全单曲缺失的时长与专辑信息。
- **本地聚合歌单**：把任何平台的歌曲收进同一个本地歌单，支持跨平台混合、自定义封面与简介、移入已创建歌单并排序；自建歌单可长按移除单曲并保留本地下载，也可长按删除；iOS 通过 iCloud 同步。
- **双播放器底栏**：支持主副播放器独立歌单、同时播放、统一播放与暂停、独立音量调节、音量平衡及主副播放器互换；横屏宽屏下采用单排对称排列，主副播放器均分中段。
- **自定义壁纸与壁纸库**：支持分别设置竖屏浅色、竖屏深色、横屏浅色、横屏深色图片壁纸，未设置时自动沿用同方向另一主题或通用壁纸；本地壁纸库最多可保存 20 张图片，支持缩略图管理、一键应用到指定主题 / 方向壁纸及删除，Android 端支持相册多选导入。
- **车载体验**：Android Auto 支持车载浏览歌单及播放控制，新增七平台快捷切换、在线 / 收藏 / 全平台搜索与「车机设置」（三种歌词布局、延迟微调、长间奏回切歌名、断网自动重连）；iOS 提供 CarPlay 独立开关，授权版本可开启车载功能；双端车机播放页支持左封面控制、右侧滚动歌词的双栏布局。
- **DLNA 音频投送（双端）**：播放页操作列表提供 DLNA 入口，可自动搜索同一 Wi-Fi 下的 DLNA 音箱或手动输入 IP 添加；投送时手机静音续播，歌词与进度保持同步，再次点击已连接音箱即可切回本机。
- **听歌时长上报（双端）**：支持网易云音乐、QQ 音乐、汽水音乐与酷狗音乐自动上报，各平台可独立开关；设置页同步显示今日上报时长与最近上报时间，并提示 Spotify / Apple Music 暂不支持官方上报。
- **五种底栏风格（Android）**：新增 Safari 底栏与竖式底栏，支持五种底栏风格自由切换；竖式底栏切换板块后保持展开。
- **跨平台收藏与加歌单**：对任意来源的歌曲可收藏到其他平台或加入其他平台的歌单，匹配到多首候选时手动选择。
- **设置页与设置搜索**：功能按分类清晰排列，搜索可直接跳转并定位对应选项；「底栏和播放控制条」「推荐页板块」「我的音乐板块」「右上角功能管理」提供非壁纸状态下的实时模拟预览，调整开关、样式与顺序即刻可见，并同步反映进度条美化、切歌按钮与控制条歌词设置。
- **多语言**：设置 → 通用新增「语言」，支持跟随系统、简体中文与 English。
- **配置导入与导出**：账号管理新增「配置」，可导出当前账号原生设置为 JSON；导入后作为所有账号的默认配置。
- **Apple Music 风格播放器**：设置中开启（默认关闭），歌词页控制区自动收起、顶部按钮与 Coda 对齐；iOS 底部按钮采用原生液态玻璃并适配背景明暗；底部可切换随机 / 列表循环 / 单曲循环，点击封面切到歌词；iOS 歌词使用系统字体，支持逐行跟随、滑动浏览和拖动定位。另提供「允许与其他应用同时播放」开关。
- **播放器底部按钮**：默认播放器可从 10 项常用功能中选择 2–5 项并排序；Apple Music 风格播放器保持原生布局。
- **自定义音源（LX Music 2.0）**：双端支持从本地文件或下载链接导入脚本（兼容 UTF-8 / UTF-16 / GB18030 与常见脚本头格式），内置延迟检测、单条启用 / 排序 / 删除与多平台完整音质解析播放；下载时保留脚本声明的音质档位。
- **自动混音**：一首歌快结束时把下一首接进来，提前 20 秒预缓冲，拖动进度条同样生效；智能混音按节拍对齐、固定淡化按秒数淡出淡入，淡化曲线可选等功率 / 平滑 / 线性；下一首没有可用音源时自动试下下首，单曲循环与定时结束不混音。
- **背景流光**：播放页的封面底部流动，速度跟随整体能量，频谱推动局部起伏；「歌词显示 / 背景流光 / 播放时收起操作栏」统一收在播放器侧边「美化」二级菜单中，Android 端与 iOS 端同款观感。
- **私人漫游与每日推荐**：七个平台各自可开漫游电台，锁屏后连续播放；QQ 音乐采用官方个性化雷达漫游与猜你喜欢电台，酷狗补齐官方私人漫游接口，Apple Music 优先从个性化推荐歌单与资料库抽曲；每日推荐与漫游共用一个入口，未形成口味时回落该平台公开榜单，缓存按账号隔离；每日推荐支持下拉刷新，强制获取最新内容。
- **多账号**：网易云、QQ 音乐与其余平台可各自登录并保存多份凭证，切换账号时曲库、收藏与播放进度一起切换。
- **音质**：七档可选（标准 → 超清母带），Wi‑Fi 与移动数据分别设档、切网自动切换；播放页实时显示当前来源与实际在播档位（在线显示实际音质，借源 / 自定义音源显示来源名称 + 实际音质，本地下载显示本地 + 实际音质）；进度条下方音质菜单按实际播放来源动态呈现，切源 / 切档立即刷新；下载可单独设档位。
- **无损播放**：FLAC 走本地整曲缓存 + 按帧解码，跨过系统播放器对 FLAC 的 seek 误差；下载与离线播放同一套文件；iOS 端无损 / Hi-Res 播放现已支持全部音效预设与 10 段自定义均衡器。
- **歌词**：逐字擦亮，播放页与横屏漫游共用渲染；来源支持网易云、QQ、酷狗、汽水、Spotify 与 Apple Music；「歌词显示」内可开启「歌词对应时间」（默认关闭）；支持翻译与罗马音、字体导入、单曲手动指定来源、自定义配色与流光字体（含一键恢复默认），横屏左封面右歌词、当前行贴竖直中线；歌词 / 封面视图状态重启后保持。
- **动态封面**：设置里开启（默认关闭），按歌名、歌手与专辑匹配 Apple Music 网页视频，播放页大封面动态播放；iOS 锁屏与控制中心在系统支持时同步显示，Android 播放页视频播放；「减弱动态效果」时停用。
- **歌手与专辑统一入口**：双端两套播放器的歌手与专辑合并为整体点击区，展开分段列表（上方按顺序列出「前往歌手」，下方「专辑」）；各平台结果都落到对应平台详情页。
- **列表与批量**：任意列表进入多选后可一次下载、收藏、加入歌单或新建歌单；网易云「我喜欢的音乐」内可在「选择」左侧开启心动模式。
- **横屏**：列表与详情左右分区、各自滚动；顶部是自建的渐进模糊，不遮挡内容；横屏播放器选中高亮为同心圆，歌词侧胶囊随布局移到对应半屏，胶囊带液态玻璃按压反馈，顶部下拉退出热区覆盖两栏歌词高度，下拉退出时顶部平滑呈现与屏幕贴合的圆角过渡。
- **玻璃质感与壁纸**：磨砂 / 高透 / 清透 / 关闭四档；底栏展开收缩、切换板块都是可抢占的独立动画，Android 全局弹层与设置 / 存储页统一跟随磨砂玻璃背景，iOS 支持液态玻璃与可调强度的 Anyu 自建玻璃，并统一应用到单曲操作菜单、评论区、待播清单及播放器右上角菜单，自建玻璃弹窗不显示黑色全屏遮罩；iOS 26 深浅色主题与自建玻璃配色保持同步，底栏及播放器按钮在各主题下配色一致；「全局玻璃以及壁纸」可设置玻璃与专属壁纸（分主题、分方向设置，可只作用于「我的」页或铺到全部板块页）；开启全局玻璃或壁纸时默认开启「壁纸作用于其他板块」，推荐页默认开启已登录平台，新增账号时自动开启对应平台，以上开关均可手动关闭。
- **存储管理**：歌曲缓存包含在线播放缓存、自定义音源音频与索引；应用占用可展开看明细；清除歌曲缓存前确认，正在使用的音频会保留，不波及已下载歌曲、歌词与账号。
- **离线与音效**：下载（可排序、按大小 / 时间，标注实际档位）、边播缓存、完整性校验、本地歌词、睡眠定时、音效。
- **其它**：私信与评论（评论区可跨平台查看）、听歌排行（周 / 全部，本地与平台记录合并，汽水 / 波点也可用）、分平台热搜、网页登录与短信登录（QQ / 酷狗 / 汽水，含平台安全验证）、自建歌单、系统播放器歌词同步；「关于」页提供「联系我 · QQ」跳转入口。
- **更新**：双端应用内检查更新与下载安装包，安装包强制 SHA-256 校验，发布流程支持自动生成 `update.json` 清单。
- **界面**：全局字体大小 85%–135% 等比例缩放（不影响歌词）；平台主题色可关闭，回到统一黑白主色；播放页长标题横向滚动显示；「我的」页入口按平台可用功能显示，喜欢歌曲显示数量，搜索入口常驻。

## 下载

安装包见 [Releases](https://github.com/Anyu1014/Antunes/releases/latest)，附件里同时提供两端：

| 平台 | 文件 | 要求 |
| --- | --- | --- |
| Android | `Antunes-<版本>.apk` | Android 9（API 28）及以上 |
| iOS | `Antunes-<版本>.ipa` | iOS 16 及以上，需自签名安装 |

### 双端应用内更新

Android 和 iOS 启动时查询本仓库最新正式 Release。仅发现更高版本且有对应安装包时弹窗。选择「忽略此版本」只影响自动提醒，仍可从「关于 → 检查更新」手动查看。自动检查失败时不弹窗。

- 发布标签使用数字版本（如 `4.9` 或 `v4.9`），与两端显示版本保持一致。Android 同时递增 versionCode 并复用原签名。只提高构建号不会触发提醒。
- 将 `Antunes-4.9.apk` 和 `Antunes-4.9.ipa` 作为 Release 附件上传，在正文填写更新说明。仅提交分支、标签或 dist 文件不会触发客户端提示。
- 将 `.github/workflows/mobile-update.yml` 放到默认分支并启用 Actions。正式发布或编辑 Release 时，工作流读取最新正式版并附加 `update.json`，供 API 不可用时读取。若附件在发布后补传，或用其他工作流的 GITHUB_TOKEN 发布，请手动运行 Mobile update manifest 刷新清单。清单未生成时仍可通过 GitHub API 检查。
- Android 由系统安装器确认覆盖安装。iOS 可下载 IPA 后分享给签名工具，也可直接将远程链接交给 TrollStore。应用内下载会核对文件长度及可用的 SHA-256 摘要，交给 TrollStore 的链接由它自行下载。
- iOS 侧载使用同一个 IPA。普通证书重签时，请让签名工具按描述文件匹配权限，保留未授权的 CarPlay 权限可能导致安装失败。TrollStore 安装后也以系统实际授予的权限为准。可在「设置 → 播放器 → CarPlay」查看状态。

## 本分支：5.9

Antunes 5.9 发布分支，也是仓库默认分支。分支里放两样东西：

- **源码**：`Sources/`（iOS 与共享逻辑，Swift）、`android/`（Android 壳与同一份 `app.js` / `app.css` 界面）、`ios/`（Xcode 工程与配置）、`Scripts/package.sh`（一条命令出双端安装包）。按本文件「构建」一节即可重新出包。
- **安装包**：`dist/Antunes-5.9.ipa`（iOS，构建号 76）、`dist/Antunes-5.9.apk`（Android，versionCode 60），与 Release 附件一致。

本版本原生接入 Spotify 与 Apple Music，支持双端内置网页登录、音乐库、喜欢、歌单、专辑、歌手、搜索、推荐与探索、每日推荐、私人漫游及歌词；新增 Spotify / Apple Music 歌词来源、通用语言切换、配置 JSON 导入导出、Android Auto 七平台切换与「车机设置」。同时升级跨平台借源两轮匹配与私人漫游推荐，优化推荐 / 探索页区分、iOS 锁屏封面过渡、登录页布局与听歌时长提示，并修复播放借源、跨平台探索页、Apple Music 风格歌词字体与 Android 私人漫游崩溃等问题。完整的新增、优化与修复说明见 [Release 5.9](https://github.com/Anyu1014/Antunes/releases/tag/5.9)。

## 本分支：4.5

Antunes 4.5 发布分支，也是仓库默认分支。分支里放两样东西：

- **源码**：`Sources/`（iOS 与共享逻辑，Swift）、`android/`（Android 壳与同一份 `app.js` / `app.css` 界面）、`ios/`（Xcode 工程与配置）、`Scripts/package.sh`（一条命令出双端安装包）。按本文件「构建」一节即可重新出包。
- **安装包**：`dist/Antunes-4.5.ipa`（iOS，构建号 62）、`dist/Antunes-4.5.apk`（Android，versionCode 45），与 Release 附件一致。

4.5 更新内容：

### 一、新增功能

1. **双播放器底栏**：支持独立歌单与同时播放，可统一播放或暂停，并支持独立音量调节、音量平衡及主副播放器互换。
2. **视频壁纸**：支持原画质导入、静音循环播放，横屏与竖屏可分别设置。
3. **Android Auto**：支持在车载端浏览歌单及播放控制。
4. **五种底栏风格（Android）**：新增 Safari 底栏与竖式底栏，支持五种底栏风格自由切换。
5. **本地聚合长按删除**：支持长按删除自建歌单。
6. **CarPlay 独立开关（iOS）**：新增 CarPlay 独立开关，授权版本可开启车载功能。

### 二、优化与修复

7. **滚动流畅度**：优化全局滚动体验，减少页面切换卡顿、掉帧及动画丢失。
8. **页面加载与滚动性能**：优化设置页、搜索页及长歌单的加载与滚动性能。
9. **横屏歌词布局**：横屏播放器歌词固定居左并上下铺满，竖屏歌词设置保持独立、不受影响。
10. **横屏下拉退出**：恢复横屏播放器顶部下拉退出功能。
11. **横屏按钮配色**：横屏播放器右上角按钮的选中背景及图标颜色随封面自适应。
12. **竖式底栏交互**：切换板块后保持展开状态。
13. **锁屏全屏封面（iOS）**：优化缓存与切歌过渡，减少空白占位。
14. **锁屏播放器兼容性（Android）**：改善部分设备进度条及播放控制按钮缺失的问题。
15. **自建玻璃播放器配色（iOS）**：修正播放器底部控件的深浅配色。
16. **评论区闪烁修复（iOS）**：修复自建玻璃模式下长按评论出现闪烁的问题。

完整更新内容见 [Release 4.5](https://github.com/Anyu1014/Antunes/releases/tag/4.5)；上一个发布分支是 `4.4`。

## 构建

依赖：Xcode 26+、JDK 21、Android SDK 36、Node 22+。

```sh
# iOS
./Scripts/package.sh ios

# Android
./Scripts/package.sh android

# 双端
./Scripts/package.sh all
```

产物落在 `build/latest/`，历史版本自动归档到 `build/history/`，同时复制一份到 `dist/` 供发布使用。

## 致谢

### 上游项目（本项目由此而来）

- **[missuo](https://github.com/missuo)** —— [kumone](https://github.com/missuo/kumone) 作者。Antunes 的 iOS 端、界面设计与绝大部分业务逻辑直接来自他的工作；没有 kumone 就没有 Antunes。
- **kumone 的贡献者与 MOE AI LLC** —— 上游协议实现、歌词与播放内核。

### 参考实现（备用源码）

- **[youshen2](https://github.com/youshen2)** —— [MeloX](https://github.com/youshen2/MeloX) 作者。以下部分改编自 MeloX：
  - **无损播放**：用 `AVAudioEngine` + `AVAudioPlayerNode.scheduleSegment(startingFrame:)` 按帧定位，绕开系统播放器对 FLAC 的 seek 误差；
  - **音质体系**：档位定义、按歌曲可用性逐档回退、以及「实际在播档位」与「设置档位」分开呈现；
  - **首页推荐**：板块槽位的划分方式，以及服务端不下发某些板块时的本地兜底策略；
  - **自动混音**：过渡规划、节拍与响度分析、变速对齐与淡化曲线的思路，本项目的 `MeloMix` 在此基础上重写为双轨调度；
  - **播放页背景流光**：封面分层、羽化边缘与跨封面淡入的视觉方案，本项目以原生 Metal 与 WebGL 各实现一份。
  MeloX 以 GPL-3.0 发布，相关实现的使用以其许可证为前提，详见 [ThirdPartyNotices/MeloX.md](ThirdPartyNotices/MeloX.md) 与 [MeloX-AutoMix-LICENSE](ThirdPartyNotices/MeloX-AutoMix-LICENSE)。
- **[Mojtaba Heydari](https://github.com/mjhydri)** —— BeatNet 拍点与速度追踪模型作者。自动混音的节拍分析使用其 Core ML 模型，原模型以 CC BY 4.0 发布，详见 [BeatNet-NOTICE.md](Sources/Kumone/Resources/BeatNet/BeatNet-NOTICE.md)。
- **[Wow-CaiCai](https://github.com/Wow-CaiCai)** —— [Coda](https://github.com/Wow-CaiCai/Coda) 作者。本项目「一处听五家」与自定义音源能力参考了 Coda：
  - **多平台聚合**：网易云音乐 / QQ 音乐 / 酷狗音乐 / 汽水音乐 / 波点音乐 收在同一个入口，多账号登录与切换；
  - **自定义音源**：参考 Coda 的 LX Music 2.0 宿主页沙箱运行时、脚本管理 / 延迟检测与多平台音源解析链路，并在后续版本中持续扩展高档位解析与跨端支持；
  - **界面组织**：首页、精选、搜索、歌单、正在播放与歌词在同一套 SwiftUI 结构下跨 Mac / iPhone / iPad 的排布方式。
  - **歌词滚动**：Apple Music 风格播放器的歌词滚动交互参考 Coda 适配，详见 [ThirdPartyNotices/Coda-LICENSE](ThirdPartyNotices/Coda-LICENSE)。
  Coda 以 AGPL-3.0-or-later 发布，相关实现的使用以其许可证为前提。
- **[lyswhut](https://github.com/lyswhut)** —— [LX Music（洛雪音乐）](https://github.com/lyswhut/lx-music-desktop) 作者。自定义音源脚本的 `lx` 宿主接口与事件协议遵循 LX Music 2.0 规范。
- **node-qrcode**（Ryan Day、Soldair、Enrico La Monica）—— 二维码渲染，MIT License。

## 许可证

沿用上游协议，本项目以 **LGPL-3.0-only** 发布，详见 [LICENSE](LICENSE) 与 [COPYING](COPYING)。
本项目与各音乐平台官方无关，仅为个人学习与自用。

## 支持 Antunes

Antunes 开源免费。如果它对你有帮助，欢迎自愿捐赠，支持后续开发。

<div align="center">

<table>
<tr>
<td align="center" valign="top"><img src="docs/wechat-pay.svg" width="220" alt="微信收款码" /><br /><b>微信</b></td>
<td align="center" valign="top"><img src="docs/alipay.svg" width="220" alt="支付宝收款码" /><br /><b>支付宝</b></td>
</tr>
</table>

</div>
