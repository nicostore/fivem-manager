#!/usr/bin/env bash
# tests/run-tests.sh — test suite lokal (mock rclone, tanpa VPS/Drive asli)
set -Eeuo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/../scripts"
TMPBASE="$(mktemp -d /tmp/fmtest.XXXXXX)"
trap 'rm -rf "$TMPBASE"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# --- fake rclone di PATH ---
BIN="$TMPBASE/bin"; mkdir -p "$BIN"
cat >"$BIN/rclone" <<EOF
#!/usr/bin/env bash
exec "$HERE/mock-rclone.sh" "\$@"
EOF
chmod +x "$BIN/rclone"
export PATH="$BIN:$PATH"
export MOCK_RCLONE_ROOT="$TMPBASE/drive"

# --- sandbox ---
SB="$TMPBASE/sb"
mkdir -p "$SB/opt/fivem/txData" "$SB/opt/fivem/server-data/resources/foo" "$SB/backups" "$SB/state"
printf 'txdata' >"$SB/opt/fivem/txData/playersDB.json"
printf 'ensure foo\n' >"$SB/opt/fivem/server-data/server.cfg"
printf 'fx_version "cerulean"\n' >"$SB/opt/fivem/server-data/resources/foo/fxmanifest.lua"
printf 'FBDB' >"$SB/fb.db"
sqlite3 "$SB/opt/fivem/txData/db.sqlite" 'CREATE TABLE t(a); INSERT INTO t VALUES(1);'

cat >"$SB/conf" <<EOF
FIVEM_ROOT="$SB/opt/fivem"
FXSERVER_DIR="$SB/opt/fivem/server"
TXDATA_DIR="$SB/opt/fivem/txData"
SERVER_DATA_DIR="$SB/opt/fivem/server-data"
BACKUP_DIR="$SB/backups"
STATE_DIR="$SB/state"
GDRIVE_REMOTE="gdrive"
GDRIVE_REMOTE_PATH="FiveM-Backups"
KEEP_LOCAL="1"
FB_DB="$SB/fb.db"
CF_TTL="120"
EOF
export FIVEM_MANAGER_CONF="$SB/conf"
export FM_WAIT_TRIES=1 FM_WAIT_SLEEP=0

REMOTE="$MOCK_RCLONE_ROOT/FiveM-Backups"

echo "== T1: backup sukses =="
if bash "$SRC/backup.sh" >/tmp/t1.log 2>&1; then ok "backup exit 0"; else bad "backup exit 0"; cat /tmp/t1.log; fi
check "latest ada di remote" "[[ -f '$REMOTE/fivem-latest.tar.gz' ]]"
check "sha256 remote cocok" "[[ \$(sha256sum '$REMOTE/fivem-latest.tar.gz' | awk '{print \$1}') == \$(awk '{print \$1}' '$REMOTE/fivem-latest.tar.gz.sha256') ]]"
tar -tzf "$REMOTE/fivem-latest.tar.gz" >"$TMPBASE/list.txt"
check "arsip memuat server.cfg" "grep -q 'server-data/server.cfg' '$TMPBASE/list.txt'"
check "arsip memuat sqlite online backup" "grep -qE 'fivem-manager-restore/sqlite/.*db.sqlite.backup' '$TMPBASE/list.txt'"
check "tidak ada path absolut di arsip" "! grep -q '^/' '$TMPBASE/list.txt'"
check "arsip memuat akun File Browser" "grep -q 'opt/fivem-manager-restore/filebrowser.db.bak' '$TMPBASE/list.txt'"

echo "== T2: retensi satu backup =="
sleep 1
bash "$SRC/backup.sh" >/tmp/t2.log 2>&1 || true
n=$(ls "$REMOTE" | wc -l)
check "remote hanya 2 file (latest + sha256)" "[[ $n -eq 2 ]]"

echo "== T3: upload terpotong =="
before="$(sha256sum "$REMOTE/fivem-latest.tar.gz" | awk '{print $1}')"
if MOCK_TRUNCATE=1 bash "$SRC/backup.sh" >/tmp/t3.log 2>&1; then bad "upload terpotong harusnya gagal"; else ok "upload terpotong ditolak"; fi
after="$(sha256sum "$REMOTE/fivem-latest.tar.gz" | awk '{print $1}')"
check "latest lama tidak berubah" "[[ '$before' == '$after' ]]"

