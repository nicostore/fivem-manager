#!/usr/bin/env bash
# bootstrap.sh — clone repo lalu jalankan installer (untuk VPS baru, root).
#   bash <(curl -fsSL https://raw.githubusercontent.com/nicostore/fivem-manager/main/bootstrap.sh) --with-mariadb
set -Eeuo pipefail
REPO="${FM_REPO:-https://github.com/nicostore/fivem-manager.git}"
DIR="${FM_DIR:-/root/fivem-manager}"
export NEEDRESTART_SUSPEND=1

if ! command -v git >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq git >/dev/null
fi

if [[ -d "$DIR/.git" ]]; then
  git -C "$DIR" pull --ff-only
elif [[ -d "$DIR" ]]; then
  # folder lama tanpa .git (hasil tar) -> ganti dengan clone bersih
  rm -rf "$DIR.tmp"
  git clone --depth 1 "$REPO" "$DIR.tmp"
  rm -rf "$DIR"
  mv "$DIR.tmp" "$DIR"
else
  git clone --depth 1 "$REPO" "$DIR"
fi

exec bash "$DIR/scripts/install.sh" "$@"
