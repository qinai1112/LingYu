#!/usr/bin/env python3
from pathlib import Path
import subprocess, tempfile

# Run in an isolated transparent NSPanel. Send synthetic events to that panel only.
# Use the application's real card router, feedback view, and file undo manager.

s=Path('boringNotch/managers/ActionFeedbackCenter.swift').read_text()
s=s[:s.index('    private func mirrorToLiveActivity')]+'    private func mirrorToLiveActivity(_ item: ActionFeedbackItem) {}\n}\n'+s[s.index('private struct FeedbackHitRegion:'):]
s=s[:s.index('struct ActionFeedbackHistoryButton:')]+'''
struct ActionFeedbackHistoryButton:View { var compact:Bool; var body:some View {Color.clear.frame(width:16)} }
class LiveActivityHub {
 static let shared=LiveActivityHub()
 func registerCallbackHandler(prefix:String, cb:@escaping(String,String)->Void){}
 func removeExternal(id:String){}
}
enum SharingStateManager {static let isInternalFileDragActive=false}
'''
s=s.replace('.accessibilityLabel(primary.accessibilityLabel)', '''.accessibilityLabel(primary.accessibilityLabel).background(Probe())''',1)
media=Path('boringNotch/managers/MediaLibrary.swift').read_text()
s+=media[media.index('extension NSWindow {'):media.index('private final class LibraryWindow')]
w=Path('boringNotch/components/Notch/BoringNotchWindow.swift').read_text()
s+=w[w.index('class NotchDragCardView'):w.index('    private var observers:')]+'''
 override var canBecomeKey: Bool { true }
}
let button=NSView()
struct Probe:NSViewRepresentable {
 func makeNSView(context: Context)->NSView {button}
 func updateNSView(_ view:NSView,context:Context){}
}
var hits=0
class Card: NotchDragCardView{
 override func mouseDown(with event:NSEvent){print("CARD down")}
 override func mouseUp(with event:NSEvent){hits+=1;print("CARD up")}
}
struct Base:NSViewRepresentable{
 func makeNSView(context: Context)->Card {Card()}
 func updateNSView(_ view:Card,context:Context){}
}
struct Demo:View {
 var body:some View {Base().frame(width:480,height:100).overlay(alignment:.bottom){ActionFeedbackInlineBanner().padding(.horizontal,12).padding(.bottom,4)}}
}
@MainActor func run() throws {
let app=NSApplication.shared
app.setActivationPolicy(.prohibited)
let win=BoringNotchWindow(contentRect:NSRect(x:10,y:10,width:480,height:100),styleMask:[.nonactivatingPanel,.borderless],backing:.buffered,defer:false)
win.alphaValue=0.01
win.ignoresMouseEvents=true
let fm=FileManager.default
let dir=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try fm.createDirectory(at:dir,withIntermediateDirectories:true)
let src=dir.appendingPathComponent("test.png"),dst=dir.appendingPathComponent("stage.png")
let png=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:2,pixelsHigh:2,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!.representation(using:.png,properties:[:])!
try png.write(to:src)
let staging=dir.appendingPathComponent("staging")
let manager=SafeFileUndoManager.shared
let op=manager.stageDeletion(src,in:staging,label:"删除截图")!
precondition(!fm.fileExists(atPath:src.path))
let center=ActionFeedbackCenter.shared
center.reportUndoable(id:"test",title:"已删除截图",operation:op)
precondition(center.activeBanner == nil && center.recentHistory.first?.undoOperationId == op.id)
center.reportError(id:"retry",title:"失败",retryAction:ActionFeedbackAction(label:"重试") { _ = center.undoLatest() })
win.contentView=NSHostingView(rootView:Demo())
win.orderFrontRegardless()
DispatchQueue.main.asyncAfter(deadline:.now()+0.5){
 precondition(button.window === win && !button.bounds.isEmpty)
 let pt=button.convert(NSPoint(x:button.bounds.midX,y:button.bounds.midY),to:nil)
 print("button",button.bounds,pt)
 for type in [NSEvent.EventType.leftMouseDown,.leftMouseUp] {
 let ev=NSEvent.mouseEvent(with:type,location:pt,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:win.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
 win.sendEvent(ev)
 }
}
DispatchQueue.main.asyncAfter(deadline:.now()+1.2){
 print("cardClicks",hits,"restored",fm.fileExists(atPath:src.path))
 precondition(hits==0 && (try? Data(contentsOf:src))==png)
 for type in [NSEvent.EventType.leftMouseDown,.leftMouseUp] {
  let event=NSEvent.mouseEvent(with:type,location:NSPoint(x:40,y:70),modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:win.windowNumber,context:nil,eventNumber:2,clickCount:1,pressure:1)!
  win.sendEvent(event)
 }
 precondition(hits==1)
 let op2=manager.stageDeletion(src,in:staging,label:"冲突")!
 let replacement=Data([123])
 try! replacement.write(to:src)
 let result=manager.performUndo(operationId:op2.id)
 precondition(result.restoredCount==1 && (try? Data(contentsOf:src))==replacement)
 let copy=try! fm.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil).first{$0.lastPathComponent.contains("_已恢复_")}!
 precondition((try? Data(contentsOf:copy))==png)
 precondition(manager.stageDeletion(src,in:copy,label:"非法目录")==nil)
 precondition((try? Data(contentsOf:src))==replacement)
 let failureID = center.activeBanner!.id
 center.dismiss(id:failureID)
 center.dismiss(id:"test.undone")
 center.reportProgress(id:"a",title:"A")
 center.reportProgress(id:"b",title:"B")
 center.dismissProgress(id:"a")
 center.dismissProgress(id:"b")
 precondition(center.activeBanner == nil)
 center.reportSuccess(id:"saved",title:"saved",mirrorToClosedNotch:false)
 center.dismissProgress(id:"saved")
 precondition(center.activeBanner == nil && center.recentHistory.first?.id == "saved")
 center.dismiss(id:"saved")
 let recording=dir.appendingPathComponent("test.mp4")
 try! replacement.write(to:recording)
 let movieOp=manager.stageDeletion(recording,in:staging,label:"录屏")!
 precondition(manager.performUndo(operationId:movieOp.id).restoredCount == 1)
 precondition((try? Data(contentsOf:recording))==replacement)
 precondition(manager.performUndo(operationId:movieOp.id).restoredCount == 0)
 let batch=manager.stageGroupedDeletion([(src,staging),(recording,dir.appendingPathComponent("movies"))],label:"批量")!
 precondition(batch.entries.count==2)
 center.reportUndoable(id:"batch",title:"批量",operation:batch)
 win.makeKey()
 func key(_ flags:NSEvent.ModifierFlags) -> NSEvent {
    NSEvent.keyEvent(with:.keyDown, location:.zero, modifierFlags:flags, timestamp:0, windowNumber:win.windowNumber, context:nil, characters:"z",charactersIgnoringModifiers:"z",isARepeat:false,keyCode:6)!
 }
 precondition(!win.handleMediaUndo(key([.command,.shift])))
 precondition(win.handleMediaUndo(key(.command)))
 DispatchQueue.main.asyncAfter(deadline:.now()+0.2) {
 precondition((try? Data(contentsOf:src))==replacement && (try? Data(contentsOf:recording))==replacement)
 precondition(!center.undoLatest())
 let retry=ActionFeedbackAction(label:"重试") {
  center.reportError(id:"same",title:"重试仍失败",mirrorToClosedNotch:false)
 }
 center.reportError(id:"same",title:"初次失败",retryAction:retry,mirrorToClosedNotch:false)
 center.invokeAction(retry,for:"same")
 DispatchQueue.main.asyncAfter(deadline:.now()+0.2) {
 precondition(center.activeBanner?.title=="重试仍失败")
 center.dismiss(id:"same")
 center.dismiss(id:"batch.undone")
 // Verify userDismiss suppresses repeated progress updates & sibling transfer bars
 center.reportProgress(id:"transfer.send.1",title:"发送中",progress:nil)
 center.reportProgress(id:"transfer.active.1",title:"正在发送 test.exe",progress:0.2)
 precondition(center.activeBanner?.id == "transfer.active.1")
 center.userDismiss(id:"transfer.active.1")
 precondition(center.activeBanner == nil)
 center.reportProgress(id:"transfer.active.1",title:"正在发送 test.exe",progress:0.5)
 precondition(center.activeBanner == nil)
 center.dismissProgress(id:"transfer.active.1")
 center.dismissProgress(id:"transfer.send.1")
 center.reportProgress(id:"transfer.active.1",title:"新传输",progress:0.1)
 precondition(center.activeBanner?.id == "transfer.active.1")
 center.dismissProgress(id:"transfer.active.1")
 // Verify silent archive moves overflow file without adding user undo op
 let overflow=dir.appendingPathComponent("overflow.png")
 try! replacement.write(to:overflow)
 let prevOpsCount=manager.operations.count
 let archived=manager.archiveSilently([overflow],in:staging)
 precondition(archived.contains(overflow) && !fm.fileExists(atPath:overflow.path))
 precondition(manager.operations.count == prevOpsCount && center.activeBanner == nil)
 print("PASS: undo, card click, non-overwriting recovery, staging failure, progress cleanup, userDismiss suppression, silent archive, batch cmd-z, same-ID retry")
 try? fm.removeItem(at:dir)
 exit(0)
 }
 }
}
app.run()
}
try MainActor.assumeIsolated { try run() }
'''
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / "test.swift"
    path.write_text(s)
    subprocess.run(["swift", str(path)], check=True, timeout=60)
