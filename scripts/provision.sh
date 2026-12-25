#!/usr/bin/env bash
# provision.sh — VPS FiveM baru -> siap pakai dalam satu perintah (base + FXServer + Drive
# + Cloudflare Tunnel + DNS + restore backup terakhir).
#
# Jalankan di VPS BARU sebagai root:
#   FM_RCLONE_B64='...' FM_TUNNEL_TOKEN='...' FM_CF_TOKEN='...' \
#   FM_DOMAIN='nikonabena.my.id' FM_GAME_SUB='play' \
#   bash <(curl -fsSL https://raw.githubusercontent.com/nicostore/fivem-manager/main/scripts/provision.sh)
#
# Semua env opsional: kalau kosong, langkahnya dilewati dengan pesan jelas.
set -Eeuo pipefail
REPO="${FM_REPO:-https://github.com/nicostore/fivem-manager.git}"
DIR="${FM_DIR:-/root/fivem-manager}"
DOMAIN="${FM_DOMAIN:-nikonabena.my.id}"
GAME_SUB="${FM_GAME_SUB:-play}"
export NEEDRESTART_SUSPEND=1

[[ $EUID -eq 0 ]] || { echo "ERROR: jalankan sebagai root"; exit 1; }
log() { printf '[%s] %s\n' "$(date -u +%FT%TZ)" "$*"; }

# --- 1. repo + base install -------------------------------------------------
if ! command -v git >/dev/null 2>&1; then
  apt-get update -qq; apt-get install -y -qq git >/dev/null
fi
if [[ -d "$DIR/.git" ]]; then
  git -C "$DIR" pull --ff-only -q
elif [[ -d "$DIR" ]]; then
  rm -rf "$DIR.tmp"; git clone --depth 1 -q "$REPO" "$DIR.tmp"; rm -rf "$DIR"; mv "$DIR.tmp" "$DIR"
else
  git clone --depth 1 -q "$REPO" "$DIR"
fi

log "step 1/7: base install (paket, File Browser, MariaDB, dashboard, timer)"
bash "$DIR/scripts/install.sh" --with-mariadb >/root/fm-install.log 2>&1 || {
  tail -30 /root/fm-install.log; echo "ERROR: install.sh gagal"; exit 1; }
grep -E "base install complete" /root/fm-install.log >/dev/null || { tail -20 /root/fm-install.log; exit 1; }

# --- 2. rclone + kredensial (env atau Drive) --------------------------------
if [[ -n "${FM_RCLONE_B64:-}" ]]; then
  log "step 2/7: tulis rclone.conf dari env"
  mkdir -p /root/.config/rclone
  ( umask 077; printf '%s' "$FM_RCLONE_B64" | base64 -d >/root/.config/rclone/rclone.conf )
  chmod 600 /root/.config/rclone/rclone.conf
fi

if ! rclone listremotes 2>/dev/null | grep -q '^gdrive:' && [[ -n "${FM_RCLONE_TOKEN:-}" ]]; then
  log "step 2/7: buat remote gdrive dari FM_RCLONE_TOKEN"
  _rc=(config create gdrive drive scope drive token "$FM_RCLONE_TOKEN")
  [[ -n "${FM_RCLONE_CLIENT_ID:-}" ]] && _rc+=(client_id "$FM_RCLONE_CLIENT_ID")
  [[ -n "${FM_RCLONE_CLIENT_SECRET:-}" ]] && _rc+=(client_secret "$FM_RCLONE_CLIENT_SECRET")
  rclone "${_rc[@]}" --non-interactive >/dev/null 2>&1 || log "gagal membuat remote dari token"
  rclone lsd gdrive: >/dev/null 2>&1 || log "PERINGATAN: gdrive remote belum bisa dipakai (token/client_id tidak cocok?) — coba: rclone config reconnect gdrive:"
fi

