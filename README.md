# FiveM Manager v1.1 (Ubuntu 24.04)

## Quick start (VPS Ubuntu 24.04, root)

```bash
# install base + MariaDB + File Browser + dashboard + timer backup
bash <(curl -fsSL https://raw.githubusercontent.com/nicostore/fivem-manager/main/bootstrap.sh) --with-mariadb

# FXServer artifact resmi
sudo bash /root/fivem-manager/scripts/install-fxserver.sh

# backup: remote rclone harus bernama "gdrive"
sudo rclone config
sudo /usr/local/sbin/fivem-manager backup
```

Pindah VPS (dari box lama, satu perintah):

```bash
SSHPASS='sandi-root-baru' CF_API_TOKEN='***' \
  bash /root/fivem-manager/scripts/migrate-to-newvps.sh <IP_BARU> --cutover
```


Toolkit pengelolaan VPS FiveM: FXServer + txAdmin, File Browser (localhost),
backup berkala (default tiap 6 jam) ke Google Drive dengan **retensi satu backup terbaru**, restore,
dan migrasi VPS dengan health gate sebelum DNS diubah.

## Perubahan dari v1.0 (ringkas)

Lihat `CHANGELOG.md` untuk daftar lengkap. Yang penting:

- Backup: staging → verifikasi (ukuran + hash + `tar -tzf`) → promosi → baru hapus lama.
  Kalau gagal, `fivem-latest.tar.gz` lama tidak disentuh.
- `fivem-manager migrate` benar-benar ada, dengan health gate.
- File Browser dipin (`v2.63.23`) + verifikasi SHA-256, akun admin dibuat otomatis.
- Restore: verifikasi checksum, tolak path traversal, import SQL otomatis, restart service.
- UFW diatur otomatis (22/tcp, 30120 tcp+udp); panel tetap localhost.


## Provision penuh (VPS baru, semua otomatis)

Kalau punya backup di Drive + token Cloudflare, satu perintah mengerjakan semuanya
(base, MariaDB, File Browser, dashboard, FXServer artifact, rclone, cloudflared, DNS A
record, restore backup terakhir):

```bash
FM_RCLONE_B64="$(base64 -w0 ~/.config/rclone/rclone.conf)" \
FM_TUNNEL_TOKEN="<token cloudflared>" \
FM_CF_TOKEN="<cloudflare api token>" \
FM_DASH_PASS="sandi-dashboard" \
FM_DOMAIN="nikonabena.my.id" FM_GAME_SUB="play" \
bash <(curl -fsSL https://raw.githubusercontent.com/nicostore/fivem-manager/main/scripts/provision.sh)
```

Env opsional: kalau kosong, langkahnya dilewati dan dilaporkan di output.

## 1. Instal

```bash
sudo bash scripts/install.sh                 # tanpa database
sudo bash scripts/install.sh --with-mariadb  # + MariaDB server (db & user "fivem")
```

Installer: user `fivem`, `/opt/fivem`, File Browser (pinned+checksum), unit systemd,
timer backup + health, UFW, fail2ban.

## 2. FXServer

```bash
sudo bash scripts/install-fxserver.sh      # ambil artifact "recommended" resmi
sudo systemctl enable --now fivem
```

Hanya host resmi yang diizinkan: `runtime.fivem.net`, `cfx-downloads.akamaized.net`,
`download.cfx.re`. Upstream tidak menerbitkan checksum per-artifact — integritas dicek
dengan `tar -tf` saja (keterbatasan yang didokumentasikan, bukan dikarang).

License key Cfx.re dimasukkan sendiri di txAdmin (atau `server.cfg`), bukan lewat chat.

## 3. Panel (localhost + SSH tunnel)

txAdmin `127.0.0.1:40120`, File Browser `127.0.0.1:8080`. Tidak dibuka ke internet.

```bash
ssh -L 40120:127.0.0.1:40120 -L 8080:127.0.0.1:8080 root@IP
```

