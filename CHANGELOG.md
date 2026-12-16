# CHANGELOG

## v1.1 — 2026-12-16

Perbaikan berdasarkan `AUDIT-REPORT.md` (v1.0 dinilai belum aman untuk produksi).

### Critical
- **C1 single-backup retention** — Drive kini hanya menyimpan `fivem-latest.tar.gz`
  + `.sha256`. Arsip bertimestamp lama dihapus **setelah** backup baru terverifikasi.
- **C2 verifikasi upload** — ukuran remote + MD5 dari provider (fallback download-balik
  + SHA-256) + `tar -tzf` lokal + cek isi `.sha256` remote. Gagal = `fivem-latest`
  lama tidak disentuh.
- **C3 migrasi otomatis** — `fivem-manager migrate [--cutover]`: validasi config →
  cek rclone → cek backup → pasang artifact → restore → permission/systemd → start →
  health gate (service, txAdmin HTTP, DB) → DNS hanya kalau sehat.

### High
- **H1** File Browser dipin `v2.63.23`, diunduh dari rilis GitHub, SHA-256 diverifikasi
  (bukan `curl | bash`).
- **H2** `tar --warning=no-file-changed`; exit code 1 ("file changed") ditoleransi,
  exit ≥2 tetap gagal.
- **H3** Akun admin File Browser dibuat otomatis dengan sandi acak 20 char, disimpan
  di `/etc/fivem-manager/filebrowser-admin.txt` (600), ditampilkan sekali.
- **H4** Restore: verifikasi checksum, validasi path, import SQL otomatis, restart
  service, laporan, pembersihan file sementara.
- **H5** `install-fxserver.sh` membatasi URL ke allowlist host resmi Cfx.re dan
  memeriksa host setelah redirect.

### Medium
- **M1** UFW dikonfigurasi installer: default deny incoming, allow 22/tcp,
  30120/tcp, 30120/udp. Panel tidak dibuka.
- **M2** Timer backup + timer health di-enable installer.
- **M3** Cek ruang disk sebelum backup (butuh ± 2× ukuran data + 256 MB).
- **M4** `healthcheck` (timer 5 menit) + `status`: service, txAdmin HTTP, DB, disk,
  umur backup, DNS vs IP.
- **M5** `flock` pada lock file; timestamp `%Y%m%dT%H%M%SZ-<pid>`.
- **M6** `install.sh --with-mariadb`: pasang MariaDB server, buat db/user `fivem`,
  tulis kredensial ke config (600).
- **M7** Panel tetap localhost; akses lewat SSH tunnel. Tidak ada reverse proxy publik
  di v1.1 (didokumentasikan di README).

### Low
- **L1** Direktori tak terpakai (`/opt/fivem-manager`, `/opt/fivem/restore`) dihapus
  dari desain; state di `/var/lib/fivem-manager`, work dir di `BACKUP_DIR`.
- **L2** Direktori restore sementara dibersihkan; dump SQL tanpa DB dikonfigurasi
  ditaruh di `/root/fivem-manager-restore/mysql/` mode 600.
- **L3** `validate_conf` memeriksa path absolut, `..`, karakter, numerik, rentang.
- **L4** Test suite `tests/run-tests.sh` (16 assertion, mock rclone) + CHANGELOG.
- **L5** Keterbatasan checksum artifact Cfx.re didokumentasikan di README dan output
  installer.

### Bug tambahan yang ditemukan saat menulis v1.1
- `tar --transform='s,^,opt/fivem-manager-restore/,'` di v1.0 **ikut** mengubah path
  `opt/fivem/txData` → arsip v1.0 menaruh data di `opt/fivem-manager-restore/opt/fivem/...`
  sehingga restore tidak pernah menaruh file di tempat yang benar. v1.1 memakai
  transform terarah (`^sqlite`, `^mysql`) dan punya test yang memeriksa isi arsip.

### Yang belum dibuktikan live
- Upload/verifikasi ke Google Drive asli (butuh OAuth pemilik).
- Update DNS Cloudflare asli (butuh API token pemilik).
- Health gate dengan FXServer benar-benar jalan (butuh license key Cfx.re).

## v1.1.1 — 2026-12-16

- **Fix `TXHOST_INTERFACE`**: txAdmin memakai `txHostConfig.netInterface` sebagai
  `localAddress` untuk semua request `got` (lihat `core/lib/got.ts`). Dengan
  `TXHOST_INTERFACE=127.0.0.1`, outbound ke GitHub gagal
  `Recipe download error: connect EINVAL 185.199.109.133:443 - Local (127.0.0.1:…)`.
  Unit kini memakai `TXHOST_INTERFACE=0.0.0.0`; paparan publik tetap dicegah UFW
  (40120 tidak di-allow) dan akses lewat Cloudflare Tunnel.
- Dashboard monitoring (`dashboard/dash.py`, `fivem-dash.service`) + domain
  `fivem.nikonabena.my.id`.
- README bagian 11 (tunnel) & 12 (dashboard).

## v1.1.2 — 2026-12-16

- **Backup gagal diam-diam**: `sqlite3` dipanggil pada `*.db` milik cache FiveM
  (`resource.rpf.db`, bukan SQLite) -> `Error: file is not a database`, service exit 1.
  Sekarang dicek magic header `SQLite format 3` dulu; cache dikecualikan dari arsip.
- Arsip kini memuat data Qbox nyata (txData/<base> termasuk resources, `admins.json`,
  `server.cfg` berisi license key, dump MariaDB) — 7.65 GB / 22k entry.
- Timer backup default `0/6:00` (6 jam), bukan hourly: backup 7.65 GB butuh ~18 menit.
- `migrate-remote.sh` ikut membawa `CF_API_TOKEN`; `CF_API_TOKEN` boleh disimpan di
  `/etc/fivem-manager.conf` (600) supaya cutover jalan tanpa env.
- Test: assertion arsip tidak lagi pakai `tar | grep -q` di bawah `pipefail`.
