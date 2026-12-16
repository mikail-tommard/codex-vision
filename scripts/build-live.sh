#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
if [ "$(uname -s)" != Darwin ]; then
    echo "Codex Vision Live requires macOS 13+ and Apple Command Line Tools." >&2
    exit 1
fi
app="$PWD/bin/Codex Vision.app"
work="$PWD/bin/live-build"
# The ad-hoc default can invalidate macOS privacy grants on a rebuild.
# Opt in to an existing signing identity for repeatable signed releases.
identity="${CODEX_VISION_SIGN_IDENTITY:--}"
voice=0
translate=0
english=""
stage=""
for option in "$@"; do
    case "$option" in
        --offline-ru) voice=1 ;;
        --offline-speech) voice=1; english="--english" ;;
        --offline-translation) voice=1; english="--english"; translate=1 ;;
        --stage) app="$work/Codex Vision.app"; stage="--stage" ;;
        *) echo "Usage: $0 [--offline-ru|--offline-speech|--offline-translation] [--stage]" >&2; exit 1 ;;
    esac
done
modules="${SWIFT_MODULE_CACHE_PATH:-$work/modules}"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Helpers" "$work/Vision.iconset" "$modules"
case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    arm64) arch=arm64 ;;
    *) echo "Unsupported macOS architecture" >&2; exit 1 ;;
esac
export MACOSX_DEPLOYMENT_TARGET=13.0
GOOS=darwin GOARCH="$arch" CGO_ENABLED=1 go build -trimpath -o "$app/Contents/Helpers/vision-session" ./cmd/vision-session
swiftc -O -module-cache-path "$modules" -target "$(uname -m)-apple-macosx13.0" macos/*.swift -o "$app/Contents/MacOS/Codex Vision"
swiftc -module-cache-path "$modules" macos/Icon/main.swift -o "$work/make-icon"
"$work/make-icon" "$work/Vision.iconset"
iconutil -c icns "$work/Vision.iconset" -o "$app/Contents/Resources/Vision.icns"
cp macos/Info.plist "$app/Contents/Info.plist"
if command -v codex >/dev/null; then
    plutil -insert VisionCLI -string "$(command -v codex)" "$app/Contents/Info.plist"
fi
if [ "$voice" -eq 1 ] || [ -f "$work/voice/vosk-ru.zip" ]; then
    python3 scripts/prepare-live-voice.py $stage $english
    codesign --force --sign "$identity" --identifier local.codexvision.vosk "$app/Contents/Frameworks/libvosk.dylib"
fi
if [ "$translate" -eq 1 ] || [ -x "$app/Contents/Helpers/vision-translate" ]; then
    python3 scripts/prepare-live-translation.py $stage
    for lib in "$app"/Contents/Frameworks/libctranslate2.*.dylib "$app"/Contents/Frameworks/libiomp5.dylib \
            "$app"/Contents/Frameworks/libonnxruntime.dylib "$app"/Contents/Frameworks/libsherpa-onnx-c-api.dylib \
            "$app"/Contents/Frameworks/libvision-english.dylib; do
        if [ -f "$lib" ]; then codesign --force --sign "$identity" "$lib"; fi
    done
    codesign --force --sign "$identity" --identifier local.codexvision.translate "$app/Contents/Helpers/vision-translate"
fi
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign "$identity" --identifier local.codexvision.session "$app/Contents/Helpers/vision-session"
codesign --force --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
printf 'Built %s\n' "$app"
