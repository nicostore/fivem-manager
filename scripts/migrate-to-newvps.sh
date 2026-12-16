#!/usr/bin/env bash
# migrate-to-newvps.sh — pindah seluruh stack FiveM Manager ke VPS baru dalam satu perintah.
# Dijalankan DI VPS LAMA (yang sedang jalan).
#
#   SSHPASS='sandi-root-baru' bash scripts/migrate-to-newvps.sh <NEW_IP> [--cutover]
#
# Env: SSHPASS (wajib, sandi root VPS baru), CF_API_TOKEN (untuk --cutover update A record)
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

[[ $EUID -eq 0 ]] || die "run as root"
NEW_IP="${1:?usage: migrate-to-newvps.sh <NEW_IP> [--cutover]}"; shift || true
CUTOVER=0; PORT=22
while [[ $# -gt 0 ]]; do
  case "$1" in
    --cutover) CUTOVER=1 ;;
    --port)    PORT="$2"; shift ;;
    *) die "arg tidak dikenal: $1" ;;
  esac
  shift
done
[[ -n "${SSHPASS:-}" ]] || die "SSHPASS env wajib (sandi root VPS baru)"
require_cmds ssh scp sshpass tar rclone curl
load_conf
[[ -f /etc/fivem-manager.conf ]] || die "/etc/fivem-manager.conf tidak ada"
[[ -f /root/.config/rclone/rclone.conf ]] || die "rclone.conf tidak ada (Drive belum diset)"

SSH=(sshpass -e ssh -o StrictHostKeyChecking=no -o PubkeyAuthentication=no -o PreferredAuthentications=password -o ConnectTimeout=25 -p "$PORT" "root@$NEW_IP")
SCP=(sshpass -e scp -o StrictHostKeyChecking=no -o PubkeyAuthentication=no -o PreferredAuthentications=password -P "$PORT")

log "step 1/6: backup terbaru ke Drive"
"$SCRIPT_DIR/backup.sh" || die "backup gagal — migrasi dibatalkan"

log "step 2/6: bungkus toolkit + secret"
B="$(mktemp -d)"; trap 'rm -rf "$B"' EXIT
tar czf "$B/toolkit.tar.gz" -C "$(dirname "$SCRIPT_DIR")" .
mkdir -p "$B/b"
cp /etc/fivem-manager.conf "$B/b/conf"
cp /root/.config/rclone/rclone.conf "$B/b/rclone.conf"
[[ -f /etc/fivem-dash/pass ]] && cp /etc/fivem-dash/pass "$B/b/dash_pass"
[[ -f /root/.cf_tunnel_fivem.token ]] && cp /root/.cf_tunnel_fivem.token "$B/b/tunnel.token"
[[ -f /var/lib/fivem-manager/filebrowser/filebrowser.db ]] && cp /var/lib/fivem-manager/filebrowser/filebrowser.db "$B/b/filebrowser.db"
cp "$SCRIPT_DIR/migrate-remote.sh" "$B/b/migrate-remote.sh"
tar czf "$B/bundle.tar.gz" -C "$B/b" .
chmod 600 "$B/bundle.tar.gz"

log "step 3/6: kirim ke VPS baru"
"${SCP[@]}" "$B/toolkit.tar.gz" "$B/bundle.tar.gz" "root@$NEW_IP:/root/" || die "scp gagal"

log "step 4/6: install base di VPS baru (systemd-run: aman kalau apt me-restart sshd)"
"${SSH[@]}" 'set -e; cd /root; rm -rf /root/fivem-manager; mkdir -p /root/fivem-manager; tar xzf toolkit.tar.gz -C /root/fivem-manager; rm -rf /root/.fm-migrate; mkdir -p /root/.fm-migrate; tar xzf bundle.tar.gz -C /root/.fm-migrate; systemd-run --unit=fivem-install --collect --property=Type=oneshot --property=StandardOutput=file:/root/install.log --property=StandardError=file:/root/install.log /bin/bash -c "NEEDRESTART_SUSPEND=1 bash /root/fivem-manager/scripts/install.sh --with-mariadb" >/dev/null 2>&1; echo started'

log "menunggu installer selesai (maks 15 menit)…"
ok=0
for i in $(seq 1 90); do
  sleep 10
  if "${SSH[@]}" 'grep -q "base install complete" /root/install.log 2>/dev/null' 2>/dev/null; then ok=1; break; fi
done
(( ok )) || { "${SSH[@]}" 'tail -20 /root/install.log' || true; die "installer tidak selesai"; }

log "step 5/6: restore data + (opsional) cutover DNS"
if (( CUTOVER )); then
  "${SSH[@]}" "CF_API_TOKEN='${CF_API_TOKEN:-}' bash /root/.fm-migrate/migrate-remote.sh --cutover" || die "migrate --cutover gagal"
else
  "${SSH[@]}" "bash /root/.fm-migrate/migrate-remote.sh" || die "migrate gagal"
fi

log "step 6/6: verifikasi"
"${SSH[@]}" 'systemctl is-active fivem filebrowser fivem-dash mariadb cloudflared 2>/dev/null; echo; curl -s -o /dev/null -w "txadmin local=%{http_code}\n" -m 10 http://127.0.0.1:40120/' || true

cat <<EOF

SELESAI.
  Panel : https://txadmin.nikonabena.my.id · https://files.nikonabena.my.id · https://fivem.nikonabena.my.id
  Game  : connect ${CF_RECORD_NAME:-play.nikonabena.my.id}:30120
  Cek   : fivem-manager healthcheck (di VPS baru)
EOF
