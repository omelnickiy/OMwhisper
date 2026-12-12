#!/bin/zsh
# Сборка OMwhisper.app: приложение + движок tinyasr + модели внутри, от папки проекта не зависит.
#   app/build.sh             собрать в app/build/
#   app/build.sh --install   собрать, поставить в /Applications и запустить
#   app/dmg.sh               потом упаковать в установщик OMwhisper-<версия>.dmg
# Сначала нужен ../bin/tinyasr: ../build.sh
# Подпись: постоянный локальный сертификат из app/signing-setup.sh (один раз), тогда разрешения
# после пересборки сохраняются. Без него подпись ad-hoc, и после каждой пересборки доступ слетает:
# переключатель не помогает, нужно tccutil reset Accessibility com.omelnickiy.omwhisper и включить заново.
set -euo pipefail
D=${0:A:h}
P=${D:h}
APP=$D/build/OMwhisper.app

[[ -x $P/bin/tinyasr ]] || { echo "нет $P/bin/tinyasr — сначала запусти $P/build.sh" >&2; exit 1; }

rm -rf $APP
mkdir -p $APP/Contents/MacOS $APP/Contents/Resources/models
swiftc -swift-version 5 -O -target arm64-apple-macos14.0 -o $APP/Contents/MacOS/OMwhisper $D/main.swift
cp $P/bin/tinyasr $APP/Contents/MacOS/tinyasr
cp $P/models/en-ru-uk.tzf $P/models/silero_vad.onnx $P/models/tinypar.tpar $APP/Contents/Resources/models/
cp $D/Info.plist $APP/Contents/Info.plist
KC=omwhisper-signing.keychain
SIGN=(--sign -)
if pw=$(security find-generic-password -s omwhisper-signing-keychain -w 2>/dev/null) \
   && security unlock-keychain -p "$pw" $KC 2>/dev/null; then
  SIGN=(--sign "${OMWHISPER_SIGN_NAME:-OMwhisper}" --keychain ~/Library/Keychains/$KC-db --timestamp=none)
else
  echo "внимание: нет сертификата (app/signing-setup.sh), подпись ad-hoc — после пересборки доступ слетит" >&2
fi
codesign --force $SIGN --identifier com.omelnickiy.omwhisper.tinyasr $APP/Contents/MacOS/tinyasr
codesign --force $SIGN --identifier com.omelnickiy.omwhisper $APP

if [[ ${1:-} == --install ]]; then
  pkill -x OMwhisper 2>/dev/null && sleep 0.5 || true
  rm -rf /Applications/OMwhisper.app
  cp -R $APP /Applications/
  open /Applications/OMwhisper.app
  echo "установлено и запущено: /Applications/OMwhisper.app"
else
  echo "собрано: $APP"
fi
