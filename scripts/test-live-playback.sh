#!/bin/sh
# Default is offline. The opt-in native test plays short synthetic samples.
set -eu
cd "$(dirname "$0")/.."
work="$PWD/bin/live-build"
samples="$work/playback-fixture"
app="$PWD/bin/Codex Vision.app"
timing=0
monitor=0
for option in "$@"; do
    case "$option" in
        --stage) app="$work/Codex Vision.app" ;;
        --timing) timing=1 ;;
        --monitor) timing=1; monitor=1 ;;
        *) echo "Usage: $0 [--stage] [--timing] [--monitor]" >&2; exit 2 ;;
    esac
done
modules="${SWIFT_MODULE_CACHE_PATH:-$work/modules}"
mkdir -p "$samples" "$modules"
say -v Milena -o "$samples/ru-RU.aiff" 'Сегодня хорошая погода'
say -v Samantha -o "$samples/en-US.aiff" 'The weather is beautiful today'
say -v Milena -o "$samples/continuous.aiff" 'Сегодня хорошая погода и мы можем долго гулять по парку и смотреть на деревья и на птиц которые летают над водой'
say -v Milena -o "$samples/captions.aiff" 'Выводи текст с видео'
say -v Milena -o "$samples/subtitles.aiff" 'Выводи субтитры под видео'
say -v Milena -o "$samples/dictate.aiff" 'Выводи то что я диктую'
say -v Milena -o "$samples/place.aiff" 'Выводи в правом нижнем углу'
say -v Milena -o "$samples/combined.aiff" 'Выводи то что я диктую в правом нижнем углу'
say -v Milena -o "$samples/translate.aiff" 'Выводи перевод видео'
say -v Milena -o "$samples/translate-all.aiff" 'Следи за видео, слушай и переводи всё рядом'
say -v Milena -o "$samples/translate-speech.aiff" 'Переводи видео рядом с плеером'
say -v Milena -o "$samples/translate-here.aiff" 'Поставь перевод сюда'
say -v Milena -o "$samples/translate-move.aiff" 'Сдвинь перевод на тридцать пикселей выше'
say -v Milena -o "$samples/translate-labels.aiff" 'Переводи речь и надписи рядом'
say -v Milena -o "$samples/notes.aiff" 'Слушай и делай заметки'
say -v Milena -o "$samples/finish.aiff" 'Сохрани заметки'
say -v Milena -o "$samples/check.aiff" 'Это правда'
say -v Milena -o "$samples/quiet.aiff" 'Скрой текст'
say -v Samantha -o "$samples/en-continuous.aiff" 'The weather is beautiful today and we can walk in the park and see the birds flying over the water. We need to update the code before we can release the new version of the application.'
swiftc -O -module-cache-path "$modules" -target "$(uname -m)-apple-macosx13.0" \
    macos/LivePreferences.swift macos/Shortcuts.swift macos/Panel.swift macos/ReplyCard.swift macos/ReplyMarkdown.swift macos/HintLayout.swift macos/Overlay.swift macos/CaptionCard.swift macos/SubtitleStrip.swift macos/TextPlacement.swift macos/VideoLabels.swift macos/LiveTranslation.swift \
    macos/OfflineSpeech.swift macos/Voice.swift macos/PlaybackEcho.swift macos/Playback.swift macos/ComputerAudio.swift macos/VideoSpeech.swift macos/Session.swift \
    macos/Media.swift macos/MediaNotes.swift macos/Tests/Playback/main.swift -o "$work/vision-playback-test"
"$work/vision-playback-test" "$app/Contents" "$samples"
if [ "$timing" = 1 ]; then
    swiftc -O -module-cache-path "$modules" -target "$(uname -m)-apple-macosx13.0" \
        macos/OfflineSpeech.swift macos/VideoSpeech.swift macos/Playback.swift macos/LiveTranslation.swift \
        macos/Tests/Translation/main.swift -o "$work/vision-translation-timing"
    "$work/vision-translation-timing" "$app/Contents" "$samples/en-continuous.aiff"
    if [ "$monitor" = 1 ]; then
        "$work/vision-translation-timing" "$app/Contents" "$samples/en-continuous.aiff" --monitor
    fi
fi
