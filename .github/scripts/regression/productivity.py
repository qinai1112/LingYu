#!/usr/bin/env python3
"""Run from the repository root with Python 3 and the macOS Swift toolchain.

Use production code sections so no application launch, login, signing or
external service is required. Configurations and samples are temporary.
"""
from pathlib import Path
import tempfile,subprocess,os
s=Path('BoringNotchXPCHelper/ProductivityToolsEngine.swift').read_text()
src=s[:s.index('// MARK: - 4.')].replace('NSHomeDirectory()', 'CommandLine.arguments[1]')
assert 'NSHomeDirectory()' not in src and 'CommandLine.arguments[1]' in src
test=r'''
let dir = URL(fileURLWithPath:CommandLine.arguments.last!,isDirectory:true)
func path(_ value:String)->URL {dir.appendingPathComponent(value)}
func json(_ obj:[String:Any])->String {String(data:try! JSONSerialization.data(withJSONObject:obj),encoding:.utf8)!}
func waitFor(_ check:()->[String:String]?)->[String:String] {
 for _ in 0..<800 {if let r=check(),r["state"] != "running" {return r};Thread.sleep(forTimeInterval:0.02)}
 fatalError("timeout")
}
func process(_ names:[String],_ other:[String:Any]=[:])->[String:String] {
 let engine=SmartFileProcessEngine.shared, id=UUID().uuidString
 var obj:[String:Any]=["inputPaths":names.map {path($0).path},"preferOriginalResolution":true,"stripExif":true,"resizeMode":"keep","resizeMaxEdge":1920,"resizeWidth":1920,"resizeHeight":1080,"resizePercent":75,"renameEnabled":false,"renamePrefix":"","renameSuffix":"_opt","renameFind":"","renameReplace":"","renameTemplate":"","outputFormat":"keep","packageAsZip":false,"overwriteOriginal":false]
 obj.merge(other){_,b in b}
 precondition(engine.startJob(jobId:id,optionsJSON:json(obj)))
 return waitFor{engine.getStatus(jobId:id)}
}
func pdf(_ names:[String],_ action:String)->[String:String] {
 let engine=PdfToolboxEngine.shared,id=UUID().uuidString
 precondition(engine.startJob(jobId:id,optionsJSON:json(["action":action,"inputPaths":names.map{path($0).path}])))
 return waitFor{engine.getStatus(jobId:id)}
}
func bytes(_ url:URL)->Data {try! Data(contentsOf:url)}
func makeImage(_ ext:String, _ uti:UTType, n:Int=2048){
 var data=[UInt8](repeating:0,count:n*n*4)
 var seed:UInt32=42
 for i in stride(from:0,to:data.count,by:4){
  seed=1664525 &* seed &+ 1013904223
  data[i]=UInt8(truncatingIfNeeded:seed>>24); data[i+1]=UInt8(truncatingIfNeeded:seed>>16);data[i+2]=UInt8(truncatingIfNeeded:seed>>8);data[i+3]=255
 }
 let image=CGImage(width:n,height:n,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:n*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipLast.rawValue),provider:CGDataProvider(data:Data(data) as CFData)!,decode:nil,shouldInterpolate:false,intent:.defaultIntent)!
 let dest=CGImageDestinationCreateWithURL(path("sample."+ext) as CFURL,uti.identifier as CFString,1,nil)!
 CGImageDestinationAddImage(dest,image,nil);precondition(CGImageDestinationFinalize(dest))
}
makeImage("tiff",.tiff,n:100)
makeImage("png",.png)
let t=process(["sample.tiff"])
let ti=URL(fileURLWithPath:t["outputPath"]!)
print("keep TIFF",t["state"]!,ti.lastPathComponent,CGImageSourceGetType(CGImageSourceCreateWithURL(ti as CFURL,nil)!)!)
let maxBytes=65536
let a=process(["sample.png"],["targetMaxBytes":maxBytes])
print("PNG limit",maxBytes,"actual",a["outputBytes"]!,a["state"]!,a["summary"]!)
let p=process(["sample.png"],["outputFormat":"jpg","targetMaxBytes":1048576])
print("JPEG limit 1MiB",p["outputBytes"]!,p["state"]!)
let sentinel=Data("preexisting".utf8)
try! sentinel.write(to:path("other.jpg"))
let result=process(["sample.tiff"],["renameEnabled":true,"renameTemplate":"other","outputFormat":"jpg","overwriteOriginal":true])
print("overwrite opt-in",result["state"]!,"original exists",FileManager.default.fileExists(atPath:path("sample.tiff").path),"other.jpg unchanged",bytes(path("other.jpg"))==sentinel)
let b=process(["sample.png"],["targetMaxBytes":maxBytes])
print("default duplicate",URL(fileURLWithPath:b["outputPath"]!).lastPathComponent,"source present",FileManager.default.fileExists(atPath:path("sample.png").path))
precondition(t["state"] == "completed" && CGImageSourceGetType(CGImageSourceCreateWithURL(ti as CFURL,nil)!)! as String == "public.tiff")
precondition(a["state"] == "completed" && Int(a["outputBytes"]!)! <= maxBytes)
precondition(p["state"] == "completed" && Int(p["outputBytes"]!)! <= 1048576)
precondition(result["state"] == "completed" && bytes(path("other.jpg"))==sentinel && FileManager.default.fileExists(atPath:path("sample.tiff").path))
let overwrite=process(["sample.tiff"],["overwriteOriginal":true])
print("same source overwrite",overwrite["state"]!,overwrite["error"]!)
precondition(overwrite["outputPath"]==path("sample.tiff").path)
try! sentinel.write(to:path("note.txt"))
let mixed=process(["note.txt","sample.tiff"],["outputFormat":"jpg","renameEnabled":true,"renameTemplate":"batch","overwriteOriginal":true])
precondition(mixed["state"]=="completed" && bytes(path("batch.txt"))==sentinel)
let zip=process(["note.txt","sample.tiff"],["packageAsZip":true,"overwriteOriginal":true])
precondition(zip["state"]=="completed" && zip["outputPath"]!.hasSuffix(".zip"))
try FileManager.default.copyItem(at:path("note.txt"),to:path("copy.txt"))
let dup=process(["note.txt","copy.txt"],["renameEnabled":true,"renameTemplate":"same","overwriteOriginal":true])
precondition(dup["state"]=="completed" && bytes(path("same.txt"))==sentinel && bytes(path("same_1.txt"))==sentinel)
print("mixed file types, ZIP, duplicate batch names passed")
let u=path("first.pdf")
var rect=CGRect(x:0,y:0,width:360,height:480)
let ctx=CGContext(u as CFURL,mediaBox:&rect,nil)!
ctx.beginPDFPage(nil)
ctx.textPosition=CGPoint(x:20,y:330)
let attr=NSAttributedString(string:"LingYu test 123",attributes:[.font:NSFont.systemFont(ofSize:20)])
CTLineDraw(CTLineCreateWithAttributedString(attr),ctx)
ctx.endPDFPage();ctx.closePDF()
let original=PDFDocument(url:u)!
let validMerge=pdf(["first.pdf","first.pdf"],"merge")
precondition(validMerge["state"]=="completed" && PDFDocument(url:URL(fileURLWithPath:validMerge["outputPath"]!))?.pageCount==2)
print("input pdf",original.pageCount,original.string ?? "")
for (f,op) in [(["first.pdf","unavailable.pdf"],"merge"),(["first.pdf"],"compress")]{
 let r=pdf(f,op)
 if op=="merge" { precondition(r["state"]=="failed") }
 if r["state"]=="completed",let out=PDFDocument(url:URL(fileURLWithPath:r["outputPath"]!)){precondition(out.string==original.string && bytes(URL(fileURLWithPath:r["outputPath"]!)).count < bytes(u).count);print(op,r["state"]!,r["summary"]!,"page count",out.pageCount,"text count",out.string?.count ?? 0)}else{print(op,r["state"]!,r["error"] ?? "")}
}

// Start a regular PNG job and request cancellation after it enters processing
let pdfEngine=PdfToolboxEngine.shared
let preview=try JSONSerialization.jsonObject(with:Data(pdfEngine.inspectDocument(path:u.path,password:"")!.utf8)) as! [String:Any]
let stamp=preview["previewVersion"] as! String
func export(_ version:String)->String {
 let id=UUID().uuidString
 let params:[String:Any]=["action":"applyPages","inputPaths":[u.path],"previewVersion":version,"pageOps":[["index":0,"rotation":0]]]
 precondition(pdfEngine.startJob(jobId:id,optionsJSON:json(params)))
 return waitFor{pdfEngine.getStatus(jobId:id)}["state"]!
}
precondition(export(stamp)=="completed" && export(stamp+"-changed")=="failed")
print("page export accepts matching preview only")
let cancelId=UUID().uuidString
let obj:[String:Any]=["inputPaths":[path("sample.png").path],"targetMaxBytes":65536,"preferOriginalResolution":true,"stripExif":true,"resizeMode":"keep","resizeMaxEdge":1920,"resizeWidth":1920,"resizeHeight":1080,"resizePercent":75,"renameEnabled":true,"renamePrefix":"","renameSuffix":"_opt","renameFind":"","renameReplace":"","renameTemplate":"cancelled-item","outputFormat":"keep","packageAsZip":false,"overwriteOriginal":false]
let e=SmartFileProcessEngine.shared
precondition(e.startJob(jobId:cancelId,optionsJSON:json(obj)))
for _ in 0..<500 {
 if e.getStatus(jobId:cancelId)?["stage"]?.hasPrefix("正在处理")==true { break }
 Thread.sleep(forTimeInterval:0.001)
}
print("start",e.getStatus(jobId:cancelId)?["stage"] ?? "",e.cancelJob(jobId:cancelId))
for _ in 0..<250 {
 if FileManager.default.fileExists(atPath:path("cancelled-item.png").path) {break}
 Thread.sleep(forTimeInterval:0.01)
}
print("cancel final state",e.getStatus(jobId:cancelId)?["state"] ?? "", "output exists",FileManager.default.fileExists(atPath:path("cancelled-item.png").path))
precondition(e.getStatus(jobId:cancelId)?["state"]=="cancelled" && !FileManager.default.fileExists(atPath:path("cancelled-item.png").path))
let zshrc=path(".zshrc")
precondition(LongTaskZshWrapperEngine.install()==nil)
precondition(LongTaskZshWrapperEngine.uninstall())
for text in ["alias custom='echo test'", "a\n\n", "值\r\n","\u{feff}a\n"] {
 let prior=Data(text.utf8)
 try prior.write(to:zshrc)
 precondition(LongTaskZshWrapperEngine.install()==nil)
 let setup=bytes(zshrc)
 precondition(LongTaskZshWrapperEngine.install()==nil && bytes(zshrc)==setup)
 precondition(LongTaskZshWrapperEngine.uninstall() && bytes(zshrc)==prior)
}
let invalid=Data([0xFF,0xAF])
try invalid.write(to:zshrc)
precondition(LongTaskZshWrapperEngine.install() != nil && bytes(zshrc)==invalid)
print("zshrc round-trip and invalid encoding passed")
'''
with tempfile.TemporaryDirectory(prefix='LingYu-QA-') as d:
 p=subprocess.run(['swift','-',d],input=src+test,capture_output=True,text=True,timeout=120,cwd=d,env={**os.environ,'HOME':d,'CFFIXED_USER_HOME':d,'SWIFT_MODULECACHE_PATH':d+'/cache'})
 print(p.returncode,p.stdout,p.stderr[:950])
 if p.returncode: raise SystemExit(1)
