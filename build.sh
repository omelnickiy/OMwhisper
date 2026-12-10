#!/bin/zsh
# Сборка команды tinyasr (bin/tinyasr) с нуля или пересборка.
#   ./build.sh            скачать tinyasr и модель (если их ещё нет) и собрать
#   ./build.sh --update   подтянуть свежую версию tinyasr вместо закреплённой
# Rust ставится внутрь проекта (.rust/, ~450 МБ) через keg-only `brew install rustup`, в систему не попадает.
# Уже установленный Rust можно подставить через RUSTUP_HOME / CARGO_HOME.
set -euo pipefail
P=${0:A:h}
TINYASR_REPO=https://github.com/dkaraush/tinyasr.git
TINYASR_COMMIT=529f4b15dcef77c7f05787aa0f056b9a29fc5dc5   # 09.12.2026, проверено
MODELS=(en-ru-uk)                                          # другие языки: см. README tinyasr

export RUSTUP_HOME=${RUSTUP_HOME:-$P/.rust/rustup} CARGO_HOME=${CARGO_HOME:-$P/.rust/cargo}
[[ -d /opt/homebrew/opt/rustup/bin ]] && export PATH=/opt/homebrew/opt/rustup/bin:$PATH

fetch() { # $1: коммит или HEAD
  local V=$P/vendor/tinyasr
  if [[ ! -d $V/.git ]]; then
    mkdir -p $V
    git -C $V init -q
    git -C $V remote add origin $TINYASR_REPO
  fi
  local want=(/Cargo.toml /LICENSE /README.md /src/ /include/ /models/silero_vad.onnx.gz /models/tinypar.tpar.gz)
  for m in $MODELS; do want+=(/models/$m.tzf.gz); done
  git -C $V sparse-checkout set --no-cone $want
  git -C $V -c protocol.version=2 fetch -q --depth 1 --filter=blob:none origin $1
  git -C $V checkout -q --detach FETCH_HEAD
  echo "tinyasr: $(git -C $V rev-parse --short HEAD)"
  mkdir -p $P/models
  for f in $V/models/*.gz; do gzip -dc $f > $P/models/${${f:t}%.gz}; done
}

if [[ ${1:-} == --update ]]; then
  fetch HEAD
elif [[ ! -f $P/vendor/tinyasr/Cargo.toml ]]; then
  fetch $TINYASR_COMMIT
fi

if ! command -v rustup >/dev/null; then
  echo "нужен rustup: brew install rustup" >&2
  exit 1
fi
rustc --version >/dev/null 2>&1 || { rustup toolchain install stable --profile minimal && rustup default stable; }

cd $P/cli
# В движок попадают пути к исходникам (для сообщений об ошибках). Заменяем их нейтральными,
# чтобы в собранной программе не было имени пользователя и структуры папок.
export CARGO_ENCODED_RUSTFLAGS="--remap-path-prefix=$HOME=~"$'\x1f'"--remap-path-prefix=$P=omwhisper"
cargo build --release --offline
mkdir -p $P/bin
cp target/release/tinyasr $P/bin/tinyasr
echo "готово: $P/bin/tinyasr"
