# Boring Notch 跨平台局域网直传协议 (`BORING_NOTCH_PEER_V1`)

本协议由 `boring.notch` 的 **macOS 端** 与 **Windows 端** 共同遵循，兼容现有的「手机免装网页扫码快传」与「Mac ↔ Windows 灵动岛免扫码直传」。

---

## 1. 设计原则

- **零管理员权限 / 零额外依赖**：仅使用标准 UDP 局域网广播 + TCP HTTP/1.1 流式传输（256 KB 分块，大文件内存恒定）。
- **严格零闲置占用**：关闭快传/直传接收开关时，不监听任何 TCP/UDP 端口，无后台轮询。
- **自动过滤虚拟/代理网卡**：双端统一排除 `utun` / `tun` / `tap` / `wg` / `Tailscale` / `Clash` / `mihomo` / `vEthernet` / `VMware` / `VirtualBox` / `ZeroTier` / `198.18.x.x` / `169.254.x.x` 等接口，只选择真实局域网 IPv4（`192.168.x.x` / `10.x.x.x` / `172.16-31.x.x`）。
- **无损保存**：接收到的文件统一保存到各端专属目录（macOS：`~/Downloads/BoringNotch快传`，Windows：`%USERPROFILE%\Downloads\BoringNotch快传`，支持自定义），重名自动追加 `(1)`、`(2)`，绝不覆盖或删除原文件。

---

## 2. 局域网同伴自动发现（UDP `18766`）

两端在开启快传服务（或开启「允许局域网直传」）时，监听 UDP 端口 `18766`（开启 `SO_REUSEADDR` / `ReuseAddress`），并每隔 `2.5s` 向局域网广播地址（优先各真实物理网卡的子网广播地址 + `255.255.255.255`）发送 JSON 信标。

### 信标格式（UTF-8 JSON，`< 512 bytes`）

```json
{
  "magic": "BORING_NOTCH_PEER_V1",
  "type": "announce",
  "peerId": "8f2a9c40-1b2e-4f1a-9d12-1234567890ab",
  "deviceName": "M4 Mac mini",
  "platform": "macOS",
  "ip": "192.168.1.25",
  "port": 18765,
  "timestamp": 1765080000
}
```

- `type`：
  - `"announce"`：声明本机在线及其 HTTP 监听地址与端口。
  - `"probe"`：刚启动或用户打开快传/暂存架时发出，收到 `"probe"` 且自身在线的同伴立即回复一条 `"announce"`（秒级发现）。
  - `"bye"`：主动关闭快传服务时发送，同伴收到后立即从在线列表移除。
- `platform`：`"macOS"` | `"Windows"`
- **去重与过期**：忽略 `peerId == 本机 peerId` 的报文；超过 `9 秒` 未收到心跳的同伴视为离线并移除。

---

## 3. HTTP/1.1 传输接口（默认端口 `18765`，冲突自动顺延 `18765..18780`）

完全向后兼容既有手机扫码网页：

| 路由 | 方法 | 说明 |
|---|---|---|
| `/` | `GET` | 移动端自适应中文网页（扫码即用，支持传原图/大视频/文字、下载电脑文件） |
| `/api/state?rev=N` | `GET` | 返回设备名、列表版本号与条目数组（版本号一致时返回 `{"unchanged":true}` 省流） |
| `/api/upload?name=<urlEncoded>` | `POST` | 原始二进制流式上传（`Content-Length` 必填，支持 `Expect: 100-continue`）。可选请求头：<br>• `X-File-Name`: URL 编码文件名<br>• `X-Sender-Name`: URL 编码发送方设备名（如 `Windows%20PC` / `M4%20Mac%20mini`）<br>• `X-Sender-Platform`: `macOS` / `Windows` / `Mobile` |
| `/api/text` | `POST` | 发送文本或链接。Body 为 JSON `{"text":"...", "sender":"...", "platform":"..."}` 或纯 UTF-8 文本；亦支持 `X-Sender-Name` / `X-Sender-Platform` 请求头 |
| `/api/download/:id` | `GET` / `HEAD` | 256 KB 分块流式下载，支持 `Range` 断点续传与视频预览 |
| `/api/preview/:id` | `GET` / `HEAD` | 内联图片缩略预览 |
| `/api/ping` | `GET` | 轻量健康检查，返回 `{"ok":true,"deviceName":"...","platform":"...","peerId":"..."}` |

---

## 4. 接收端统一交互约定

1. 文件写入过程使用临时文件 `.bn_upload_<uuid>.part`，全部字节校验完成后原子重命名为唯一目标文件名。
2. 收到来自 Mac/Windows/手机的新文件或文字时：
   - 写入本端接收记录列表（标注来源设备名，如 `来自 Windows` / `来自 Mac` / `来自手机`）；
   - 收起态灵动岛弹出轻提示胶囊（如 `已收到来自 Windows：demo.mp4`）；
   - 快传分区顶部常驻 **📁 小文件夹按钮**，一键在 Finder / Windows 资源管理器中打开专属接收目录。
