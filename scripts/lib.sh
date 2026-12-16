#!/usr/bin/env bash
# lib.sh — helper bersama untuk fivem-manager (v1.1)
# shellcheck shell=bash

CONF="${FIVEM_MANAGER_CONF:-/etc/fivem-manager.conf}"

log()  { printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
warn() { printf '[%s] WARN: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; exit 1; }

require_cmds() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "missing command: $c"
  done
}

load_conf() {
  [[ -r "$CONF" ]] || die "config not readable: $CONF"
  local _pre_cf_token="${CF_API_TOKEN:-}"
  # shellcheck disable=SC1090
  set -a; . "$CONF"; set +a
  [[ -n "$_pre_cf_token" ]] && CF_API_TOKEN="$_pre_cf_token"
  : "${FIVEM_ROOT:=/opt/fivem}"
  : "${FXSERVER_DIR:=/opt/fivem/server}"
  : "${TXDATA_DIR:=/opt/fivem/txData}"
  : "${SERVER_DATA_DIR:=/opt/fivem/server-data}"
  : "${BACKUP_DIR:=/var/backups/fivem-manager}"
  : "${STATE_DIR:=/var/lib/fivem-manager}"
  : "${GDRIVE_REMOTE:=gdrive}"
  : "${GDRIVE_REMOTE_PATH:=FiveM-Backups}"
  : "${KEEP_LOCAL:=1}"
  : "${CF_TTL:=120}"
  : "${DB_HOST:=127.0.0.1}"
  : "${DB_PORT:=3306}"
}

validate_conf() {
  local v p
  for v in FIVEM_ROOT FXSERVER_DIR TXDATA_DIR SERVER_DATA_DIR BACKUP_DIR STATE_DIR; do
    p="${!v}"
    [[ "$p" == /* ]] || die "$v must be an absolute path: $p"
    [[ "$p" != *..* ]] || die "$v must not contain '..': $p"
    [[ "$p" =~ ^[A-Za-z0-9/_.-]+$ ]] || die "$v has invalid characters: $p"
  done
  [[ "${KEEP_LOCAL}" =~ ^[0-9]+$ ]] || die "KEEP_LOCAL must be numeric"
  [[ "${CF_TTL}" =~ ^[0-9]+$ ]] && (( CF_TTL >= 60 && CF_TTL <= 86400 )) || die "CF_TTL must be 60..86400"
  [[ "${GDRIVE_REMOTE}" =~ ^[A-Za-z0-9_-]+$ ]] || die "GDRIVE_REMOTE invalid"
  [[ "${GDRIVE_REMOTE_PATH}" =~ ^[A-Za-z0-9/_.-]+$ ]] || die "GDRIVE_REMOTE_PATH invalid"
  if [[ -n "${DB_NAME:-}" ]]; then
    [[ -n "${DB_USER:-}" ]] || die "DB_NAME is set but DB_USER is empty"
    [[ "${DB_PORT}" =~ ^[0-9]+$ ]] && (( DB_PORT >= 1 && DB_PORT <= 65535 )) || die "DB_PORT invalid"
    [[ "${DB_NAME}" =~ ^[A-Za-z0-9_]+$ ]] || die "DB_NAME invalid"
    [[ "${DB_USER}" =~ ^[A-Za-z0-9_]+$ ]] || die "DB_USER invalid"
  fi
  if [[ -n "${CF_RECORD_NAME:-}" ]]; then
    [[ "${CF_RECORD_NAME}" =~ ^[A-Za-z0-9._-]+$ ]] || die "CF_RECORD_NAME invalid"
  fi
  return 0
}

rclone_remote_ready() {
  command -v rclone >/dev/null 2>&1 || return 1
  rclone listremotes 2>/dev/null | grep -qx "${GDRIVE_REMOTE}:"
}

# sha256 dari file (cetak hex saja)
sha256_of() { sha256sum "$1" | awk '{print $1}'; }

# Cek isi arsip aman: tidak ada path absolut, tidak ada '..', prefix terbatas
# Prefix diambil dari config (path absolut tanpa '/' di depan) + folder restore.
validate_archive_paths() {
  local archive="$1" entry
  local p_tx="${TXDATA_DIR#/}" p_sd="${SERVER_DATA_DIR#/}"
  local allowed="^(${p_tx}|${p_sd}|opt/fivem-manager-restore/(sqlite|mysql))(/|$)"
  while IFS= read -r entry; do
    [[ "$entry" == /* ]] && { warn "absolute path in archive: $entry"; return 1; }
    # ".." hanya berbahaya kalau jadi komponen path ("../" atau "/.."), bukan di nama file
    [[ "/$entry/" == *"/../"* ]] && { warn "path traversal in archive: $entry"; return 1; }
    [[ "$entry" =~ $allowed ]] || { warn "unexpected archive entry: $entry"; return 1; }
  done < <(tar -tzf "$archive")
  return 0
}

# Health check txAdmin lewat localhost
txadmin_http_ok() {
  curl -fsS -o /dev/null -m 10 http://127.0.0.1:40120/ 2>/dev/null
}

db_ping() {
  [[ -n "${DB_NAME:-}" ]] || return 0
  MYSQL_PWD="${DB_PASSWORD:-}" mariadb --connect-timeout=5 -h "${DB_HOST}" -P "${DB_PORT}" \
    -u "${DB_USER}" -e 'SELECT 1' "${DB_NAME}" >/dev/null 2>&1
}
