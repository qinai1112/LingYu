"""macOS smoke checks using generated, isolated images and the real directory watcher."""
from pathlib import Path
import subprocess, tempfile
media = Path('boringNotch/managers/MediaLibrary.swift').read_text()
helper = Path('BoringNotchXPCHelper/BoringNotchXPCHelper.swift').read_text()
watcher = helper[helper.index('    @objc func waitForCaptureChange'):helper.index('    @objc func listPendingScreenshots')]
src = media[:media.index('private struct MaterialFile')] + media[media.index('private struct MediaComparison:'):].replace('private nonisolated static func compare','nonisolated static func compare')
src += '''
final class Watcher {
    static let supportedImageExtensions: Set<String> = ["png"]
    var screenshotStagingDir:URL { URL(fileURLWithPath:CommandLine.arguments[1]) }
'''+watcher+'''
}
@MainActor func test() throws {
    let watcher = Watcher()
    let dir = watcher.screenshotStagingDir
    let a = dir.appendingPathComponent("left.png")
    let b = dir.appendingPathComponent("right.png")
    let signal = DispatchSemaphore(value:0)
    watcher.waitForCaptureChange { ok in precondition(ok); signal.signal() }
    for (url,white) in [(a,false),(b,true)] {
        let pixels=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:400,pixelsHigh:400,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        memset(pixels.bitmapData!,255,pixels.bytesPerRow*400)
        if !white { memset(pixels.bitmapData! + pixels.bytesPerRow + 4,0,3) }
        try pixels.representation(using:.png,properties:[:])!.write(to:url)
    }
    precondition(signal.wait(timeout:.now()+3) == .success)
    let result=MediaComparison.compare([a,b])
    precondition(result.count==3)
    let diff=NSBitmapImageRep(cgImage:result[2].cgImage(forProposedRect:nil,context:nil,hints:nil)!)
    func red(_ x:Int,_ y:Int) -> CGFloat {
        diff.colorAt(x:x,y:y)!.usingColorSpace(.sRGB)!.redComponent
    }
    precondition(red(12,12)<0.01 && max(red(1,1),red(1,398))>0.9)
    let cache=MediaThumbCache(megabytes:1)
    cache[a]=result[0]
    cache[b]=result[1]
    precondition(cache.count==1 && cache[a]==nil && cache[b] != nil && cache.bytes<=1048576)
    cache.removeAll()
    precondition(cache.bytes==0)
    print("PASS: capture event, comparison images, thumbnail eviction")
}
try MainActor.assumeIsolated { try test() }
'''
with tempfile.TemporaryDirectory() as tmp:
    # Keep compiler inputs outside the watched directory.
    watched = Path(tmp) / "capture"
    watched.mkdir()
    main = Path(tmp)/'main.swift'
    main.write_text(src)
    exe = Path(tmp)/'check'
    subprocess.run(['swiftc',str(main),'-o',str(exe)],check=True,timeout=60)
    subprocess.run([str(exe),str(watched)],check=True,timeout=15)
