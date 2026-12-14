#!/usr/bin/env python3
"""Run from the repository root with Python 3 and the macOS Swift toolchain.

Use production code sections so no application launch, login, signing or
external service is required. Configurations and samples are temporary.
"""
import subprocess, json, tempfile, threading, os
from http.server import HTTPServer, BaseHTTPRequestHandler
from pathlib import Path

p = Path("BoringNotchXPCHelper/BoringNotchXPCHelper.swift").read_text()
methods = p[p.index("    @objc func installClaudeCodeHooks"):p.index("    // MARK: - Phase 5: Anomaly")].replace("@objc ", "")
src = """import Foundation
class Probe {
 func realUserHomeDirectoryURL()->URL {URL(fileURLWithPath: CommandLine.arguments[1])}
""" + methods + """
}
let owner = Probe()
let semaphore = DispatchSemaphore(value: 0)
for _ in 0..<2 {
 owner.installClaudeCodeHooks(false) { error in
  precondition(error == nil)
  semaphore.signal()
 }
 semaphore.wait()
}
"""
class Listener(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        received.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"{}")

received = []
with tempfile.TemporaryDirectory() as root, HTTPServer(("127.0.0.1", 0), Listener) as http:
    home = Path(root).resolve()
    subprocess.run(["swift", "-", str(home)], input=src, text=True, check=True, timeout=30)
    settings = json.loads((home / ".claude/settings.json").read_text())
    assert len(settings["hooks"]["UserPromptSubmit"]) == 1
    (home / ".lingyu/api.json").write_text(json.dumps(dict(port=http.server_port, token="fake")))
    threading.Thread(target=http.serve_forever, daemon=True).start()
    try:
        for event in ["UserPromptSubmit","PreToolUse","PostToolUse","Notification","Stop"]:
            subprocess.run(["bash", str(home / ".lingyu/claude-hook.sh"), event],
                           input=json.dumps(dict(session_id="fake-session-1234567890", prompt="fictional-internal-message")),
                           text=True, env={"HOME":str(home), "PATH":os.environ["PATH"]}, check=True, timeout=10)
    finally:
        http.shutdown()
    assert [x["status"] for x in received] == ["running","running","running","waiting","success"]
    assert all(x["id"]=="agent.claude.fake-session-1234567890" for x in received)
    assert ["startedAt" in x for x in received] == [True,False,False,False,False]
    assert "fictional-internal-message" not in json.dumps(received)
    print("isolated Claude hook delivery and new-turn start: OK")
