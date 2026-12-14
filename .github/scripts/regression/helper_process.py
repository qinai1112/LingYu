#!/usr/bin/env python3
"""Check large subprocess output, exit failures and timeout with synthetic inputs."""
from pathlib import Path
import subprocess
import tempfile

helper = Path("BoringNotchXPCHelper/BoringNotchXPCHelper.swift").read_text()
start = helper.index("    private func runHelperSubprocess(")
end = helper.index("    @objc func readGitHubCliToken", start)
source = """import Foundation
final class Probe {
    func realUserHomeDirectoryURL() -> URL { URL(fileURLWithPath: CommandLine.arguments[1]) }
""" + helper[start:end] + r'''
    func check() {
        let output = runHelperSubprocess(executablePath: "/usr/bin/seq", arguments: ["1", "100000"])
        precondition(output?.hasSuffix("99999\n100000") == true)
        precondition(runHelperSubprocess(executablePath: "/usr/bin/false", arguments: []) == nil)
        let start = Date()
        precondition(runHelperSubprocess(executablePath: "/bin/sleep", arguments: ["3"], timeout: 0.2) == nil)
        precondition(-start.timeIntervalSinceNow < 2)
        print("PASS: large stdout, nonzero exit, timeout")
    }
}
Probe().check()
'''
with tempfile.TemporaryDirectory() as tmp:
    subprocess.run(["swift", "-", tmp], input=source, text=True, check=True, timeout=20)
