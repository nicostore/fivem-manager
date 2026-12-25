#!/usr/bin/env bash
# manager.sh — fivem-manager: status | backup | restore | dns-update | migrate-check | migrate | healthcheck
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

RPATH_DEFAULT=""
conf_remote_path() { RPATH_DEFAULT="${GDRIVE_REMOTE}:${GDRIVE_REMOTE_PATH}"; echo "$RPATH_DEFAULT"; }

# ---------------------------------------------------------------- status
status() {
  systemctl --no-pager --full status fivem.service filebrowser.service 2>/dev/null | head -30 || true
  echo
  echo "== disk =="; df -h "$FIVEM_ROOT" 2>/dev/null || df -h /
  echo "== txAdmin HTTP =="
  if txadmin_http_ok; then echo "OK (127.0.0.1:40120)"; else echo "FAIL"; fi
  echo "== backup terakhir =="
  if [[ -r "$STATE_DIR/last-backup" ]]; then cat "$STATE_DIR/last-backup"; else echo "(belum pernah)"; fi
  echo "== remote =="
  rclone_remote_ready && rclone lsf "$(conf_remote_path)" --files-only 2>/dev/null | tail -5 || echo "(rclone belum dikonfigurasi)"
}

# ---------------------------------------------------------------- healthcheck
healthcheck() {
  if [[ ! -f /etc/systemd/system/fivem.service ]]; then
    echo "[SKIP] fivem.service belum terpasang"
    return 0
  fi
  local bad=0
  chk() { if "$@"; then echo "[OK]  $1"; else echo "[FAIL] $1"; bad=1; fi; }
  if systemctl is-active --quiet fivem.service; then echo "[OK]  fivem.service active"; else echo "[FAIL] fivem.service"; bad=1; fi
  if txadmin_http_ok; then echo "[OK]  txAdmin HTTP 200"; else echo "[FAIL] txAdmin HTTP"; bad=1; fi
  if [[ -n "${DB_NAME:-}" ]]; then
    if db_ping; then echo "[OK]  database ping"; else echo "[FAIL] database ping"; bad=1; fi
  fi
  local avail_kb; avail_kb=$(df -Pk / | awk 'NR==2{print $4}')
  if (( avail_kb > 524288 )); then echo "[OK]  disk >512MB free"; else echo "[FAIL] disk low"; bad=1; fi
  if rclone_remote_ready; then
    if [[ -r "$STATE_DIR/last-backup" ]]; then
      local age=$(( $(date +%s) - $(date -d "$(cat "$STATE_DIR/last-backup")" +%s) ))
      if (( age < 7200 )); then echo "[OK]  backup age ${age}s"; else echo "[FAIL] backup age ${age}s"; bad=1; fi
    else echo "[FAIL] no backup recorded"; bad=1; fi
    if [[ -n "${CF_RECORD_NAME:-}" && -n "${CF_RECORD_ID:-}" ]]; then
      local ip resolved
      ip="$(curl -4fsS -m 10 https://api.ipify.org || true)"
      resolved="$(getent ahostsv4 "$CF_RECORD_NAME" | awk 'NR==1{print $1}' || true)"
      if [[ -n "$ip" && "$resolved" == "$ip" ]]; then echo "[OK]  DNS $CF_RECORD_NAME -> $ip"
      else echo "[FAIL] DNS $CF_RECORD_NAME -> ${resolved:-none} (this host $ip)"; bad=1; fi
    elif [[ -n "${CF_RECORD_NAME:-}" ]]; then
      local resolved
      resolved="$(getent ahostsv4 "$CF_RECORD_NAME" | awk 'NR==1{print $1}' || true)"
      if [[ -n "$resolved" ]]; then echo "[OK]  DNS $CF_RECORD_NAME resolves ($resolved)"; else echo "[FAIL] DNS $CF_RECORD_NAME tidak resolve"; bad=1; fi
    fi
  else
    echo "[SKIP] rclone remote not configured"
  fi
  return $bad
}

# ---------------------------------------------------------------- dns
dns_update() {
  require_cmds curl jq
  : "${CF_API_TOKEN:?Set CF_API_TOKEN in $CONF}"
  : "${CF_ZONE_ID:?Set CF_ZONE_ID in $CONF}"
  : "${CF_RECORD_ID:?Set CF_RECORD_ID in $CONF}"
  : "${CF_RECORD_NAME:?Set CF_RECORD_NAME in $CONF}"
  local ip payload result
  ip="$(curl -4fsS -m 15 https://api.ipify.org)" || die "cannot determine public IP"
  payload="$(jq -n --arg name "$CF_RECORD_NAME" --arg content "$ip" --argjson ttl "$CF_TTL" \
    '{type:"A",name:$name,content:$content,ttl:$ttl,proxied:false}')"
  result="$(curl -fsS -m 20 -X PUT "https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID}/dns_records/${CF_RECORD_ID}" \
    -H "Authorization: Bearer ${CF_API_TOKEN}" -H "Content-Type: application/json" --data "$payload")"
  echo "$result" | jq -e '.success == true' >/dev/null || { echo "$result" | jq; die "Cloudflare update failed"; }
  log "DNS updated: ${CF_RECORD_NAME} -> ${ip} (DNS only)"
}

