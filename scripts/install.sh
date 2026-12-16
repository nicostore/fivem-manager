#!/usr/bin/env bash
# install.sh — pasang FiveM Manager v1.1 di Ubuntu 24.04 (idempotent)
# Opsi: --with-mariadb   pasang MariaDB server + buat database/user
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

[[ $EUID -eq 0 ]] || die "run as root: sudo bash scripts/install.sh"
# shellcheck disable=SC1091
. /etc/os-release
[[ "${ID:-}" == ubuntu && "${VERSION_ID:-}" == 24.04 ]] || die "installer targets Ubuntu 24.04"
[[ "$(uname -m)" == x86_64 ]] || die "installer supports x86_64 only"

WITH_MARIADB=0
for a in "$@"; do [[ "$a" == "--with-mariadb" ]] && WITH_MARIADB=1; done

# config mungkin belum ada pada run pertama -> pakai default
[[ -r "$CONF" ]] && load_conf
: "${FIVEM_ROOT:=/opt/fivem}"
: "${FXSERVER_DIR:=/opt/fivem/server}"
: "${TXDATA_DIR:=/opt/fivem/txData}"
: "${SERVER_DATA_DIR:=/opt/fivem/server-data}"
: "${BACKUP_DIR:=/var/backups/fivem-manager}"
: "${STATE_DIR:=/var/lib/fivem-manager}"

FILEBROWSER_VERSION="v2.63.23"
FILEBROWSER_URL="https://github.com/filebrowser/filebrowser/releases/download/${FILEBROWSER_VERSION}/linux-amd64-filebrowser.tar.gz"
FILEBROWSER_SHA256="b14db2bb8033caa3f80205eb6578b2ed0744ebd9e716b790bc4a9703ce909e88"

export DEBIAN_FRONTEND=noninteractive
log "installing packages"
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  ca-certificates curl wget xz-utils tar gzip unzip jq sqlite3 mariadb-client \
  rclone ufw openssl python3 fail2ban >/dev/null

# --- user & direktori ---
getent passwd fivem >/dev/null || useradd --system --create-home --home-dir /opt/fivem --shell /usr/sbin/nologin fivem
install -d -o fivem -g fivem "$FIVEM_ROOT" "$FXSERVER_DIR" "$TXDATA_DIR" "$SERVER_DATA_DIR"
install -d -o root -g root -m 700 "$BACKUP_DIR"
install -d -o root -g root -m 755 "$STATE_DIR"
install -d -o root -g root -m 750 /etc/fivem-manager

# --- config ---
if [[ ! -f /etc/fivem-manager.conf ]]; then
  install -m 600 "$SCRIPT_DIR/../config/fivem-manager.conf.example" /etc/fivem-manager.conf
  log "created /etc/fivem-manager.conf (mode 600)"
fi

# --- File Browser (pinned + checksum) ---
if [[ ! -x /usr/local/bin/filebrowser ]]; then
  tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
  log "installing File Browser ${FILEBROWSER_VERSION} (pinned, checksum-verified)"
  curl -fsSL --retry 3 -o "$tmp/fb.tar.gz" "$FILEBROWSER_URL" || die "File Browser download failed"
  echo "${FILEBROWSER_SHA256}  $tmp/fb.tar.gz" | sha256sum -c - >/dev/null || die "File Browser checksum mismatch"
  tar -xzf "$tmp/fb.tar.gz" -C "$tmp" filebrowser
  install -m 755 "$tmp/filebrowser" /usr/local/bin/filebrowser
  rm -rf "$tmp"; trap - EXIT
fi

# --- akun admin File Browser (sekali) ---
FB_DIR="/var/lib/fivem-manager/filebrowser"
install -d -o fivem -g fivem -m 750 "$FB_DIR"
FB_DB="$FB_DIR/filebrowser.db"
# migrasi DB dari lokasi lama (v1.1 awal) bila ada
if [[ -f /etc/fivem-manager/filebrowser.db && ! -f "$FB_DB" ]]; then
  mv -f /etc/fivem-manager/filebrowser.db "$FB_DB"