if ! rclone listremotes 2>/dev/null | grep -q '^gdrive:'; then
  if [[ -t 0 ]]; then
    log "step 2/7: belum ada remote gdrive — login Google sekarang (rclone config)"
    rclone config || true
  else
    log "step 2/7: belum ada remote gdrive (bukan terminal interaktif) — lewati"
  fi
fi

# konfigurasi lain (CF, tunnel, dash) diambil dari Drive kalau ada
if rclone listremotes 2>/dev/null | grep -q '^gdrive:'; then
  tmpc="$(mktemp -d)"
  if timeout 60 rclone copyto gdrive:FiveM-Backups/.fm-config.tar.gz "$tmpc/c.tgz" 2>/dev/null; then
    tar xzf "$tmpc/c.tgz" -C "$tmpc" 2>/dev/null || true
    [[ -z "${FM_CF_TOKEN:-}" && -s "$tmpc/cf_token" ]] && FM_CF_TOKEN="$(cat "$tmpc/cf_token")"
    [[ -z "${FM_TUNNEL_TOKEN:-}" && -s "$tmpc/tunnel_token" ]] && FM_TUNNEL_TOKEN="$(cat "$tmpc/tunnel_token")"
    [[ -z "${FM_DASH_PASS:-}" && -s "$tmpc/dash_pass" ]] && FM_DASH_PASS="$(cat "$tmpc/dash_pass")"
    log "konfigurasi dari Drive: cf=$([[ -n ${FM_CF_TOKEN:-} ]] && echo ada || echo tidak) tunnel=$([[ -n ${FM_TUNNEL_TOKEN:-} ]] && echo ada || echo tidak) dash=$([[ -n ${FM_DASH_PASS:-} ]] && echo ada || echo tidak)"
  fi
  rm -rf "$tmpc"
fi

# sandi dashboard
if [[ -n "${FM_DASH_PASS:-}" ]]; then
  install -d -m 700 /etc/fivem-dash
  ( umask 077; printf '%s\n' "$FM_DASH_PASS" >/etc/fivem-dash/pass )
  chmod 600 /etc/fivem-dash/pass
  log "sandi dashboard diset"
fi

# --- 3. FXServer artifact ---------------------------------------------------
log "step 3/7: FXServer artifact resmi"
if [[ ! -x /opt/fivem/server/run.sh ]]; then
  bash "$DIR/scripts/install-fxserver.sh" || { echo "ERROR: install-fxserver gagal"; exit 1; }
fi

# --- 4. Cloudflare Tunnel (panel domains) ----------------------------------
if [[ -n "${FM_TUNNEL_TOKEN:-}" ]]; then
  log "step 4/7: cloudflared + tunnel token"
  if ! command -v cloudflared >/dev/null 2>&1; then
    mkdir -p /usr/share/keyrings
    curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg -o /usr/share/keyrings/cloudflare-main.gpg
    echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main" >/etc/apt/sources.list.d/cloudflared.list
    apt-get update -qq; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq cloudflared >/dev/null
  fi
  cloudflared service install "$FM_TUNNEL_TOKEN" >/dev/null 2>&1 || true
  systemctl enable --now cloudflared >/dev/null 2>&1 || true
else
  log "step 4/7: FM_TUNNEL_TOKEN kosong -> lewati (panel via SSH tunnel)"
fi

