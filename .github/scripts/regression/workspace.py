"""Run on macOS without touching the user's downloads or starting the app."""
from pathlib import Path
import subprocess

mac = Path("boringNotch/managers")
watch = (mac / "DownloadCenter.swift").read_text()
chains = (mac / "FileChains.swift").read_text()
code = Path("BoringNotchXPCHelper/ProcessFootprint.swift").read_text()
code += watch[watch.index("enum DownloadMatch"):watch.index("private final class ArtifactProgress")]
code += chains[chains.index("enum ChainRecipe"):chains.index("struct ChainJob")]
code += r'''
let folder = URL(fileURLWithPath:"/tmp/download-example",isDirectory:true)
let pdf = folder.appendingPathComponent("test.pdf")
let image = folder.appendingPathComponent("picture.png")
let part = pdf.appendingPathExtension("crdownload")
let unknown = folder.appendingPathComponent("unnamed.crdownload")
precondition(DownloadMatch.finished(part, identity:1, added:[pdf:1]) == pdf)
precondition(DownloadMatch.finished(unknown, identity:1, added:[pdf:1]) == pdf)
precondition(DownloadMatch.finished(part, identity:1, added:[:]) == nil)
precondition(DownloadMatch.finished(part, identity:1, added:[image:2]) == nil)
precondition(DownloadMatch.finished(pdf.appendingPathExtension("download"), identity:2, added:[pdf:3]) == pdf)
precondition(DownloadMatch.target(folder.appendingPathComponent(".bn_upload_1.part")) == nil)
precondition(DownloadMatch.target(image) == nil)
let bundle = folder.appendingPathComponent("test.pdf.download",isDirectory:true)
precondition(DownloadMatch.finished(bundle, identity:2, added:[pdf:4]) == pdf)
precondition(DownloadMatch.finished(part, identity:1, added:[pdf.appendingPathExtension("tmp"):1]) == nil)
precondition(ChainRecipe.pdf.accepts([pdf]) && !ChainRecipe.pdf.accepts([pdf,pdf]))
precondition(ChainRecipe.share.accepts([image]) && !ChainRecipe.share.accepts([image,image]))
precondition(ChainRecipe.batch.accepts([image,image]) && !ChainRecipe.batch.accepts([image,pdf]))
precondition(!ChainRecipe.send.accepts([]))
precondition(ProcessFootprint.networkTotals() != nil)
precondition(ProcessFootprint.snapshot() != nil)
print("PASS: download transitions, transfer exclusion, file recipes, process and network sampling")
'''
subprocess.run(["swift", "-"], input=code, text=True, check=True)
