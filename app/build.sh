#!/bin/zsh
# Сборка OMwhisper.app: приложение + движок tinyasr + модели внутри, от папки проекта не зависит.
#   app/build.sh             собрать в app/build/
#   app/build.sh --install   собрать, поставить в /Applications и запустить
# Сначала нужен ../bin/tinyasr: ../build.sh
# Подпись локальная (ad-hoc), поэтому после каждой пересборки доступ слетает. Переключатель не помогает,
# нужно сбросить запись и включить её заново: tccutil reset Accessibility com.omelnickiy.omwhisper
set -euo pipefail
D=${0:A:h}
P=${D:h}
APP=$D/build/OMwhisper.app

[[ -x $P/bin/tinyasr ]] || { echo "нет $P/bin/tinyasr — сначала запусти $P/build.sh" >&2; exit 1; }

rm -rf $APP
mkdir -p $APP/Contents/MacOS $APP/Contents/Resources/models
swiftc -swift-version 5 -O -target arm64-apple-macos14.0 -o $APP/Contents/MacOS/OMwhisper $D/main.swift
cp $P/bin/tinyasr $APP/Contents/MacOS/tinyasr
cp $P/models/en-ru-uk.tzf $P/models/silero_vad.onnx $APP/Contents/Resources/models/
cp $D/Info.plist $APP/Contents/Info.plist
codesign --force --sign - --identifier com.omelnickiy.omwhisper.tinyasr $APP/Contents/MacOS/tinyasr
codesign --force --sign - --identifier com.omelnickiy.omwhisper $APP

if [[ ${1:-} == --install ]]; then
  pkill -x OMwhisper 2>/dev/null && sleep 0.5 || true
  rm -rf /Applications/OMwhisper.app
  cp -R $APP /Applications/
  open /Applications/OMwhisper.app
  echo "установлено и запущено: /Applications/OMwhisper.app"
else
  echo "собрано: $APP"
fi
