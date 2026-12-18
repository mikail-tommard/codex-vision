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
optimization=-Onone
main=macos/Tests/main.swift
binary="$work/vision-ui-test"
if [ "${1:-}" = --latency ]; then
    optimization=-O
    main=macos/Tests/Latency/main.swift
    binary="$work/vision-latency-test"
    mkdir -p "$work/latency-fixture"
    say -v Milena -o "$work/latency-fixture/center.aiff" 'Покажи центр окна'
    say -v Milena -o "$work/latency-fixture/screen-query.aiff" 'Что на экране?'
    set -- "${CODEX_VISION_TEST_APP:-$PWD/bin/Codex Vision.app}" "$work/latency-fixture"
fi
swiftc "$optimization" -module-cache-path "$modules" -target "$(uname -m)-apple-macosx13.0" \
    macos/Session.swift macos/LivePreferences.swift macos/HintLayout.swift macos/Overlay.swift macos/Panel.swift macos/ReplyCard.swift macos/ReplyMarkdown.swift macos/CaptionCard.swift macos/SubtitleStrip.swift macos/TextPlacement.swift macos/VideoLabels.swift macos/LiveTranslation.swift macos/Voice.swift macos/PlaybackEcho.swift macos/OfflineSpeech.swift \
    macos/Playback.swift macos/ComputerAudio.swift macos/VideoSpeech.swift macos/Shortcuts.swift macos/Media.swift macos/MediaNotes.swift \
    "$main" -o "$binary"
if [ "$main" = macos/Tests/Latency/main.swift ]; then
    exec "$binary" "$@"
fi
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