fi
if [[ ! -f "$FB_DB" ]]; then
  FB_PASS="$( (tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 20) || true )"
  ( umask 077
    filebrowser -d "$FB_DB" config init >/dev/null 2>&1
    filebrowser -d "$FB_DB" config set --address 127.0.0.1 --port 8080 --root "$FIVEM_ROOT" >/dev/null 2>&1
    filebrowser -d "$FB_DB" users add admin "$FB_PASS" --perm.admin >/dev/null 2>&1 )
  ( umask 077; printf 'USER=admin\nPASS=%s\n' "$FB_PASS" >/etc/fivem-manager/filebrowser-admin.txt )
  chown fivem:fivem "$FB_DB"
  chmod 640 "$FB_DB"
  chmod 600 /etc/fivem-manager/filebrowser-admin.txt
  echo "File Browser admin dibuat. Kredensial (sekali tampil): admin / $FB_PASS"
  echo "Simpan di /etc/fivem-manager/filebrowser-admin.txt (root-only). Ganti sandi setelah login pertama."
fi
chown -R fivem:fivem "$FIVEM_ROOT" "$FB_DIR"
chown fivem:fivem "$FB_DB" 2>/dev/null || true
chmod 640 "$FB_DB" 2>/dev/null || true

# --- MariaDB opsional ---
if (( WITH_MARIADB )); then
  log "installing MariaDB server"
  apt-get install -y -qq mariadb-server >/dev/null
  systemctl enable --now mariadb >/dev/null 2>&1
  if ! grep -q '^DB_NAME="' /etc/fivem-manager.conf || grep -q '^DB_NAME=""' /etc/fivem-manager.conf; then
    DBPASS="$( (tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 16) || true )"
    mariadb <<SQL
CREATE DATABASE IF NOT EXISTS fivem CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS 'fivem'@'localhost' IDENTIFIED BY '${DBPASS}';
ALTER USER 'fivem'@'localhost' IDENTIFIED BY '${DBPASS}';
GRANT ALL ON fivem.* TO 'fivem'@'localhost';
FLUSH PRIVILEGES;
SQL
    sed -i "s|^DB_USER=.*|DB_USER=\"fivem\"|; s|^DB_PASSWORD=.*|DB_PASSWORD=\"${DBPASS}\"|; s|^DB_NAME=.*|DB_NAME=\"fivem\"|" /etc/fivem-manager.conf
    log "MariaDB database 'fivem' + user dibuat; kredensial ditulis ke /etc/fivem-manager.conf"
  fi
fi

# --- systemd units ---
cat >/etc/systemd/system/fivem.service <<'UNIT'
[Unit]
Description=FXServer with txAdmin
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=fivem
Group=fivem
WorkingDirectory=/opt/fivem/server
Environment=TXHOST_GAME_NAME=fivem
Environment=TXHOST_DATA_PATH=/opt/fivem/txData
Environment=TXHOST_TXA_PORT=40120
Environment=TXHOST_INTERFACE=0.0.0.0
ExecStart=/opt/fivem/server/run.sh
Restart=on-failure
RestartSec=10
KillSignal=SIGINT
TimeoutStopSec=90
LimitNOFILE=65535
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ReadWritePaths=/opt/fivem

[Install]
WantedBy=multi-user.target
UNIT

cat >/etc/systemd/system/filebrowser.service <<'UNIT'
[Unit]
Description=File Browser for FiveM files (localhost only)
After=network.target

[Service]
User=fivem
Group=fivem
WorkingDirectory=/opt/fivem
ExecStart=/usr/local/bin/filebrowser -d /var/lib/fivem-manager/filebrowser/filebrowser.db
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ReadWritePaths=/opt/fivem /var/lib/fivem-manager/filebrowser

[Install]
WantedBy=multi-user.target
UNIT

cat >/etc/systemd/system/fivem-backup.service <<'UNIT'
[Unit]
Description=Backup FiveM and txAdmin to Google Drive
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/fivem-backup
UNIT

cat >/etc/systemd/system/fivem-backup.timer <<'UNIT'
[Unit]
Description=Run FiveM backup every 6 hours

[Timer]
OnCalendar=0/6:00
Persistent=true
RandomizedDelaySec=120

[Install]
WantedBy=timers.target
UNIT