# ---------------------------------------------------------------- restore
restore_data() {  # $1 archive name (default fivem-latest.tar.gz), $2 assume_yes (0/1)
  local archive="${1:-fivem-latest.tar.gz}" yes="${2:-0}"
  require_cmds rclone tar sha256sum
  rclone_remote_ready || die "rclone remote not configured"
  local rpath; rpath="$(conf_remote_path)"
  local tmp; tmp="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN EXIT

  log "downloading $archive"
  rclone copyto "$rpath/$archive" "$tmp/$archive" || die "download failed"
  rclone copyto "$rpath/$archive.sha256" "$tmp/$archive.sha256" || die "download sha256 failed"
  local _want _got
  _want="$(awk 'NR==1{print $1}' "$tmp/$archive.sha256")"
  _got="$(sha256_of "$tmp/$archive")"
  [[ -n "$_want" && "$_want" == "$_got" ]] || die "checksum mismatch — abort"
  tar -tzf "$tmp/$archive" >/dev/null || die "archive corrupt"
  validate_archive_paths "$tmp/$archive" || die "archive contains unsafe paths — abort"

  if (( ! yes )); then
    echo "WARNING: ini akan menimpa ${TXDATA_DIR} dan ${SERVER_DATA_DIR}."
    read -r -p "Ketik RESTORE untuk lanjut: " confirm
    [[ "$confirm" == RESTORE ]] || { echo "Cancelled."; return 1; }
  fi

  systemctl stop fivem.service filebrowser.service 2>/dev/null || true
  local stamp; stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  local d
  for d in "$TXDATA_DIR" "$SERVER_DATA_DIR"; do
    [[ -d "$d" ]] && mv "$d" "$d.pre-restore.$stamp"
  done

  mkdir -p "$tmp/root"
  tar -xzf "$tmp/$archive" -C "$tmp/root"

  mkdir -p "$(dirname "$TXDATA_DIR")"
  [[ -d "$tmp/root$TXDATA_DIR" ]] && cp -a "$tmp/root$TXDATA_DIR" "$TXDATA_DIR" || mkdir -p "$TXDATA_DIR"
  [[ -d "$tmp/root$SERVER_DATA_DIR" ]] && cp -a "$tmp/root$SERVER_DATA_DIR" "$SERVER_DATA_DIR" || mkdir -p "$SERVER_DATA_DIR"

  # SQLite online-backup copies -> kembali ke path asalnya
  local dbcopy rel
  if [[ -d "$tmp/root/opt/fivem-manager-restore/sqlite" ]]; then
    while IFS= read -r -d '' dbcopy; do
      rel="${dbcopy#"$tmp/root/opt/fivem-manager-restore/sqlite/"}"
      rel="${rel%.backup}"
      install -D -o fivem -g fivem -m 640 "$dbcopy" "/$rel"
    done < <(find "$tmp/root/opt/fivem-manager-restore/sqlite" -type f -print0)
  fi

  # MySQL/MariaDB dump -> import otomatis kalau DB dikonfigurasi
  local sqlf
  sqlf="$(find "$tmp/root/opt/fivem-manager-restore/mysql" -maxdepth 1 -type f -name '*.sql' 2>/dev/null | head -1 || true)"
  if [[ -n "$sqlf" ]]; then
    if [[ -n "${DB_NAME:-}" ]]; then
      log "importing SQL dump into ${DB_NAME}"
      MYSQL_PWD="${DB_PASSWORD:-}" mariadb --connect-timeout=10 -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" "$DB_NAME" <"$sqlf" \
        || die "SQL import failed — data lama masih di *.pre-restore.$stamp"
    else
      mkdir -p /root/fivem-manager-restore/mysql
      cp -f "$sqlf" /root/fivem-manager-restore/mysql/
      warn "DB_NAME tidak diset — dump ditaruh di /root/fivem-manager-restore/mysql/ (mode 600)"
      chmod 600 /root/fivem-manager-restore/mysql/*.sql
    fi
  fi

  # pack besar yang tidak ikut backup (ped/mlo/car) tetap dipakai dari data lama
  local pre="${TXDATA_DIR}.pre-restore.$stamp" rel
  if [[ -d "$pre" ]]; then
    while IFS= read -r -d '' p; do
      rel="${p#$pre/}"
      [[ -e "$TXDATA_DIR/$rel" ]] && continue
      mkdir -p "$(dirname "$TXDATA_DIR/$rel")"
      mv "$p" "$TXDATA_DIR/$rel" 2>/dev/null || true
      log "pack dipertahankan: $rel"
    done < <(find "$pre" -type d \( -name '\[cloth\]' -o -name '\[mlo\]' -o -name '\[car\]' -o -name 'ped_data' \) -prune -print0 2>/dev/null)
  fi

  # kredensial DB di server.cfg masih milik box lama -> samakan dengan box ini
  if [[ -n "${DB_NAME:-}" && -n "${DB_PASSWORD:-}" ]]; then
    local cfg
    while IFS= read -r cfg; do
      DB_PASSWORD="$DB_PASSWORD" DB_USER="${DB_USER:-fivem}" python3 - "$cfg" <<'PY'
import os, re, sys
p = sys.argv[1]
pw = os.environ["DB_PASSWORD"]; user = os.environ.get("DB_USER", "fivem")
s = open(p).read()
new = re.sub(r'(set mysql_connection_string "mysql://)' + re.escape(user) + r':[^@]*@',
             lambda m: m.group(1) + user + ':' + pw + '@', s)
if new != s:
    open(p, 'w').write(new)
PY
    done < <(grep -rl 'mysql_connection_string' "$TXDATA_DIR" --include='*.cfg' 2>/dev/null || true)
    log "kredensial DB di server.cfg disinkronkan dengan /etc/fivem-manager.conf"
  fi

  # akun File Browser + sandi dashboard dari arsip (kalau ada)
  if [[ -f "$tmp/root/opt/fivem-manager-restore/filebrowser.db.bak" ]]; then
    install -d -o fivem -g fivem -m 750 /var/lib/fivem-manager/filebrowser
    install -m 640 -o fivem -g fivem "$tmp/root/opt/fivem-manager-restore/filebrowser.db.bak" \
      /var/lib/fivem-manager/filebrowser/filebrowser.db
    log "File Browser DB dipulihkan"
  fi
  if [[ -f "$tmp/root/opt/fivem-manager-restore/filebrowser-admin.txt" ]]; then
    install -m 600 -o root -g root "$tmp/root/opt/fivem-manager-restore/filebrowser-admin.txt" \
      /etc/fivem-manager/filebrowser-admin.txt
    log "kredensial File Browser diselaraskan dengan arsip"
  fi
  if [[ -f "$tmp/root/opt/fivem-manager-restore/dash_pass" ]]; then
    install -d -m 700 /etc/fivem-dash
    install -m 600 -o root -g root "$tmp/root/opt/fivem-manager-restore/dash_pass" /etc/fivem-dash/pass
    systemctl restart fivem-dash.service 2>/dev/null || true
  fi

  chown -R fivem:fivem "$TXDATA_DIR" "$SERVER_DATA_DIR" 2>/dev/null || true

  systemctl start filebrowser.service 2>/dev/null || true
  systemctl start fivem.service 2>/dev/null || true

  local i ok=0
  for i in $(seq 1 "${FM_WAIT_TRIES:-30}"); do
    if txadmin_http_ok; then ok=1; break; fi
    sleep "${FM_WAIT_SLEEP:-2}"
  done
  if (( ok )); then log "restore selesai — txAdmin HTTP OK"; else warn "restore selesai tapi txAdmin belum menjawab di 60s"; fi
  # state backup: hindari healthcheck FAIL setelah restore di box baru
  if [[ ! -f "$STATE_DIR/last-backup" ]]; then
    mkdir -p "$STATE_DIR"
    date -u +%Y-%m-%dT%H:%M:%SZ >"$STATE_DIR/last-backup"
    printf '%s\n' "$_got" >"$STATE_DIR/last-backup.sha256"
  fi

  # simpan hanya satu cadangan pre-restore (yang paling baru)
  for d in "$TXDATA_DIR".pre-restore.* "$SERVER_DATA_DIR".pre-restore.*; do
    [[ -e "$d" ]] || continue
    [[ "$d" == *".pre-restore.$stamp" ]] && continue
    rm -rf "$d"
  done

  log "data lama disimpan di *.pre-restore.$stamp"
  return 0
}

restore_cmd() {
  local rpath; rpath="$(conf_remote_path)"
  rclone_remote_ready || die "rclone remote not configured"
  echo "Available backups:"
  rclone lsf "$rpath" --files-only 2>/dev/null | grep -E '^fivem-.*\.tar\.gz$' || true
  restore_data fivem-latest.tar.gz 0
}

# ---------------------------------------------------------------- migrate
migrate_check() {
  echo "Migration preflight:"
  local cmd
  for cmd in curl tar rclone sqlite3 jq mariadb-dump; do
    command -v "$cmd" >/dev/null && echo "[OK] $cmd" || echo "[MISSING] $cmd"
  done
  [[ -x "$FXSERVER_DIR/run.sh" ]] && echo "[OK] FXServer artifact" || echo "[MISSING] FXServer artifact"
  rclone_remote_ready && echo "[OK] Google Drive remote" || echo "[MISSING] Google Drive remote"
  [[ -d "$TXDATA_DIR" ]] && echo "[OK] txData" || echo "[MISSING] txData"
  [[ -d "$SERVER_DATA_DIR" ]] && echo "[OK] server-data" || echo "[MISSING] server-data"
  echo "This check does not change DNS or start/stop services."
}

migrate() {
  local cutover=0
  [[ "${1:-}" == "--cutover" ]] && cutover=1
  require_cmds curl tar rclone sqlite3 jq mariadb-dump sha256sum

  log "step 1/8: validate config & deps"
  validate_conf
  rclone_remote_ready || die "rclone remote not configured"

  log "step 2/8: check rclone auth"
  rclone lsd "${GDRIVE_REMOTE}:" >/dev/null 2>&1 || die "rclone auth failed"

  log "step 3/8: check latest backup on Drive"
  local rpath; rpath="$(conf_remote_path)"
  rclone lsf "$rpath" --files-only 2>/dev/null | grep -qx 'fivem-latest.tar.gz' \
    || die "fivem-latest.tar.gz tidak ada di $rpath"

  log "step 4/8: install FXServer artifact (jika belum ada)"
  if [[ ! -x "$FXSERVER_DIR/run.sh" ]]; then
    "$SCRIPT_DIR/install-fxserver.sh" || die "install-fxserver failed"
  fi

  log "step 5/8: restore data + database"
  restore_data fivem-latest.tar.gz 1 || die "restore failed"

  log "step 6/8: permissions + systemd"
  chown -R fivem:fivem "$TXDATA_DIR" "$SERVER_DATA_DIR" 2>/dev/null || true
  systemctl daemon-reload
  systemctl enable --now fivem.service >/dev/null 2>&1 || true

  log "step 7/8: health validation"
  local i up=0
  for i in $(seq 1 "${FM_WAIT_TRIES:-45}"); do
    if systemctl is-active --quiet fivem.service && txadmin_http_ok; then up=1; break; fi
    sleep "${FM_WAIT_SLEEP:-2}"
  done
  local fail=0
  systemctl is-active --quiet fivem.service || { warn "fivem.service not active"; fail=1; }
  (( up )) || { warn "txAdmin HTTP not answering on 127.0.0.1:40120"; fail=1; }
  if [[ -n "${DB_NAME:-}" ]]; then db_ping || { warn "database ping failed"; fail=1; }; fi
  if (( fail )); then
    die "health check FAILED — DNS tidak diubah. Perbaiki lalu ulangi."
  fi
  log "health OK"

  log "step 8/8: cutover DNS"
  if (( cutover )); then
    dns_update
    local ip resolved
    ip="$(curl -4fsS -m 15 https://api.ipify.org || true)"
    sleep 5
    resolved="$(getent ahostsv4 "$CF_RECORD_NAME" | awk 'NR==1{print $1}' || true)"
    log "DNS ${CF_RECORD_NAME} resolves to ${resolved:-none} (this host ${ip})"
    [[ "$resolved" == "$ip" ]] || warn "DNS belum menunjuk ke IP ini (cache/propagasi) — cek lagi nanti"
  else
    log "cutover tidak diminta (pakai --cutover untuk update DNS). Server siap, DNS tidak diubah."
  fi
}

# ---------------------------------------------------------------- main
load_conf
validate_conf
case "${1:-help}" in
  status)        status ;;
  backup)        if [[ -x "$SCRIPT_DIR/backup.sh" ]]; then exec "$SCRIPT_DIR/backup.sh"; else exec /usr/local/sbin/fivem-backup; fi ;;
  restore)       restore_cmd ;;
  dns-update)    dns_update ;;
  migrate-check) migrate_check ;;
  migrate)       migrate "${2:-}" ;;
  healthcheck)   healthcheck ;;
  *) echo "Usage: fivem-manager {status|backup|restore|dns-update|migrate-check|migrate [--cutover]|healthcheck}" ;;
esac
