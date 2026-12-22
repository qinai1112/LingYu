import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

// MARK: - 1. Long-Task CLI Wrapper Engine (zsh)

enum LongTaskZshWrapperEngine {
    static let startMarker = "# >>> LingYu Long-Task Wrapper >>>"
    static let endMarker = "# <<< LingYu Long-Task Wrapper <<<"

    private static var zshrcURL: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent(".zshrc")
    }

    static func isInstalled() -> Bool {
        guard let content = try? String(contentsOf: zshrcURL, encoding: .utf8) else { return false }
        return content.contains(startMarker) && content.contains(endMarker)
    }

    static func wrapperBlock() -> String {
        return """
        \(startMarker)
        # 灵屿长任务完成提醒包装命令（隐私安全：仅上报自定义名称、起止时间与退出码，绝不采集任何命令参数或输出）
        lyrun() {
          local _name=""
          local _force=0
          local _sound=1
          while [ $# -gt 0 ]; do
            case "$1" in
              -n|--name)
                shift; _name="$1"; shift ;;
              -f|--force)
                _force=1; shift ;;
              --no-sound)
                _sound=0; shift ;;
              --)
                shift; break ;;
              *)
                break ;;
            esac
          done
          if [ $# -eq 0 ]; then
            echo "用法: lyrun [\\"任务名称\\"] <命令...>  (选项: -n 名称 | -f 强制短任务也提醒 | --no-sound)" >&2
            return 2
          fi
          if [ -z "$_name" ] && [ $# -ge 2 ] && ! command -v "$1" >/dev/null 2>&1; then
            _name="$1"
            shift
          fi
          if [ -z "$_name" ]; then
            _name="${1:t}"
          fi

          local _cfg="$HOME/.lingyu/api.json"
          if [ ! -f "$_cfg" ]; then
            "$@"
            return $?
          fi
          local _port _tok
          _port=$(sed -n 's/.*"port"[[:space:]]*:[[:space:]]*\\([0-9]*\\).*/\\1/p' "$_cfg" | head -n 1)
          _tok=$(sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\\([^"]*\\)".*/\\1/p' "$_cfg" | head -n 1)
          if [ -z "$_port" ] || [ -z "$_tok" ]; then
            "$@"
            return $?
          fi

          local _id="longtask.$$.$RANDOM"
          local _start=$(date +%s)
          local _safe_name="${_name//\\\\/}"
          _safe_name="${_safe_name//\\"/}"
          _safe_name="${_safe_name//$'\n'/ }"
          local _term="${__CFBundleIdentifier:-}"
          if [ -z "$_term" ]; then
            case "${TERM_PROGRAM:-}" in
              Apple_Terminal) _term="com.apple.Terminal" ;;
              iTerm.app) _term="com.googlecode.iterm2" ;;
              WarpTerminal) _term="dev.warp.Warp-Stable" ;;
              vscode) _term="com.microsoft.VSCode" ;;
              *) _term="com.apple.Terminal" ;;
            esac
          fi

          local _base="http://127.0.0.1:${_port}"
          local _act_json="\\"actions\\":[{\\"label\\":\\"切回终端\\",\\"type\\":\\"focus_app\\",\\"appIdentifier\\":\\"${_term}\\"}]"
          curl -fsS --max-time 1 -X POST "${_base}/v1/activities" \
            -H "Authorization: Bearer ${_tok}" -H "Content-Type: application/json" \
            -d "{\\"id\\":\\"${_id}\\",\\"title\\":\\"${_safe_name}\\",\\"compactText\\":\\"运行中\\",\\"status\\":\\"running\\",\\"priority\\":66,\\"icon\\":\\"terminal\\",\\"accentHex\\":\\"#38BDF8\\",\\"startedAt\\":${_start},\\"ttlSeconds\\":90,${_act_json}}" \
            >/dev/null 2>&1

          (
            while sleep 30; do
              curl -fsS --max-time 1 -X POST "${_base}/v1/activities/${_id}/renew" \
                -H "Authorization: Bearer ${_tok}" -H "Content-Type: application/json" \
                -d '{"ttlSeconds":90}' >/dev/null 2>&1 || true
            done
          ) >/dev/null 2>&1 &
          local _hb_pid=$!

          local _cleaned=0
          _lyrun_stop_hb() {
            if [ "$_cleaned" -eq 0 ]; then
              _cleaned=1
              kill "$_hb_pid" >/dev/null 2>&1 || true
              wait "$_hb_pid" >/dev/null 2>&1 || true
            fi
          }
          trap '_lyrun_stop_hb' EXIT INT TERM

          "$@"
          local _rc=$?
          _lyrun_stop_hb
          trap - EXIT INT TERM

          local _end=$(date +%s)
          local _dur=$((_end - _start))
          local _m=$((_dur / 60))
          local _s=$((_dur % 60))
          local _fmt=$(printf "%02d:%02d" "$_m" "$_s")

          if [ "$_rc" -eq 0 ] && [ "$_dur" -lt 3 ] && [ "$_force" -eq 0 ]; then
            curl -fsS --max-time 1 -X DELETE "${_base}/v1/activities/${_id}" \
              -H "Authorization: Bearer ${_tok}" >/dev/null 2>&1 || true
            return 0
          fi

          local _snd="false"
          [ "$_sound" -eq 1 ] && _snd="true"
          if [ "$_rc" -eq 0 ]; then
            curl -fsS --max-time 1 -X POST "${_base}/v1/activities" \
              -H "Authorization: Bearer ${_tok}" -H "Content-Type: application/json" \
              -d "{\\"id\\":\\"${_id}\\",\\"title\\":\\"✓ ${_safe_name}\\",\\"compactText\\":\\"${_fmt}\\",\\"status\\":\\"success\\",\\"priority\\":84,\\"icon\\":\\"check\\",\\"accentHex\\":\\"#22C55E\\",\\"ttlSeconds\\":15,\\"playSound\\":${_snd},${_act_json}}" \
              >/dev/null 2>&1 || true
          else
            curl -fsS --max-time 1 -X POST "${_base}/v1/activities" \
              -H "Authorization: Bearer ${_tok}" -H "Content-Type: application/json" \
              -d "{\\"id\\":\\"${_id}\\",\\"title\\":\\"✕ ${_safe_name} (退出码 ${_rc})\\",\\"compactText\\":\\"${_fmt}\\",\\"status\\":\\"error\\",\\"priority\\":90,\\"icon\\":\\"warning\\",\\"accentHex\\":\\"#EF4444\\",\\"ttlSeconds\\":25,\\"playSound\\":${_snd},${_act_json}}" \
              >/dev/null 2>&1 || true
          fi
          return $_rc
        }
        alias lingyu-run='lyrun'
        \(endMarker)
        """
    }

    private static let editLock = NSLock()

    static func install() -> String? {
        do { try updateProfile(install: true); return nil }
        catch { return "未能更新 ~/.zshrc：\(error.localizedDescription)" }
    }

    static func uninstall() -> Bool {
        do { try updateProfile(install: false); return true }
        catch { return false }
    }

    private static func updateProfile(install: Bool) throws {
        editLock.lock()
        defer { editLock.unlock() }
        let url = zshrcURL
        let fm = FileManager.default
        let attrs: [FileAttributeKey: Any]?
        do { attrs = try fm.attributesOfItem(atPath: url.path) }
        catch CocoaError.fileReadNoSuchFile { attrs = nil }
        catch CocoaError.fileNoSuchFile { attrs = nil }
        if let attrs {
            guard attrs[.type] as? FileAttributeType == .typeRegular, fm.isWritableFile(atPath: url.path)
            else { throw CocoaError(.fileWriteNoPermission) }
        } else if !install { return }

        let data = attrs == nil ? Data() : try Data(contentsOf: url)
        let bom = Data([0xEF, 0xBB, 0xBF])
        let prefix = data.starts(with: bom) ? bom : Data()
        guard var text = String(data: data.dropFirst(prefix.count), encoding: .utf8), !text.contains("\0") else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        let insertedNewline = "# LingYu: inserted newline"
        if text.contains(startMarker) || text.contains(endMarker) {
            guard text.components(separatedBy: startMarker).count == 2,
                  text.components(separatedBy: endMarker).count == 2,
                  let start = text.range(of: startMarker),
                  let end = text.range(of: endMarker, range: start.upperBound..<text.endIndex)
            else { throw CocoaError(.fileReadCorruptFile) }
            var lower = start.lowerBound
            if text[start.upperBound...].hasPrefix("\n" + insertedNewline + "\n"),
               lower > text.startIndex, text[text.index(before: lower)] == "\n" {
                lower = text.index(before: lower)
            }
            var upper = end.upperBound
            if upper < text.endIndex, text[upper].isNewline { upper = text.index(after: upper) }
            text.removeSubrange(lower..<upper)
        }
        if install {
            var block = wrapperBlock()
            if !text.isEmpty && text.last?.isNewline != true {
                text += "\n"
                block = block.replacingOccurrences(of: startMarker, with: startMarker + "\n" + insertedNewline)
            }
            text += block + "\n"
        }
        let updated = prefix + Data(text.utf8)
        guard updated != data else { return }
        if let attrs {
            let backup = url.appendingPathExtension("lingyu-\(UUID().uuidString).bak")
            try fm.copyItem(at: url, to: backup)
            let temp = url.appendingPathExtension("lingyu-\(UUID().uuidString).tmp")
            defer { try? fm.removeItem(at: temp) }
            try updated.write(to: temp, options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: attrs[.posixPermissions] ?? 0o600], ofItemAtPath: temp.path)
            guard try Data(contentsOf: url) == data else { throw CocoaError(.fileWriteUnknown) }
            _ = try fm.replaceItemAt(url, withItemAt: temp)
        } else {
            try updated.write(to: url, options: .withoutOverwriting)
        }
    }
}