Kredensial admin File Browser ada di `/etc/fivem-manager/filebrowser-admin.txt` (600).
Ganti sandi setelah login pertama.

## 4. Konfigurasi

`/etc/fivem-manager.conf` (600). Semua nilai divalidasi (`validate_conf`).
Google Drive: `sudo rclone config` → remote bernama `gdrive`.

## 5. Backup

```bash
sudo systemctl enable --now fivem-backup.timer
sudo /usr/local/sbin/fivem-manager backup
```

Urutan: arsip lokal → sha256 → `tar -tzf` → upload staging → verifikasi ukuran+MD5
(fallback download-balik) → `moveto` ke `fivem-latest.tar.gz` → verifikasi lagi →
hapus arsip lama. Drive hanya menyimpan **satu** backup. Ada `flock`, cek disk,
timestamp unik, trap cleanup.

Crash di tengah: `fivem-latest.tar.gz` lama utuh; staging yatim dibersihkan run
berikutnya setelah 6 jam.

## 6. Restore

```bash
sudo /usr/local/sbin/fivem-manager restore
```

Verifikasi checksum → tolak path traversal → simpan data lama sebagai
`*.pre-restore.<stamp>` → ekstrak → restore SQLite → import SQL (kalau `DB_NAME` diisi)
→ chown → start service → tunggu txAdmin HTTP.

## 7. Migrasi

**Satu perintah (dari VPS lama):**

```bash
SSHPASS='sandi-root-vps-baru' CF_API_TOKEN='<token>' \
  bash scripts/migrate-to-newvps.sh <IP_BARU> --cutover
```

Langkahnya: backup segar ke Drive → bungkus toolkit + secret (conf, rclone, dash pass,
tunnel token) → scp → `install.sh --with-mariadb` di box baru (lewat `systemd-run`, aman
kalau apt me-restart sshd) → `migrate-remote.sh` (restore secret, merge CF_*, pasang
cloudflared, restore data, health gate) → cutover A record → verifikasi.

**Manual di VPS baru** (kalau tidak pakai skrip di atas): `install.sh --with-mariadb`,
salin `rclone.conf`, lalu:

```bash
sudo /usr/local/sbin/fivem-manager migrate            # siapkan + health check, DNS tetap
sudo /usr/local/sbin/fivem-manager migrate --cutover   # + update DNS A record
```

Health gate: `fivem.service` active, txAdmin HTTP 200, DB ping (kalau dikonfigurasi).
**DNS tidak diubah kalau health gagal.** DNS-only (`proxied:false`). Sesi pemain aktif
tidak ikut pindah — mereka harus reconnect; propagasi/cache DNS tidak instan.

## 8. Monitoring

```bash
fivem-manager status
fivem-manager healthcheck   # timer tiap 5 menit
```

Cek: service, txAdmin HTTP, DB, disk, umur backup, DNS vs IP.

## 9. Rollback

Data lama ada di `*.pre-restore.<stamp>`. Rollback manual:

```bash
systemctl stop fivem
mv /opt/fivem/txData /opt/fivem/txData.bad
mv /opt/fivem/txData.pre-restore.<stamp> /opt/fivem/txData
systemctl start fivem
```

## 10. Test

```bash
bash tests/run-tests.sh
```

16 assertion lokal dengan `rclone` tiruan: retensi satu backup, upload terpotong,
hash salah, path traversal, restore arsip rusak, migrate tanpa backup, validasi config.
Tes ini **bukan** bukti live — bukti live ada di laporan deploy.

## Troubleshooting

- `rclone remote not configured` → `rclone config`, remote harus bernama `gdrive`.
- `txAdmin HTTP FAIL` → `journalctl -u fivem -n 50`; pastikan artifact terpasang
  (`/opt/fivem/server/run.sh`) dan `TXHOST_DATA_PATH` benar.
- Backup skip → cek `journalctl -u fivem-backup -n 50` (lock, disk, remote).
- `Access denied for user 'root'@'localhost'` → MariaDB root pakai unix_socket;
  pakai user `fivem` yang dibuat installer.