cat >/etc/systemd/system/fivem-health.service <<'UNIT'
[Unit]
Description=FiveM health check

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/fivem-manager healthcheck
UNIT

cat >/etc/systemd/system/fivem-health.timer <<'UNIT'
[Unit]
Description=Run FiveM health check every 5 minutes

[Timer]
OnCalendar=*:0/5
Persistent=true

[Install]
WantedBy=timers.target
UNIT

# --- scripts ---
install -m 755 "$SCRIPT_DIR/backup.sh" /usr/local/sbin/fivem-backup
install -m 755 "$SCRIPT_DIR/manager.sh" /usr/local/sbin/fivem-manager
install -m 755 "$SCRIPT_DIR/install-fxserver.sh" /usr/local/sbin/fivem-install-fxserver
install -m 644 "$SCRIPT_DIR/lib.sh" /usr/local/sbin/lib.sh

# --- ufw: hanya port game + SSH (panel tetap localhost) ---
if command -v ufw >/dev/null 2>&1; then
  ufw allow 22/tcp >/dev/null 2>&1 || true
  ufw allow 30120/tcp >/dev/null 2>&1 || true
  ufw allow 30120/udp >/dev/null 2>&1 || true
  ufw default deny incoming >/dev/null 2>&1 || true
  ufw default allow outgoing >/dev/null 2>&1 || true
  ufw --force enable >/dev/null 2>&1 || true
fi


# --- dashboard (login-gated status + kredensial) ---
if [[ -f "$SCRIPT_DIR/../dashboard/dash.py" ]]; then
  install -d -o root -g root -m 755 /opt/fivem-dash
  install -m 755 "$SCRIPT_DIR/../dashboard/dash.py" /opt/fivem-dash/dash.py
  install -d -o root -g root -m 700 /etc/fivem-dash
  if [[ ! -f /etc/fivem-dash/pass ]]; then
    DPASS="$( (tr -dc 'a-z0-9' </dev/urandom 2>/dev/null | head -c 10) || true )"
    ( umask 077; printf '%s\n' "$DPASS" >/etc/fivem-dash/pass )
    echo "Dashboard pass dibuat (sekali tampil): $DPASS"
  fi
  chmod 600 /etc/fivem-dash/pass
  cat >/etc/systemd/system/fivem-dash.service <<'UNIT'
[Unit]
Description=FiveM status dashboard
After=network.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 /opt/fivem-dash/dash.py
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full

[Install]
WantedBy=multi-user.target
UNIT
  systemctl enable --now fivem-dash.service >/dev/null 2>&1 || true
fi

systemctl enable fail2ban >/dev/null 2>&1 || true
systemctl start fail2ban >/dev/null 2>&1 || true

systemctl daemon-reload
systemctl enable filebrowser.service fivem.service >/dev/null 2>&1 || true
systemctl enable --now fivem-backup.timer fivem-health.timer >/dev/null 2>&1 || true
systemctl start filebrowser.service >/dev/null 2>&1 || true

log "base install complete"
cat <<EOF

============================================================
 SELESAI - base terpasang:
   - user fivem, data di /opt/fivem
   - File Browser  127.0.0.1:8080  (akun di /etc/fivem-manager/filebrowser-admin.txt)
   - MariaDB       db "fivem"      (kredensial di /etc/fivem-manager.conf)
   - Dashboard     127.0.0.1:8090  (sandi di /etc/fivem-dash/pass)
   - UFW 22/tcp + 30120/tcp+udp, fail2ban, timer backup + healthcheck
============================================================

 YANG MASIH PERLU DISIAPIN:
   [ ] FXServer artifact : bash $SCRIPT_DIR/install-fxserver.sh
   [ ] Google Drive      : rclone config   (remote harus bernama "gdrive")
                           lalu: /usr/local/sbin/fivem-manager backup
   [ ] Panel domain      : cloudflared service install <token-tunnel>
   [ ] Game domain       : A record  play.<domain> -> IP VPS ini  (DNS-only)
   [ ] txAdmin           : buka panel, register PIN, isi Cfx.re license key

 Tanpa domain (sementara): tunnel SSH
   ssh -L 40120:127.0.0.1:40120 -L 8080:127.0.0.1:8080 -L 8090:127.0.0.1:8090 root@<IP>
EOF
