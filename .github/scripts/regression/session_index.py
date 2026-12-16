#!/usr/bin/env python3
"""Exercise the production session lookup against a temporary local directory."""
from pathlib import Path
import subprocess
import tempfile

helper = Path("BoringNotchXPCHelper/BoringNotchXPCHelper.swift").read_text()
start = helper.index("    private func readTailLines(at path:")
end = helper.index("    private func parseISO8601Date(", start)
code = """import Foundation
import CoreServices
final class Probe {
""" + helper[start:end] + r'''
    func checkDeadlines(_ root: URL) {
        let index = SessionIndex(root: root, queue: probeQueue)
        var calls = 0
        let stamp = Date()
        for age: Double in [0, 3, 4, 12, 13, 30, 31, 120, 121, 130, 131] {
            let item = index.activity(for: (root, stamp), age: age, hostAlive: false) {
                calls += 1
                return ["age": age]
            }
            precondition((age <= 130) == (item != nil))
        }
        precondition(calls == 5)
        // With hostAlive == true, long quiet/unknown tasks stay alive past 130s up to 1800s.
        let aliveLong = index.activity(for: (root, stamp), age: 600, hostAlive: true) {
            return ["status": "unknown"]
        }
        precondition(aliveLong != nil)
        let aliveExpired = index.activity(for: (root, stamp), age: 1801, hostAlive: true) {
            return ["status": "unknown"]
        }
        precondition(aliveExpired == nil)
    }
    func newest(_ root: URL) -> String? {
        probeQueue.sync {
            findNewestFile(under: root, matchingFileName: nil, pathExtension: "jsonl", maxDepth: 5)?.url.lastPathComponent
        }
    }
    func recentNames(_ root: URL) -> [String] {
        probeQueue.sync {
            findRecentFiles(under: root, matchingFileName: nil, pathExtension: "jsonl", maxDepth: 5, maxCount: 4, maxAge: 1800)
                .map { $0.url.lastPathComponent }
        }
    }
    func scanDate(_ root: URL) -> Date? {
        probeQueue.sync { sessionIndexes[root]?.scanned }
    }
}
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let probe = Probe()
let fm = FileManager.default
let day = root.appendingPathComponent("2026/12/01")
try fm.createDirectory(at: day, withIntermediateDirectories: true)
for i in 0..<2000 {
    try Data().write(to: day.appendingPathComponent("\(i).jsonl"))
}
let older = day.appendingPathComponent("old.jsonl")
let newer = root.appendingPathComponent("new.jsonl")
func write(_ url: URL, age: Double) throws {
    try Data("{}".utf8).write(to: url)
    try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: age)], ofItemAtPath: url.path)
}
func expect(_ file: URL) {
    for _ in 0..<50 {
        if probe.newest(root) == file.lastPathComponent { return }
        Thread.sleep(forTimeInterval: 0.1)
    }
    print("session selection failed: \(file.lastPathComponent)")
    exit(1)
}
try write(older, age: 5)
let tooDeep = day.appendingPathComponent("a/b")
try fm.createDirectory(at: tooDeep, withIntermediateDirectories: true)
try write(tooDeep.appendingPathComponent("nested.jsonl"), age: 30)
try write(root.appendingPathComponent("not-a-session.txt"), age: 30)
let start = Date()
expect(older)
let first = probe.scanDate(root)
let cached = Date()
for _ in 0..<20 { expect(older) }
print("2001 eligible files: first ms", cached.timeIntervalSince(start)*1000, "20 repeats ms", -cached.timeIntervalSinceNow*1000)
precondition(first == probe.scanDate(root), "no reuse of the initial scan")
try write(newer, age: 10)
expect(newer)
try write(older, age: 15)
expect(older)
let both = probe.recentNames(root)
precondition(both.contains("old.jsonl") && both.contains("new.jsonl"), "expected multi-session capture, got \(both)")
try fm.removeItem(at: older)
expect(newer)
try fm.removeItem(at: root)
precondition(probe.newest(root) == nil)
try fm.createDirectory(at: root, withIntermediateDirectories: true)
try write(newer, age: 0)
expect(newer)
probe.checkDeadlines(root)
print("PASS: status deadlines, reuse, new session, resumed session, deletion, root recovery")
'''
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp).resolve() / "sessions"
    subprocess.run(["swift", "-", str(root)], input=code, text=True, check=True, timeout=45)
