#!/bin/zsh
# Упаковка собранного приложения в установщик app/build/OMwhisper-<версия>.dmg:
# внутри OMwhisper.app, ярлык на «Программы» и короткая инструкция «Как установить.txt».
# Сначала app/build.sh.
set -euo pipefail
D=${0:A:h}
APP=$D/build/OMwhisper.app
[[ -d $APP ]] || { echo "нет $APP — сначала запусти $D/build.sh" >&2; exit 1; }

V=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' $APP/Contents/Info.plist)
OUT=$D/build/OMwhisper-$V.dmg
S=$(mktemp -d)
trap 'rm -rf $S' EXIT

ditto $APP $S/OMwhisper.app
ln -s /Applications $S/Программы
cp $D/dmg-readme.txt "$S/Как установить.txt"

rm -f $OUT
hdiutil create -quiet -volname "OMwhisper $V" -srcfolder $S -format UDZO -imagekey zlib-level=9 $OUT
echo "установщик: $OUT ($(du -h $OUT | cut -f1))"
