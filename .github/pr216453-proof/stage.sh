#!/bin/bash
# Stage a debug build of the real app as a runnable .app, following scripts/test-macos-app-host.sh.
set -euo pipefail
repo="$1"   # checkout with a completed swift build and dist/build-info.json
dest="$2"   # output .app path
build="$(cd "$repo/apps/macos/.build/debug" && pwd -P)"
mkdir -p "$dest/Contents/MacOS" "$dest/Contents/Resources" "$dest/Contents/Frameworks"
cp "$build/OpenClaw" "$dest/Contents/MacOS/OpenClaw"
cp -R "$build/Sparkle.framework" "$dest/Contents/Frameworks/"
for resource in "$build"/*.bundle; do
  [[ -d "$resource" ]] && cp -R "$resource" "$dest/Contents/Resources/"
done
python3 - "$repo/dist/build-info.json" "$repo/apps/macos/Sources/OpenClaw/Resources/Info.plist" \
  "$dest/Contents/Info.plist" "$(git -C "$repo" rev-parse HEAD)" <<'PY'
import json, plistlib, sys
build = json.load(open(sys.argv[1]))
if build["commit"] != sys.argv[4]:
    raise SystemExit("runtime build must match this exact source")
info = plistlib.load(open(sys.argv[2], "rb"))
info.update(
    CFBundleExecutable="OpenClaw",
    CFBundleIdentifier="ai.openclaw.mac.credential-proof",
    CFBundleShortVersionString=build["version"],
    OpenClawGitCommit=build["commit"],
    OpenClawBuildTimestamp=build["builtAt"],
    OpenClawRuntimeBuildID=build["buildId"],
    SUFeedURL="",
)
plistlib.dump(info, open(sys.argv[3], "wb"))
PY
(cd "$repo" && /bin/bash scripts/stage-mac-runtime.sh "$dest/Contents/Resources/runtime" "$(uname -m)")
exe="$dest/Contents/MacOS/OpenClaw"
if ! /usr/bin/otool -l "$exe" | /usr/bin/awk '$1=="cmd"{r=$2=="LC_RPATH"} r&&$1=="path"&&$2=="@executable_path/../Frameworks"{f=1} END{exit !f}'; then
  /usr/bin/codesign --remove-signature "$exe"
  /usr/bin/install_name_tool -add_rpath '@executable_path/../Frameworks' "$exe"
fi
/usr/bin/codesign --force --sign - --timestamp=none "$exe"
/usr/bin/codesign --verify --strict "$exe"
echo "staged $dest"
