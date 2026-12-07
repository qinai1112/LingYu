<p align="center">
  <img src="docs/lingyu-icon.png" alt="灵屿 LingYu" width="128" height="128" />
</p>

<h1 align="center">灵屿 (LingYu)</h1>

<p align="center">
  <strong>跨平台顶部灵动岛效率中心 · 集音乐歌词、显示器硬控、局域网快传与跨机键鼠共享于一体</strong>
</p>

<p align="center">
  <a href="https://github.com/qinai1112/boring.notch/releases/latest">
    <img src="https://img.shields.io/github/v/release/qinai1112/boring.notch?label=%E6%9C%80%E6%96%B0%E7%89%88%E6%9C%AC&color=22c55e&style=flat-square" alt="Latest Release" />
  </a>
  <img src="https://img.shields.io/badge/macOS-Apple%20Silicon%20(14%2B)-000000?style=flat-square&logo=apple" alt="macOS Apple Silicon" />
  <img src="https://img.shields.io/badge/Windows-10%20%2F%2011%20(x64)-0078D6?style=flat-square&logo=windows11" alt="Windows 10/11 x64" />
  <a href="LICENSE">
    <img src="https://img.shields.io/badge/License-GPL--3.0-blue?style=flat-square" alt="GPL-3.0" />
  </a>
</p>

<p align="center">
  <a href="https://github.com/qinai1112/boring.notch/releases/latest"><strong>立即下载最新版本 (Releases)</strong></a>
  ·
  <a href="#首次安装与打开必看">首次打开防拦截指南</a>
  ·
  <a href="#跨机键鼠使用说明">跨机键鼠上手说明</a>
</p>

---

## 快速下载

