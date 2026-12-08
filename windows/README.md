# 灵屿 (LingYu) — Windows 版（.NET 8 WPF 原生轻量灵动岛）

本目录为 **灵屿 (LingYu)** 的 Windows 11/10 原生版本，与仓库根目录的 macOS 版本共用统一跨端局域网快传协议与 AES-256-GCM 跨机键鼠协议（[`docs/LAN_TRANSFER_PROTOCOL.md`](../docs/LAN_TRANSFER_PROTOCOL.md)）。

## 核心功能（v4.2.0）

- **灵动岛悬浮壳体**：顶部居中/靠左/靠右停靠、可选隐形微条模式、精准全屏游戏/视频自动隐藏（零 DLL 注入，100% 兼容 LOL 等反作弊）、不抢焦点（`WS_EX_NOACTIVATE`）、固定透明画布零缩放闪烁。
- **首页**：WinRT SMTC + 国产播放器（网易云音乐 / QQ 音乐 / 酷狗音乐）兜底引擎 + LRCLIB/网易云双源简体同步歌词 + 迷你中文月历。
- **视听控制台（MediaDeck）**：
  - 外接屏 DDC/CI 亮度/对比度/信号源（HDMI 1 / HDMI 2 / DP）+ SDR/HDR 通用夜间护眼三档 + 防休眠；不支持 DDC 的屏幕自动降级软调。
  - 输出设备一键切换（`IPolicyConfig`）+ 主音量/静音 + WASAPI 原生分应用 `0%–100%` 音量控制。
- **跨机键鼠 (LingYu KVM)**：
  - Mac ↔ Windows 双向局域网互控，支持双向 HMAC 鉴权 + 全链路 AES-256-GCM 加密、宿舍免打扰开关、跨机剪贴板同步（自动过滤密码管理器隐私内容）、显示器信号源自动联动与 Windows 锁屏/UAC 守护服务。
- **点选窗口一键居中**：顶栏图标或全局热键 `Alt+Shift+C` 呼出全屏高亮选窗框，单击任意窗口即居中当前屏幕工作区，`Shift + 点击` 调整为舒适尺寸并居中（零全局钩子）。
- **截录 / 翻译 / 转换 / 剪贴板 / 暂存架 / 局域网快传**：
  - 框选截屏（含 OCR、二维码识别、悬浮贴图）、全显卡硬编录屏（AMD AMF / NVIDIA NVENC / Intel QSV）与精剪导出；
  - 免费在线与自定义 AI 翻译（支持推理模型 `<think>` 剥离与无损剪贴板划词）；
  - 全能离线格式转换（图片 EXIF 自动纠偏 / PDF / Word / 音视频）；
  - 局域网免扫码直传与手机扫码快传（含会话令牌鉴权、隐私保护开关、文件夹自动打包 ZIP、传输中途取消）。

## 云端构建与打包

每次向 `main` 推送 `windows/**` 变更时，GitHub Actions（`windows-build.yml`）会自动在 `windows-latest` 上编译：
- **一键中文安装版**：`LingYu-Windows-x64-Setup.exe`（安装至 `Program Files\LingYu`，用户数据隔离保存在 `%LocalAppData%\LingYu`，内置锁屏守护服务与防火墙配置）
- **单文件绿色便携版**：`LingYu-Windows-x64-Portable.zip`（单文件压缩自包含 `.NET 8` 运行时，解压双击 `LingYu.exe` 直接运行）