# --- 5. DNS game (A record -> IP VPS ini) ----------------------------------
if [[ -n "${FM_CF_TOKEN:-}" ]]; then
  log "step 5/7: DNS $GAME_SUB.$DOMAIN -> IP VPS ini (DNS-only)"
  IP="$(curl -4fsS -m 15 https://api.ipify.org)"
  ZONE_ID="${FM_CF_ZONE:-$(curl -fsS -m 15 "https://api.cloudflare.com/client/v4/zones?name=$DOMAIN" \
    -H "Authorization: Bearer $FM_CF_TOKEN" | jq -r '.result[0].id // empty')}"
  [[ -n "$ZONE_ID" && "$ZONE_ID" != "null" ]] || { echo "ERROR: zone $DOMAIN tidak ditemukan"; exit 1; }
  REC_ID="$(curl -fsS -m 15 "https://api.cloudflare.com/client/v4/zones/$ZONE_ID/dns_records?name=$GAME_SUB.$DOMAIN" \
    -H "Authorization: Bearer $FM_CF_TOKEN" | jq -r '.result[0].id // empty')"
  if [[ -n "$REC_ID" && "$REC_ID" != "null" ]]; then
    curl -fsS -m 20 -X PUT "https://api.cloudflare.com/client/v4/zones/$ZONE_ID/dns_records/$REC_ID" \
      -H "Authorization: Bearer $FM_CF_TOKEN" -H 'Content-Type: application/json' \
      -d "{\"type\":\"A\",\"name\":\"$GAME_SUB.$DOMAIN\",\"content\":\"$IP\",\"ttl\":120,\"proxied\":false}" >/dev/null
    log "DNS update: $GAME_SUB.$DOMAIN -> $IP"
  else
    curl -fsS -m 20 -X POST "https://api.cloudflare.com/client/v4/zones/$ZONE_ID/dns_records" \
      -H "Authorization: Bearer $FM_CF_TOKEN" -H 'Content-Type: application/json' \
      -d "{\"type\":\"A\",\"name\":\"$GAME_SUB.$DOMAIN\",\"content\":\"$IP\",\"ttl\":120,\"proxied\":false}" >/dev/null
    log "DNS create: $GAME_SUB.$DOMAIN -> $IP"
  fi
  # simpan untuk cutover berikutnya
  sed -i "s|^CF_ZONE_ID=.*|CF_ZONE_ID=\"$ZONE_ID\"|; s|^CF_RECORD_NAME=.*|CF_RECORD_NAME=\"$GAME_SUB.$DOMAIN\"|" /etc/fivem-manager.conf
  sed -i "s|^CF_API_TOKEN=.*|CF_API_TOKEN=\"$FM_CF_TOKEN\"|" /etc/fivem-manager.conf
else
  log "step 5/7: FM_CF_TOKEN kosong -> lewati DNS"
fi

# --- 6. restore backup terakhir dari Drive ---------------------------------
if rclone listremotes 2>/dev/null | grep -q '^gdrive:' && \
   rclone lsf gdrive:FiveM-Backups --files-only 2>/dev/null | grep -qx 'fivem-latest.tar.gz'; then
  log "step 6/7: restore backup terakhir dari Drive"
  /usr/local/sbin/fivem-manager migrate || { echo "ERROR: migrate/restore gagal"; exit 1; }
else
  log "step 6/7: tidak ada backup di gdrive:FiveM-Backups -> lewati restore"
fi

# --- 7. verifikasi ---------------------------------------------------------
log "step 7/7: verifikasi"
systemctl is-active fivem filebrowser fivem-dash mariadb cloudflared 2>/dev/null || true
curl -s -o /dev/null -w "txAdmin local = %{http_code}\n" -m 10 http://127.0.0.1:40120/ || true

FBUSER="$(sed -n 's/^USER=//p' /etc/fivem-manager/filebrowser-admin.txt 2>/dev/null || true)"
FBPASS="$(sed -n 's/^PASS=//p' /etc/fivem-manager/filebrowser-admin.txt 2>/dev/null || true)"

cat <<EOF

============================================================
 SELESAI
   Panel   : https://txadmin.$DOMAIN  https://files.$DOMAIN  https://fivem.$DOMAIN
   Game    : connect $GAME_SUB.$DOMAIN:30120
   Sandi panel dashboard : /etc/fivem-dash/pass
   File Browser          : ${FBUSER:-admin} / ${FBPASS:-lihat /etc/fivem-manager/filebrowser-admin.txt}
   Kredensial panel      : buka dashboard -> kartu "Kredensial login"
============================================================
EOF
