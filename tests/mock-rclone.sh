#!/usr/bin/env bash
# tests/mock-rclone.sh — tiruan minimal rclone untuk test suite (bukan untuk produksi)
# Remote root: $MOCK_RCLONE_ROOT  ("gdrive:Foo/bar" -> $MOCK_RCLONE_ROOT/Foo/bar)
set -euo pipefail
ROOT="${MOCK_RCLONE_ROOT:?MOCK_RCLONE_ROOT not set}"

strip_remote() {  # "gdrive:a/b" -> "a/b" ; "gdrive:" -> ""
  local p="$1"
  case "$p" in
    gdrive:*) printf '%s' "${p#gdrive:}" ;;
    *) printf '%s' "$p" ;;
  esac
}

abspath() {
  case "$1" in
    gdrive:*) printf '%s' "$ROOT/${1#gdrive:}" ;;
    *) printf '%s' "$1" ;;   # path lokal (sumber copyto)
  esac
}

# buang semua flag (mis. --drive-use-trash=false) supaya posisi argumen subcommand rapi
_args=(); for _a in "$@"; do [[ "$_a" == --* ]] || _args+=("$_a"); done
set -- ${_args[@]+"${_args[@]}"}
cmd="${1:-}"; shift || true

case "$cmd" in
  listremotes)
    echo "gdrive:" ;;
  lsd)
    mkdir -p "$ROOT"; echo "          -1 2026-01-01 00:00:00        -1 Foo" ;;
  mkdir)
    mkdir -p "$(abspath "${1:?}")" ;;
  lsf)
    p="$(abspath "${1:?}")"; shift || true
    [[ -d "$p" ]] || exit 0
    find "$p" -maxdepth 1 -type f -printf '%f\n' | sort ;;
  lsl)
    p="$(abspath "${1:?}")"
    [[ -f "$p" ]] || exit 1
    printf '%s 2026-01-01 00:00:00.000000000 %s\n' "$(stat -c%s "$p")" "$(basename "$p")" ;;
  hashsum)
    # hashsum MD5 <path>
    shift || true
    p="$(abspath "${1:?}")"
    [[ -f "$p" ]] || exit 1
    if [[ "${MOCK_BADHASH:-0}" == "1" ]]; then
      echo "deadbeefdeadbeefdeadbeefdeadbeef  $(basename "$p")"
    else
      md5sum "$p" | awk '{print $1"  "$2}'
    fi ;;
  copyto)
    src="${1:?}"; dst="${2:?}"
    sp="$(abspath "$src")"; dp="$(abspath "$dst")"
    mkdir -p "$(dirname "$dp")"
    cp -f "$sp" "$dp"
    if [[ "${MOCK_TRUNCATE:-0}" == "1" ]]; then truncate -s 10 "$dp"; fi ;;
  moveto)
    src="${1:?}"; dst="${2:?}"
    sp="$(abspath "$src")"; dp="$(abspath "$dst")"
    mkdir -p "$(dirname "$dp")"
    mv -f "$sp" "$dp" ;;
  deletefile)
    rm -f "$(abspath "${1:?}")" ;;
  delete)
    p="$(abspath "${1:?}")"; shift || true
    # dukungan minimal: --include '.staging-*' --min-age 6h (di test: hapus semua .staging-*)
    if [[ "$*" == *".staging-"* ]]; then
      find "$p" -maxdepth 1 -type f -name '.staging-*' -delete 2>/dev/null || true
    fi ;;
  *)
    echo "mock-rclone: unsupported command: $cmd" >&2; exit 1 ;;
esac