echo "== T4: hash remote salah =="
if MOCK_BADHASH=1 bash "$SRC/backup.sh" >/tmp/t4.log 2>&1; then bad "hash salah harusnya gagal"; else ok "hash salah ditolak"; fi
after2="$(sha256sum "$REMOTE/fivem-latest.tar.gz" | awk '{print $1}')"
check "latest tetap utuh setelah hash salah" "[[ '$before' == '$after2' ]]"

echo "== T5: arsip dengan path traversal ditolak =="
evil="$TMPBASE/evil.tar.gz"
python3 - "$evil" <<'PY'
import sys, tarfile, io
p=sys.argv[1]
with tarfile.open(p,'w:gz') as t:
    for name in ('../evil','/etc/passwd','opt/fivem/txData/ok'):
        data=b'x'
        ti=tarfile.TarInfo(name); ti.size=len(data)
        t.addfile(ti, io.BytesIO(data))
PY
if ( export FIVEM_MANAGER_CONF="$SB/conf"; . "$SRC/lib.sh"; load_conf; validate_archive_paths "$evil" ) >/tmp/t5.log 2>&1; then
  bad "traversal harusnya ditolak"
else
  ok "traversal ditolak"
fi

echo "== T6: restore arsip rusak ditolak =="
cp "$REMOTE/fivem-latest.tar.gz" "$TMPBASE/tampered.tar.gz"
printf 'corrupt' >>"$TMPBASE/tampered.tar.gz"
cp "$TMPBASE/tampered.tar.gz" "$REMOTE/fivem-latest.tar.gz"
if printf 'RESTORE\n' | bash "$SRC/manager.sh" restore >/tmp/t6.log 2>&1; then
  bad "arsip rusak harusnya ditolak"
else
  ok "arsip rusak ditolak (checksum)"
fi
check "data asli tidak tersentuh" "[[ -f '$SB/opt/fivem/txData/playersDB.json' ]]"

echo "== T7: migrate tanpa backup menolak =="
export MOCK_RCLONE_ROOT="$TMPBASE/drive-empty"
if bash "$SRC/manager.sh" migrate >/tmp/t7.log 2>&1; then
  bad "migrate tanpa backup harusnya gagal"
else
  ok "migrate tanpa backup gagal (tanpa sentuh DNS)"
fi

echo "== T8: validasi config =="
sed 's/^CF_TTL=.*/CF_TTL="abc"/' "$SB/conf" >"$TMPBASE/conf.bad"
if ( export FIVEM_MANAGER_CONF="$TMPBASE/conf.bad"; . "$SRC/lib.sh"; load_conf; validate_conf ) >/tmp/t8.log 2>&1; then
  bad "CF_TTL non-numerik harusnya ditolak"
else
  ok "CF_TTL non-numerik ditolak"
fi

echo "== T9: nama file berisi '..' tetap boleh, '../' ditolak =="
okarc="$TMPBASE/dotdot-name.tar.gz"
python3 - "$okarc" "$SB" <<'PY'
import sys, tarfile, io, os
base=os.path.relpath(sys.argv[2]+'/opt/fivem/txData', '/')
with tarfile.open(sys.argv[1],'w:gz') as t:
    for name in (base+'/ped^head_whi..ytd',):
        d=b'x'; ti=tarfile.TarInfo(name); ti.size=len(d); t.addfile(ti, io.BytesIO(d))
PY
if ( export FIVEM_MANAGER_CONF="$SB/conf"; . "$SRC/lib.sh"; load_conf; validate_archive_paths "$okarc" ) >/tmp/t9.log 2>&1; then
  ok "nama file '..' diterima"
else
  bad "nama file '..' harusnya diterima"
fi
if ( export FIVEM_MANAGER_CONF="$SB/conf"; . "$SRC/lib.sh"; load_conf; validate_archive_paths "$evil" ) >/tmp/t9b.log 2>&1; then
  bad "traversal '../' harusnya ditolak"
else
  ok "traversal '../' ditolak"
fi

echo
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
