# Boring Notch — Windows 版（.NET 8 WPF 原生轻量灵动岛）

本目录为 `boring.notch` 的 Windows 11/10 原生版本，与仓库根目录的 macOS 版本共用统一跨端局域网快传协议（[`docs/LAN_TRANSFER_PROTOCOL.md`](../docs/LAN_TRANSFER_PROTOCOL.md)）。

## 已完成的一期功能

- **灵动岛悬浮壳体**：顶部居中/靠左/靠右停靠、可选 6px 隐形微条模式、全屏游戏/视频自动彻底隐藏（零 DLL 注入，100% 兼容反作弊）、不抢焦点（`WS_EX_NOACTIVATE`）、固定透明画布零缩放闪烁。
- **首页**：WinRT SMTC + 国产播放器（网易云音乐 / QQ音乐 / 酷狗音乐）窗口标题兜底引擎 + LRCLIB/网易云双源纯白同步歌词 + 迷你中文月历。
- **🎛 视听控制台（MediaDeck）**：
  - 左栏：标准 `dxva2.dll` 外接屏 DDC/CI 亮度/对比度/信号源（HDMI 1 / HDMI 2 / DP）+ SDR/HDR 通用夜间护眼三档（暖护眼/深夜暗/纯暗光）+ 防休眠；不支持 DDC 的屏幕自动降级软调。
  - 右栏：输出设备一键切换（`IPolicyConfig`）+ 主音量/静音 + **WASAPI 原生分应用 `0%–100%` 音量**（自动合并多进程应用，双击百分比复位 100%）。
- **暂存架**：拖入/拖出文件暂存，支持一键局域网免扫码直传附近 Mac / Windows 灵动岛。
- **剪贴板**：`WM_CLIPBOARDUPDATE` 零轮询监听文本与图片，支持置顶收藏、搜索、二维码弹窗、直传文字给附近设备。
- **计算**：安全表达式引擎 + 8 类单位/网速/汇率换算 + 进制换算 + 字数统计。
- **快传**：默认关闭零占用、免管理员权限异步流式 HTTP（256 KB 分块）、UDP 18766 局域网同伴自动发现（过滤 TUN/代理网卡）、**Mac ↔ Windows 免扫码直传**、手机免装扫码网页、专属收件目录（`Downloads\BoringNotch快传`）与 📁 一键打开文件夹按钮。

## 云端构建与打包

每次向 `main` 推送 `windows/**` 变更时，GitHub Actions（`windows-build.yml`）会自动在 `windows-latest` 上编译：
- **绿色便携版**：`BoringNotch-Windows-x64-Portable.zip`（内含独立 .NET 8 运行时，解压即用）
- **一键安装版**：`BoringNotch-Windows-x64-Setup.exe`（免管理员权限安装）
