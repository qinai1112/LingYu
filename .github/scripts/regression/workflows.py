#!/usr/bin/env python3
"""Local release checks. Use a stub gh function and three synthetic assets."""
from pathlib import Path
from tempfile import TemporaryDirectory
from textwrap import dedent
import subprocess

workflows = Path(".github/workflows")
for name in ("custom-build", "windows-build"):
    source = (workflows / (name + ".yml")).read_text()
    assert "contents: read" in source and "contents: write" not in source
    assert "gh release" not in source and "--clobber" not in source
    assert "actions/upload-artifact@" in source

release = (workflows / "release-all.yml").read_text()
builds, publish = release.split("  publish-release:")
assert "contents: write" not in builds and "contents: write" in publish
assert "--clobber" not in publish
for source in (builds, (workflows / "windows-build.yml").read_text()):
    assert "./.github/scripts/smoke-windows.ps1" in source

script = dedent(publish.split("        run: |\n")[1])
stub = """
sha256sum() { shasum -a 256 "$@"; }
gh() {
  case "$1:$2" in
    api:*/matching-refs/*)
      if [[ "$MODE" == "offline" ]]; then return 1; fi
      if [[ "$MODE" != "new" ]]; then echo "refs/tags/$TAG"; fi
      ;;
    api:*/commits/*) echo "$MODE" ;;
    release:create) touch published ;;
    *) exit 3 ;;
  esac
}
"""
with TemporaryDirectory() as d:
    root = Path(d) / "artifacts"
    for asset in ("macos/LingYu-macOS-arm64.dmg", "windows/LingYu-Windows-x64-Portable.zip",
                  "windows/LingYu-Windows-x64-Setup.exe"):
        target = root / ("release-" + asset)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(b"test")
    for mode in ("new", "matching", "different", "offline", "missing"):
        if mode == "missing":
            target.unlink()
        result = subprocess.run(["bash", "-c", stub + script], cwd=d, timeout=10, env={
            "PATH": "/usr/bin:/bin", "GH_REPO": "test/example", "TITLE": "",
            "TAG": "v1.0.0", "GITHUB_SHA": "matching", "MODE": mode,
        })
        marker = root / "published"
        expected = mode in ("new", "matching")
        assert (result.returncode == 0) == expected and marker.exists() == expected, mode
        if expected:
            assert len((root / "SHA256SUMS").read_text().splitlines()) == 3
            marker.unlink()
print("read-only builds, new/matched tag, wrong commit, offline and missing asset checks passed")