前往 [**Releases 最新版本页面**](https://github.com/qinai1112/boring.notch/releases/latest) 选择对应系统下载：

| 平台 | 推荐安装包 | 系统要求 | 说明 |
| :--- | :--- | :--- | :--- |
| **macOS** | `LingYu-macOS-arm64.dmg` | Apple Silicon（M1 / M2 / M3 / M4）<br>macOS 14.0 及以上 | 拖入「应用程序」文件夹即可使用 |
| **Windows（推荐）** | `LingYu-Windows-x64-Setup.exe` | Windows 10 / 11（64 位） | 自带 `.NET 8` 运行时；自动配置防火墙与锁屏键鼠服务 |
| **Windows（便携版）** | `LingYu-Windows-x64-Portable.zip` | Windows 10 / 11（64 位） | 解压即用，无需安装（不支持 Windows 锁屏界面控制） |

---

## 核心功能一览

### 1. 跨设备局域网键鼠共享（LingYu KVM）
- **Mac ↔ Windows 双向互控**：无需额外硬件 KVM 切换器，同一局域网下自动发现并配对（6 位核对码 + HMAC-SHA256 加密鉴权），一套键鼠丝滑控制两台电脑。
- **跟手低延迟**：采用 125Hz 归一化绝对坐标 + 高优先级 UDP 通道，无飞鼠、无双重指针加速；支持原生双击/三击、跨平台 `Command ↔ Ctrl` 自动映射与滚轮方向自适应。
- **单显示器智能切源联动**：开启「联动」后，点 **接管** 自动把外接显示器切换到对方画面；在任意一端点 **释放 / 归还** 或 **连按 3 次 `Esc`** 自动切回原电脑画面。单独点击信号源按钮（`HDMI 1` / `DP`）则仅切换画面，绝不误触发接管。
- **跨机文本剪贴板同步**：互控期间复制的文字自动同步到另一台电脑。
- **Windows 锁屏与游戏友好**：Windows 安装版内置系统服务，支持直接在 Windows 锁屏与 UAC 界面输入操作；日常空闲或被控时零全局钩子，不影响网游反作弊环境。

### 2. 局域网极速快传（手机 ↔ Mac ↔ Windows）
- **电脑互传自动发现**：同一局域网内打开快传后自动发现彼此，拖拽文件或输入文字即可点对点直传，接收文件默认保存在 `下载 / 灵屿快传`。
- **手机扫码免装 App**：手机微信或浏览器扫码即可与电脑双向互传文件、链接与文字，全程走本地局域网，不经云端中转、不限文件大小。

### 3. 灵动岛音乐、实时歌词与媒体台硬控
- **顶部灵动岛 & 实时歌词**：播放控制、音频频谱可视化，以及折叠态动态歌词显示（支持网易云音乐、QQ 音乐、Apple Music、Spotify 等）。
- **外接显示器 DDC/CI 硬控**：直接调节外接屏亮度、对比度、显示器自带音量、护眼色温、防休眠，以及一键切换 `HDMI 1` / `HDMI 2` / `DP` / `USB-C` 信号源。
- **音频输出快捷切换**：在媒体台一键切换扬声器、耳机等音频设备。

### 4. 轻量效率工具箱
- **文件暂存架（Shelf）**：顺手把文件拖到顶部暂存，切窗口后再拖出。
- **剪贴板历史 / 快捷翻译 / 计算器 / 图片处理**：随时呼出，用完自动收起。
- **截图与录屏（Windows 端内置 GPU 硬件录屏）**：支持区域截图、系统内录/麦克风录屏、点击波纹特效与内置视频裁剪器。

---

## 首次安装与打开必看

由于本项目为开源个人编译分发，未购买付费的 Apple 开发者公证与商业 Windows 代码签名证书，**首次打开时系统会弹出安全提醒**，按以下一步即可正常使用：

### macOS 首次打开
1. 打开 `LingYu-macOS-arm64.dmg`，将 **灵屿** 拖入 **应用程序** 文件夹。
2. 如打开时提示 **“已损坏，无法打开”** 或 **“无法验证开发者”**，打开「终端（Terminal）」粘贴运行以下一行命令后重新打开即可：
   ```bash
   xattr -cr /Applications/LingYu.app
   ```
3. 如使用 **跨机键鼠、划词翻译或快捷键调外接屏音量**，请前往：
   **系统设置 → 隐私与安全性 → 辅助功能**，添加并开启 **灵屿**。
   > 小提示：日后覆盖更新新版 macOS 应用时，如辅助功能失效，请先在列表选中「灵屿」点左下角 **`-`** 删除旧记录，再点 **`+`** 重新添加 `/Applications/LingYu.app` 并重启灵屿。

### Windows 首次打开
1. 双击 `LingYu-Windows-x64-Setup.exe`，如出现蓝色提示 **“Windows 已保护你的电脑”**，点击 **「更多信息」→「仍要运行」**。
2. 安装程序默认安装至 `%LocalAppData%\LingYu\LingYu.exe`，并自动配置局域网防火墙与锁屏服务。
3. 如使用便携版 ZIP，首次开启局域网快传或跨机键鼠时，请在 Windows 防火墙弹窗中勾选专用网络并点击 **「允许访问」**。

---

## 跨机键鼠使用说明

1. **同一局域网配对**：确保 Mac 与 Windows 连在同一个路由器下并打开「灵屿」，点击顶部或媒体台中的 **配对**，在对方屏幕确认 6 位核对码即可建立长期信任。
2. **设置显示器信号源**（仅单显示器共用场景需要）：
   - 在外接显示器的物理 OSD 菜单中开启 **DDC/CI**。
   - 在两端「设置 → 跨机键鼠」中分别选择各自的 **本机信号源** 与 **目标电脑信号源**（例如 Mac 接 `HDMI 1`、Windows 接 `DP`）。
   - 如果你是 **双显示器用户**，只需关闭「联动」开关即可实现纯键鼠无缝切换。
3. **紧急逃生快捷键**：在任意主控端 **0.9 秒内连按 3 次 `Esc`**，随时强制归还本机键鼠并切回原信号源。

---

## 仓库结构

```text
.
├── boringNotch/             # macOS 原生 SwiftUI 灵动岛主程序
├── BoringNotchXPCHelper/    # macOS XPC 助手（DDC/CI 硬控、局域网快传服务等）
├── windows/
│   ├── BoringNotchWin/      # Windows 原生 .NET 8 WPF 灵动岛主程序与锁屏 KVM 服务
│   └── installer/           # Windows 中文 Inno Setup 安装包脚本
└── .github/workflows/       # macOS arm64 与 Windows x64 云端自动构建工作流
```

---

## 致谢与开源协议

- macOS 端基于优秀开源项目 [TheBoredTeam/boring.notch](https://github.com/TheBoredTeam/boring.notch) 进行深度中文定制、双端重塑与功能扩展。
- 本项目遵循 [**GNU General Public License v3.0 (GPL-3.0)**](LICENSE) 开源协议。
