#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work="$PWD/bin/live-build"
samples="$work/speech-fixture"
app="$PWD/bin/Codex Vision.app"
if [ "${1:-}" = --stage ]; then app="$work/Codex Vision.app"; fi
modules="${SWIFT_MODULE_CACHE_PATH:-$work/modules}"
mkdir -p "$samples" "$modules"
say -v Milena -o "$samples/center.aiff" 'Покажи центр окна'
say -v Milena -o "$samples/screen-query.aiff" 'Что на экране?'
say -v Milena -r 175 -o "$samples/page-twice.aiff" 'Прокрути страницу вниз два раза'
say -v Milena -r 175 -o "$samples/tab-three.aiff" 'Нажми клавишу табуляции три раза'
say -v Milena -o "$samples/button.aiff" 'Покажи кнопку поиск'
say -v Milena -o "$samples/scroll.aiff" 'Прокрути вниз'
say -v Milena -o "$samples/stop.aiff" 'Стоп'
say -v Milena -o "$samples/figma.aiff" 'Перейди на Фигму'
say -v Milena -r 143 -o "$samples/figma-slow.aiff" 'Перейди на Фигму'
say -v Milena -o "$samples/figma-more.aiff" 'Перейди на Фигму и покажи слои'
say -v Milena -o "$samples/film.aiff" 'Перейди к фильму'
say -v Milena -o "$samples/subtitles.aiff" 'Добавь субтитры к фильму'
say -v Milena -o "$samples/mic-toggle.aiff" 'Микрофон'
say -v Milena -o "$samples/mic-on.aiff" 'Включи микрофон'
say -v Milena -o "$samples/mic-off.aiff" 'Выключи микрофон'
say -v Milena -o "$samples/mic-full-stop.aiff" 'Выключи микрофон полностью'
say -v Milena -o "$samples/mic-mention.aiff" 'Он сказал включи микрофон'
swiftc -O -module-cache-path "$modules" -target "$(uname -m)-apple-macosx13.0" \
    macos/OfflineSpeech.swift macos/Voice.swift macos/PlaybackEcho.swift macos/Tests/Speech/main.swift -o "$work/vision-speech-test"
"$work/vision-speech-test" "$app/Contents" "$samples"
