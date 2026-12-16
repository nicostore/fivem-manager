#!/usr/bin/env bash
# migrate-remote.sh — dijalankan DI VPS BARU oleh migrate-to-newvps.sh
# (jangan dipanggil langsung; asumsikan install.sh sudah selesai)
set -Eeuo pipefail
B=/root/.fm-migrate
CUTOVER=0; [[ "${1:-}" == "--cutover" ]] && CUTOVER=1

mkdir -p /root/.config/rclone
[[ -f "$B/rclone.conf" ]] && install -m 600 -o root -g root "$B/rclone.conf" /root/.config/rclone/rclone.conf
[[ -f "$B/dash_pass" ]] && install -m 600 -o root -g root "$B/dash_pass" /etc/fivem-dash/pass
[[ -f "$B/tunnel.token" ]] && install -m 600 -o root -g root "$B/tunnel.token" /root/.cf_tunnel_fivem.token

# File Browser: bawa DB lama supaya akun admin + pengaturan tidak berubah
if [[ -f "$B/filebrowser.db" ]]; then
  install -d -o fivem -g fivem -m 750 /var/lib/fivem-manager/filebrowser
  install -m 640 -o fivem -g fivem "$B/filebrowser.db" /var/lib/fivem-manager/filebrowser/filebrowser.db
  systemctl restart filebrowser 2>/dev/null || true
fi

# CF_* dari box lama; DB_* tetap milik box baru (sandi MariaDB beda)
python3 - <<'PY'
import re
old = dict(re.findall(r'^([A-Z_]+)="?([^"\n]*)"?$', open('/root/.fm-migrate/conf').read(), re.M))
p = '/etc/fivem-manager.conf'
s = open(p).read()
for k in ('CF_API_TOKEN', 'CF_ZONE_ID', 'CF_RECORD_NAME', 'CF_RECORD_ID', 'CF_TTL'):
    if old.get(k):
        s = re.sub(rf'^{k}=.*$', f'{k}="{old[k]}"', s, flags=re.M)
open(p, 'w').write(s)
print("CF_* merged:", {k: old.get(k) for k in ('CF_ZONE_ID', 'CF_RECORD_NAME', 'CF_RECORD_ID')})
PY

# cloudflared: panel domains (tunnel token sama -> DNS tidak perlu diubah)
if [[ -f /root/.cf_tunnel_fivem.token ]] && ! systemctl is-active --quiet cloudflared 2>/dev/null; then
  if ! command -v cloudflared >/dev/null 2>&1; then
    mkdir -p /usr/share/keyrings
    curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg -o /usr/share/keyrings/cloudflare-main.gpg
    echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main" >/etc/apt/sources.list.d/cloudflared.list
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq cloudflared >/dev/null
  fi
  cloudflared service install "$(cat /root/.cf_tunnel_fivem.token)" >/dev/null 2>&1 || true
fi

if (( CUTOVER )); then
  /usr/local/sbin/fivem-manager migrate --cutover
else
  /usr/local/sbin/fivem-manager migrate
fi

/usr/local/sbin/fivem-manager healthcheck
