#!/usr/bin/env bash
# backup.sh — backup FiveM ke Google Drive dengan retensi SATU backup terbaru.
#
# Urutan (tahan crash):
#   1. arsip lokal + sha256 + cek integritas (tar -tzf)
#   2. upload ke nama staging unik
#   3. verifikasi remote: ukuran + hash (md5 dari provider, fallback download-balik)
#   4. promosikan staging -> fivem-latest.tar.gz (moveto), verifikasi lagi
#   5. BARU setelah latest terverifikasi: hapus arsip lama + staging sisa
# Kalau langkah mana pun gagal, fivem-latest.tar.gz yang lama tidak disentuh.
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

[[ $EUID -eq 0 ]] || die "backup must run as root"
load_conf
validate_conf
require_cmds rclone tar gzip sha256sum flock md5sum sqlite3

LOCK=/run/fivem-manager-backup.lock
mkdir -p /run
exec 9>"$LOCK" || die "cannot open lock file $LOCK"
flock -n 9 || { log "another backup is running — skip"; exit 0; }

if ! rclone_remote_ready; then
  log "rclone remote '${GDRIVE_REMOTE}' not configured — backup skipped"
  exit 0
fi

mkdir -p "$BACKUP_DIR" "$STATE_DIR"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$$"
WORK="$(mktemp -d "$BACKUP_DIR/work.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# --- cek ruang disk (M3) ---
src_kb=$(du -sk "$TXDATA_DIR" "$SERVER_DATA_DIR" 2>/dev/null | awk '{s+=$1} END{print s+0}')
need_kb=$(( src_kb * 2 + 262144 ))
avail_kb=$(df -Pk "$BACKUP_DIR" | awk 'NR==2{print $4}')
(( avail_kb >= need_kb )) || die "disk too tight: need ${need_kb}KB free, have ${avail_kb}KB"

mkdir -p "$WORK/sqlite" "$WORK/mysql"

# --- SQLite: online backup (bukan copy file aktif) ---
while IFS= read -r -d '' db; do
  # cache FiveM (.db bukan SQLite) -> skip; cek magic header
  if [[ "$(head -c 15 "$db" 2>/dev/null)" != "SQLite format 3" ]]; then
    continue
  fi
  rel="${db#/}"
  mkdir -p "$WORK/sqlite/$(dirname "$rel")"
  sqlite3 "$db" ".backup '$WORK/sqlite/$rel.backup'"
done < <(find "$TXDATA_DIR" "$SERVER_DATA_DIR" -type f \
  \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) -print0 2>/dev/null || true)

# --- MariaDB/MySQL dump (opsional) ---
if [[ -n "${DB_NAME:-}" ]]; then
  MYCNF="$WORK/mysql/client.cnf"
  ( umask 077; printf '[client]\nhost=%s\nport=%s\nuser=%s\npassword=%s\n' \
      "$DB_HOST" "$DB_PORT" "$DB_USER" "${DB_PASSWORD:-}" >"$MYCNF" )
  mariadb-dump --defaults-extra-file="$MYCNF" --single-transaction --quick --routines --triggers \
    "$DB_NAME" >"$WORK/mysql/${DB_NAME}.sql"
  rm -f "$MYCNF"
fi

# --- extra: akun panel (File Browser) + sandi dashboard ---
mkdir -p "$WORK/extra"
FB_DB="${FB_DB:-/var/lib/fivem-manager/filebrowser/filebrowser.db}"
[[ -f "$FB_DB" ]] && cp -f "$FB_DB" "$WORK/extra/filebrowser.db.bak"
[[ -f /etc/fivem-dash/pass ]] && cp -f /etc/fivem-dash/pass "$WORK/extra/dash_pass"
[[ -f /etc/fivem-manager/filebrowser-admin.txt ]] && cp -f /etc/fivem-manager/filebrowser-admin.txt "$WORK/extra/filebrowser-admin.txt"

# --- arsip ---
ARCHIVE="fivem-${STAMP}.tar.gz"
set +e
tar --warning=no-file-changed -czf "$WORK/$ARCHIVE" \
  --exclude='*.db' --exclude='*.sqlite' --exclude='*.sqlite3' \
  --exclude="${TXDATA_DIR#/}/*/cache" --exclude="${TXDATA_DIR#/}/*/cache/*" \
  --exclude='*[[]cloth[]]*' --exclude='*[[]mlo[]]*' \
  --exclude='*[[]xaleo[]]*/ped_data' --exclude='*[[]xaleo[]]*/ped_data/*' \
  --exclude='*[[]car[]]*' \
  -C / "${TXDATA_DIR#/}" "${SERVER_DATA_DIR#/}" \
  -C "$WORK" \
  --transform='s,^sqlite,opt/fivem-manager-restore/sqlite,' \
  --transform='s,^mysql,opt/fivem-manager-restore/mysql,' \
  --transform='s,^extra,opt/fivem-manager-restore,' \
  sqlite mysql extra 2>"$WORK/tar.err"
rc=$?
set -e
if (( rc > 1 )); then
  cat "$WORK/tar.err" >&2 || true
  die "tar failed (rc=$rc)"
fi
(( rc == 1 )) && warn "tar reported 'file changed as we read it' — arsip tetap dipakai"

