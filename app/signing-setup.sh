#!/bin/zsh
# Один раз на маке, где собирается OMwhisper: создать постоянный локальный сертификат подписи.
# Бесплатно, без Apple Developer. С ним у всех пересобранных версий одна и та же подпись,
# поэтому разрешения macOS (микрофон, универсальный доступ) после обновления не слетают.
#
# Ключ хранится в отдельной связке ключей omwhisper-signing, пароль от неё — в связке «Вход».
# Сертификат подписан сам собой, поэтому при первом запуске скачанного приложения macOS
# всё равно предупредит о неизвестном разработчике. Убрать это может только платный Developer ID.
#
# Потеряешь связку ключей — новые версии получат другую подпись, и разрешения слетят у всех один раз.
# Резервная копия: «Связка ключей» → omwhisper-signing → экспортировать сертификат с ключом (.p12).
set -euo pipefail
NAME=${OMWHISPER_SIGN_NAME:-OMwhisper}
KC=omwhisper-signing.keychain
SVC=omwhisper-signing-keychain

if [[ -f ~/Library/Keychains/$KC-db ]]; then
  echo "сертификат уже есть: ~/Library/Keychains/$KC-db"
  exit 0
fi

T=$(mktemp -d)
trap 'rm -rf $T' EXIT
cat > $T/cert.cnf <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF

/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config $T/cert.cnf \
  -keyout $T/key.pem -out $T/cert.pem 2>/dev/null
P12PW=$(/usr/bin/openssl rand -hex 16)
/usr/bin/openssl pkcs12 -export -inkey $T/key.pem -in $T/cert.pem -name $NAME \
  -out $T/id.p12 -passout pass:$P12PW

KCPW=$(/usr/bin/openssl rand -hex 24)
security add-generic-password -U -a omwhisper -s $SVC -w $KCPW -T /usr/bin/security
security create-keychain -p $KCPW $KC
security set-keychain-settings $KC
security unlock-keychain -p $KCPW $KC
security import $T/id.p12 -k $KC -P $P12PW -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k $KCPW $KC >/dev/null

echo "готово: сертификат «$NAME» в ~/Library/Keychains/$KC-db"
