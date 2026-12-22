#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

FAIL=0

echo "[1/4] Checking macOS Core/ layer purity (zero SwiftUI/AppKit/Cocoa/Defaults)..."
if grep -rnE "^import (SwiftUI|AppKit|Cocoa|Defaults)\b" boringNotch/Core/; then
  echo "ERROR: Forbidden UI/Defaults import found in boringNotch/Core/" >&2
  FAIL=1
else
  echo "  OK: boringNotch/Core/ is pure Foundation/CryptoKit."
fi

echo "[2/4] Checking Windows Core/ layer purity (zero System.Windows/Views/Interop/Models)..."
if grep -rnE "^using (System\.Windows|BoringNotchWin\.Views|BoringNotchWin\.Interop|BoringNotchWin\.Models)\b" windows/BoringNotchWin/Core/; then
  echo "ERROR: Forbidden UI/Interop/Models import found in windows/BoringNotchWin/Core/" >&2
  FAIL=1
else
  echo "  OK: windows/BoringNotchWin/Core/ is pure System.*."
fi

echo "[3/4] Checking Windows Features/ has zero reverse imports of BoringNotchWin.Views..."
if grep -rnE "^using BoringNotchWin\.Views\b" windows/BoringNotchWin/Features/; then
  echo "ERROR: Reverse Features -> Views import found in windows/BoringNotchWin/Features/" >&2
  FAIL=1
else
  echo "  OK: windows/BoringNotchWin/Features/ has zero BoringNotchWin.Views imports."
fi

echo "[4/4] Running macOS Core regression tests directly against Core/*.swift..."
DEVELOPER_DIR_BIN="/Volumes/QI/Applications/Xcode-26.6.0.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc"
if [ ! -x "$DEVELOPER_DIR_BIN" ]; then
  DEVELOPER_DIR_BIN="$(which swiftc)"
fi
SDK_PATH="$(xcrun --show-sdk-path 2>/dev/null || echo "/Volumes/QI/Applications/Xcode-26.6.0.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk")"
TMP_BIN="$(mktemp /tmp/lingyu_core_tests.XXXXXX)"
trap 'rm -f "$TMP_BIN"' EXIT
"$DEVELOPER_DIR_BIN" \
  -sdk "$SDK_PATH" \
  -O \
  boringNotch/Core/Calculator/SafeMathParser.swift \
  boringNotch/Core/Media/SyncedLrcParser.swift \
  boringNotch/Core/Kvm/KvmSessionCipher.swift \
  boringNotch/Core/Kvm/KvmWireProtocol.swift \
  tools/verify_core_macos.swift \
  -o "$TMP_BIN"
"$TMP_BIN"

if [ "$FAIL" -ne 0 ]; then
  echo "LAYER BOUNDARY CHECK FAILED" >&2
  exit 1
fi
echo "ALL LAYER BOUNDARY & MACOS CORE CHECKS PASSED"
