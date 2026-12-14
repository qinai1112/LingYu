#!/usr/bin/env python3
"""Run from the repository root with Python 3 and the macOS Swift toolchain.

Use production code sections so no application launch, login, signing or
external service is required. Configurations and samples are temporary.
"""
from pathlib import Path
import subprocess,tempfile
s=Path('boringNotch/managers/LiveActivityHub.swift').read_text()
p=Path('BoringNotchXPCHelper/BoringNotchXPCHelper.swift').read_text()
probe=p[p.index('    private func readTailLines(at path:'):p.index('    @objc func getClaudeCodeHooksStatus')].replace('@objc func probe','func probe')
src='import Foundation\nimport CoreServices\n'+s[s.index('enum LiveActivitySource'):s.index('// MARK: - LiveActivityHub')]
src+='\nfinal class TestHub {\n'+s[s.index('    private var claudeStarts'):s.index('    private func rescheduleExpirySweep')].split('    func renewExternal')[0].replace('@Published ','').replace('private init()','init()')+'\n func rescheduleExpirySweep() {} \n}\n'
src+=r'''
let hub=TestHub()
let start=Date(timeIntervalSinceNow:-200)
func claude(_ status:LiveActivityStatus,_ date:Date?=nil)->Date? {
 hub.upsertExternal(LiveActivityItem(id:"agent.claude.fake",source:.aiAgent,priority:60,status:status,title:"test",icon:"claude",startedAt:date))
 return hub.externalActivities.first?.startedAt
}
_=claude(.running,start)
print("ordinary tools keep start:",claude(.running)==start)
_=claude(.waiting)
print("waiting -> running keeps start:",claude(.running)==start)
hub.externalActivitiesTEST()
print("after activity expiration:",claude(.running)==start)
_=claude(.success)
print("after Stop resets:",claude(.running) != start)
let next = Date(timeIntervalSinceNow:-15)
print("submit resets in same session:",claude(.running,next)==next && claude(.running)==next)
class Probe {
 func realUserHomeDirectoryURL()-> URL {URL(fileURLWithPath:CommandLine.arguments[1])}
'''+probe+r'''
}
let d=URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent(".gemini/antigravity/brain/test/.system_generated/logs")
try FileManager.default.createDirectory(at:d,withIntermediateDirectories:true)
let f=d.appendingPathComponent("transcript.jsonl")
let ts=ISO8601DateFormatter().string(from:start)
let rows=[["type":"USER_INPUT","created_at":ts],["type":"TOOL","source":"USER_EXPLICIT","created_at":ISO8601DateFormatter().string(from:Date())]]
let body=rows.map { String(data:try! JSONSerialization.data(withJSONObject:$0),encoding:.utf8)! }.joined(separator:"\n")
try body.write(to:f,atomically:true,encoding:.utf8)
let codex=URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent(".codex/sessions")
try FileManager.default.createDirectory(at:codex,withIntermediateDirectories:true)
let events=["task_started","exec_command_begin","item_completed","agent_message"].map { kind in
 String(data:try! JSONSerialization.data(withJSONObject:["type":"event_msg","payload":["type":kind],"timestamp":kind=="task_started" ? ts : ISO8601DateFormatter().string(from:Date())] as [String:Any]),encoding:.utf8)!
}
try events.joined(separator:"\n").write(to:codex.appendingPathComponent("qa.jsonl"),atomically:true,encoding:.utf8)
let sem=DispatchSemaphore(value:0)
let probe=Probe()
probe.probeCodingAgentSessions { raw in
 let sessions=(try! JSONSerialization.jsonObject(with:Data(raw!.utf8)) as! [[String:Any]])
 let codex=sessions.first{$0["agent"] as? String=="codex"}!
 print("Codex tool completion stays running:",codex["status"] as? String=="running" && abs((codex["taskStartedAt"] as! Double)-start.timeIntervalSince1970)<1.1)
 let t=sessions.first{$0["agent"] as? String=="antigravity"}!["taskStartedAt"] as! Double
 print("Antigravity user input preferred:",abs(t-start.timeIntervalSince1970)<1.1)
 sem.signal()
}
sem.wait()
'''
src=src.replace(' func rescheduleExpirySweep() {}',' func externalActivitiesTEST(){externalActivities=[]}\n func rescheduleExpirySweep() {}')
with tempfile.TemporaryDirectory() as d:
 r=subprocess.run(['swift','-',str(Path(d).resolve())],input=src,text=True,capture_output=True,timeout=30)
 print(r.stdout,r.stderr[:850])
 if r.returncode or r.stdout.count(": true") != 7:raise SystemExit(1)
