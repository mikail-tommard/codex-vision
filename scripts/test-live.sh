#!/bin/sh
# Run only our own AppKit views. No desktop capture, model or microphone.
set -eu
cd "$(dirname "$0")/.."
if [ "$(uname -s)" != Darwin ]; then
    echo "The AppKit fixture requires macOS." >&2
    exit 1
fi
work="$PWD/bin/live-build"
modules="${SWIFT_MODULE_CACHE_PATH:-$work/modules}"
mkdir -p "$work" "$modules"
swiftc -module-cache-path "$modules" -target "$(uname -m)-apple-macosx13.0" \
    macos/Session.swift macos/LivePreferences.swift macos/Overlay.swift macos/Panel.swift macos/ReplyCard.swift macos/ReplyMarkdown.swift macos/CaptionCard.swift macos/SubtitleStrip.swift macos/TextPlacement.swift macos/LiveTranslation.swift macos/Voice.swift macos/OfflineSpeech.swift \
    macos/Playback.swift macos/ComputerAudio.swift macos/VideoSpeech.swift macos/Shortcuts.swift macos/Media.swift macos/MediaNotes.swift \
    macos/Tests/main.swift -o "$work/vision-ui-test"
if [ "$#" -eq 1 ]; then
    mkdir -p "$1"
fi
if [ -z "${CODEX_VISION_TEST_APP:-}" ] && [ -x "$PWD/bin/Codex Vision.app/Contents/Helpers/vision-session" ]; then
    export CODEX_VISION_TEST_APP="$PWD/bin/Codex Vision.app"
fi
"$work/vision-ui-test" "$@"
if [ "${CODEX_VISION_NATIVE_PLACEMENT:-}" = 1 ]; then
    swiftc -module-cache-path "$modules" -target "$(uname -m)-apple-macosx13.0" \
        macos/Playback.swift macos/TextPlacement.swift macos/Tests/Placement/main.swift -o "$work/vision-placement-test"
    "$work/vision-placement-test"
fi