- UFW: `ufw status` harus 22/tcp, 30120/tcp, 30120/udp.

## 11. Akses lewat domain (Cloudflare Tunnel)

Panel tidak dibuka ke internet; akses lewat tunnel Cloudflare:

- `txadmin.nikonabena.my.id` -> `http://127.0.0.1:40120` (txAdmin)
- `files.nikonabena.my.id`   -> `http://127.0.0.1:8080`  (File Browser)

Tunnel: `fivem-panel` (`0dee1153-9455-4912-9d6a-6fc9a86a618a`), ingress diatur
lewat API (remote-managed), konektor di VPS:

```bash
cloudflared service install "$(cat /root/.cf_tunnel_fivem.token)"
```

Dengan mode tunnel, pindah VPS **tidak perlu ubah DNS**: cukup pasang cloudflared
dengan token yang sama di box baru (`cloudflared service install <token>`), DNS
tetap CNAME ke tunnel. `fivem-manager migrate --cutover` (update A record) hanya
relevan kalau tidak memakai tunnel.

## 12. Dashboard monitoring

`https://fivem.nikonabena.my.id` — satu halaman untuk pantau server + tombol langsung
ke txAdmin & File Manager.

- Service: `fivem-dash.service` (`/opt/fivem-dash/dash.py`, stdlib Python, bind 127.0.0.1:8090)
- Endpoint: `/` (HTML, auto-refresh 10s) dan `/api/status` (JSON)
- Data: status game server (`:30120/info.json` + `/players.json`), txAdmin HTTP,
  File Browser HTTP, backup terakhir (`/var/lib/fivem-manager/last-backup`), load, RAM, disk
- Ingress tunnel: `fivem.nikonabena.my.id` -> `127.0.0.1:8090`

Dashboard sekarang **dibalik login** (`/etc/fivem-dash/pass`, 600) karena menampilkan
kredensial: txAdmin username, File Browser user+pass, database user+pass+nama, dan
alamat connect. Cookie sesi HttpOnly, TTL 7 hari, endpoint `/api/status` & `/api/creds`
menolak `401` tanpa sesi.

Ganti sandi dashboard: `echo 'sandi-baru' > /etc/fivem-dash/pass` (tanpa restart).

## 13. Connect lewat domain

`play.nikonabena.my.id` -> A record `152.42.208.0` (**DNS-only / grey cloud** — Cloudflare
proxy tidak meneruskan UDP game). Pemain cukup:

```
connect play.nikonabena.my.id:30120
```

atau link `fivem://connect/play.nikonabena.my.id:30120` (tombol "Connect FiveM" di dashboard).

Ganti VPS: update A record `play` ke IP baru + `cloudflared service install <token>` di box
baru; pemain tidak perlu tahu apa-apa. Catatan: DNS publik, jadi IP tetap bisa di-resolve
siapa pun yang mengecek — yang hilang cuma kebutuhan pemain mengetik IP.

## Setup sendiri di VPS baru (tanpa Hermes)

1. Di laptop/PC yang ada browser, install rclone lalu ambil token Google Drive:

```bash
rclone authorize "drive"
# browser terbuka -> login akun yang punya folder FiveM-Backups
# salin JSON token yang muncul di terminal
```

2. Di VPS baru (root):

```bash
FM_RCLONE_TOKEN='{"access_token":"...","refresh_token":"...","expiry":"..."}' \
bash <(curl -fsSL https://raw.githubusercontent.com/nicostore/fivem-manager/main/scripts/provision.sh)
```

`provision.sh` lalu: install base + MariaDB + dashboard, bikin remote `gdrive`,
ambil `.fm-config.tar.gz` dari Drive (token Cloudflare, token tunnel, sandi dashboard),
install FXServer, cloudflared, update DNS `play`, dan restore backup terakhir.

Catatan: rclone Google Drive tidak punya alur device-code (`google.com/device`);
yang ada OAuth browser lewat `rclone authorize` / `rclone config`.