# --- integritas + checksum ---
tar -tzf "$WORK/$ARCHIVE" >/dev/null || die "archive integrity check failed"
validate_archive_paths "$WORK/$ARCHIVE" || die "archive contains unsafe paths"
( cd "$WORK" && printf '%s  %s\n' "$(sha256sum "$ARCHIVE" | awk '{print $1}')" "fivem-latest.tar.gz" >"${ARCHIVE}.sha256" )

LOCAL_SHA="$(sha256_of "$WORK/$ARCHIVE")"
LOCAL_MD5="$(md5sum "$WORK/$ARCHIVE" | awk '{print $1}')"
LOCAL_SIZE="$(stat -c%s "$WORK/$ARCHIVE")"

RPATH="${GDRIVE_REMOTE}:${GDRIVE_REMOTE_PATH}"
rclone mkdir "$RPATH"

# --- upload ke staging ---
STAGE=".staging-${STAMP}"
rclone copyto "$WORK/$ARCHIVE" "$RPATH/$STAGE.tar.gz" || die "upload (archive) failed"
rclone copyto "$WORK/${ARCHIVE}.sha256" "$RPATH/$STAGE.tar.gz.sha256" || die "upload (sha256) failed"

# --- verifikasi staging ---
verify_remote() {  # $1 remote path, $2 local file
  local rpath="$1" lfile="$2" rsize rmd5 lsize lmd5
  lsize="$(stat -c%s "$lfile")"
  rsize="$(rclone lsl "$rpath" 2>/dev/null | awk '{print $1}' | head -1)"
  [[ -n "$rsize" && "$rsize" == "$lsize" ]] || { warn "size mismatch: local=$lsize remote=${rsize:-none}"; return 1; }
  lmd5="$(md5sum "$lfile" | awk '{print $1}')"
  rmd5="$(rclone hashsum MD5 "$rpath" 2>/dev/null | awk '{print $1}' | head -1)"
  if [[ "$rmd5" =~ ^[0-9a-f]{32}$ ]]; then
    [[ "$rmd5" == "$lmd5" ]] || { warn "md5 mismatch: local=$lmd5 remote=$rmd5"; return 1; }
  else
    # provider tidak memberi hash setara -> download balik
    local tmp; tmp="$(mktemp)"
    rclone copyto "$rpath" "$tmp" || { rm -f "$tmp"; return 1; }
    [[ "$(sha256_of "$tmp")" == "$(sha256_of "$lfile")" ]] || { rm -f "$tmp"; warn "download-back checksum mismatch"; return 1; }
    rm -f "$tmp"
  fi
  return 0
}

verify_remote "$RPATH/$STAGE.tar.gz" "$WORK/$ARCHIVE" || die "remote verification failed — old latest kept"
TMP_SHA="$(mktemp)"
rclone copyto "$RPATH/$STAGE.tar.gz.sha256" "$TMP_SHA" || die "cannot fetch remote sha256"
[[ "$(awk '{print $1}' "$TMP_SHA")" == "$LOCAL_SHA" ]] || { rm -f "$TMP_SHA"; die "remote sha256 content mismatch"; }
rm -f "$TMP_SHA"

# --- promosikan (baru setelah staging terbukti) ---
rclone moveto --drive-use-trash=false "$RPATH/$STAGE.tar.gz" "$RPATH/fivem-latest.tar.gz" || die "promote failed — old latest kept"
rclone moveto --drive-use-trash=false "$RPATH/$STAGE.tar.gz.sha256" "$RPATH/fivem-latest.tar.gz.sha256" || die "promote sha256 failed"

# verifikasi hasil promote
rclone lsl "$RPATH/fivem-latest.tar.gz" 2>/dev/null | awk '{print $1}' | grep -qx "$LOCAL_SIZE" \
  || die "promoted archive size mismatch"
verify_remote "$RPATH/fivem-latest.tar.gz" "$WORK/$ARCHIVE" || die "promoted archive verification failed"

# --- retensi: hanya satu backup di Drive ---
while IFS= read -r f; do
  case "$f" in
    fivem-latest.tar.gz|fivem-latest.tar.gz.sha256) ;;
    fivem-*.tar.gz|fivem-*.tar.gz.sha256) rclone --drive-use-trash=false deletefile "$RPATH/$f" >/dev/null 2>&1 || warn "delete failed: $f" ;;
  esac
done < <(rclone lsf "$RPATH" --files-only 2>/dev/null)
# staging yatim (dari run yang mati) — hanya yang lebih tua dari 6 jam
rclone --drive-use-trash=false delete "$RPATH" --include '.staging-*' --min-age 6h >/dev/null 2>&1 || true

# --- salinan lokal terbaru ---
cp -f "$WORK/$ARCHIVE" "$BACKUP_DIR/fivem-latest.tar.gz"
cp -f "$WORK/${ARCHIVE}.sha256" "$BACKUP_DIR/fivem-latest.tar.gz.sha256"
find "$BACKUP_DIR" -maxdepth 1 -type f \( -name 'fivem-*.tar.gz' -o -name 'fivem-*.tar.gz.sha256' \) \
  ! -name 'fivem-latest.tar.gz' ! -name 'fivem-latest.tar.gz.sha256' -delete

# --- state untuk monitoring ---
printf '%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$STATE_DIR/last-backup"
printf '%s\n' "$LOCAL_SHA" >"$STATE_DIR/last-backup.sha256"

log "backup ok: fivem-latest.tar.gz (${LOCAL_SIZE} bytes, sha256 ${LOCAL_SHA:0:12}…)"
