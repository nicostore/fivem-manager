#!/usr/bin/env python3
"""FiveM dashboard + kredensial (dibalik login). Stdlib only, 127.0.0.1:8090."""
import fcntl, json, os, re, secrets, socket, subprocess, time, urllib.request
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("DASH_PORT", "8090"))
STATE = os.environ.get("FM_STATE_DIR", "/var/lib/fivem-manager")
PASS_FILE = os.environ.get("DASH_PASS_FILE", "/etc/fivem-dash/pass")
FM_CONF = os.environ.get("FM_CONF", "/etc/fivem-manager.conf")
FB_CREDS = os.environ.get("FB_CREDS", "/etc/fivem-manager/filebrowser-admin.txt")
ADMINS = os.environ.get("ADMINS_JSON", "/opt/fivem/txData/admins.json")
FIVEM = os.environ.get("FIVEM_PORT", "30120")
TXA = os.environ.get("TXADMIN_PORT", "40120")
FB = os.environ.get("FILEBROWSER_PORT", "8080")

SESSIONS = {}  # token -> expiry epoch
SESSION_TTL = 7 * 86400

STYLE = """
:root{--bg:#0b0f14;--card:#121922;--line:#1f2a37;--txt:#e6edf3;--dim:#8b9bb0;--ok:#22c55e;--bad:#ef4444;--accent:#38bdf8}
*{box-sizing:border-box}body{margin:0;background:radial-gradient(1200px 600px at 70% -10%,#12202e 0,#0b0f14 60%);color:var(--txt);font:15px/1.5 system-ui,-apple-system,Segoe UI,Roboto,sans-serif;min-height:100vh}
.wrap{max-width:900px;margin:0 auto;padding:28px 18px 60px}
h1{font-size:20px;margin:0 0 2px;letter-spacing:-.02em}
.sub{color:var(--dim);font-size:13px;margin-bottom:22px}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(210px,1fr));gap:14px}
.card{background:linear-gradient(180deg,#141c26,#111822);border:1px solid var(--line);border-radius:14px;padding:16px 18px}
.label{color:var(--dim);font-size:12px;text-transform:uppercase;letter-spacing:.08em}
.value{font-size:26px;font-weight:650;margin-top:6px;letter-spacing:-.02em}
.small{font-size:13px;color:var(--dim);margin-top:4px}
.dot{display:inline-block;width:9px;height:9px;border-radius:50%;margin-right:8px;vertical-align:middle}
.ok{background:var(--ok);box-shadow:0 0 0 4px rgba(34,197,94,.15)}
.bad{background:var(--bad);box-shadow:0 0 0 4px rgba(239,68,68,.15)}
.big{display:flex;align-items:center;gap:10px;font-size:22px;font-weight:650;margin-top:6px}
.actions{display:flex;flex-wrap:wrap;gap:12px;margin-top:22px}
a.btn{flex:1 1 200px;text-align:center;text-decoration:none;color:#04121b;background:linear-gradient(180deg,#7dd3fc,#38bdf8);padding:13px 18px;border-radius:12px;font-weight:650}
a.btn.ghost{color:var(--txt);background:#141c26;border:1px solid var(--line)}
a.btn:hover{filter:brightness(1.07)}
button.btn{flex:1 1 200px;text-align:center;cursor:pointer;font:inherit;font-weight:650;color:var(--txt);background:#141c26;border:1px solid var(--line);padding:13px 18px;border-radius:12px}
button.btn:hover{filter:brightness(1.15)}
button.btn:disabled{opacity:.55;cursor:default}
.bar{height:6px;border-radius:99px;background:#1c2634;overflow:hidden;margin-top:10px}
.bar>i{display:block;height:100%;background:linear-gradient(90deg,#38bdf8,#22c55e)}
.foot{margin-top:26px;color:var(--dim);font-size:12px;display:flex;justify-content:space-between;flex-wrap:wrap;gap:6px}
.creds{margin-top:26px}
.cred{display:flex;justify-content:space-between;gap:12px;align-items:center;padding:10px 0;border-top:1px solid var(--line);flex-wrap:wrap}
.cred:first-child{border-top:0}
.k{color:var(--dim);font-size:12px;text-transform:uppercase;letter-spacing:.06em}
.v{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:14px;word-break:break-all}
.copy{background:#1b2532;border:1px solid var(--line);color:var(--txt);border-radius:8px;padding:5px 10px;font-size:12px;cursor:pointer}
.copy:hover{border-color:var(--accent)}
input{width:100%;padding:12px 14px;border-radius:10px;border:1px solid var(--line);background:#0f1620;color:var(--txt);font-size:15px}
button.go{margin-top:12px;width:100%;padding:12px;border-radius:10px;border:0;background:linear-gradient(180deg,#7dd3fc,#38bdf8);color:#04121b;font-weight:700;font-size:15px;cursor:pointer}
.login{max-width:360px;margin:12vh auto 0}
.err{color:var(--bad);font-size:13px;margin-top:8px;min-height:18px}
"""

LOGIN_HTML = """<!doctype html><html lang="id"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>FiveM Panel</title>
<style>__STYLE__</style></head><body><div class="wrap login">
<h1>FiveM Panel</h1><div class="sub">Masuk untuk melihat status server &amp; kredensial.</div>
<div class="card"><input id="pw" type="password" placeholder="Sandi panel" autocomplete="current-password" autofocus>
<button class="go" onclick="go()">Masuk</button><div class="err" id="e"></div></div>
<div class="foot"><span>halaman ini dilindungi sandi</span></div></div>
<script>
async function go(){
  const r=await fetch('/api/login',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({password:document.getElementById('pw').value})});
  if(r.ok){location.reload();}else{document.getElementById('e').textContent='Sandi salah';}
}
document.getElementById('pw').addEventListener('keydown',e=>{if(e.key==='Enter')go();});
</script></body></html>"""

DASH_HTML = r"""<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>FiveM Server</title>
<style>__STYLE__</style></head><body><div class="wrap">
<h1 id="hostname">FiveM Server</h1>
<div class="sub" id="sub">memuat status…</div>

<div class="grid">
  <div class="card"><div class="label">Game server</div>
    <div class="big"><span id="d-game" class="dot bad"></span><span id="t-game">OFFLINE</span></div>
    <div class="small" id="s-game">—</div></div>
  <div class="card"><div class="label">Pemain online</div>
    <div class="value" id="t-players">0</div>
    <div class="small" id="s-players">dari 0 slot</div></div>
  <div class="card"><div class="label">txAdmin</div>
    <div class="big"><span id="d-txa" class="dot bad"></span><span id="t-txa">—</span></div>
    <div class="small">panel administrasi</div></div>
  <div class="card"><div class="label">File Manager</div>
    <div class="big"><span id="d-fb" class="dot bad"></span><span id="t-fb">—</span></div>
    <div class="small">upload / hapus resource</div></div>
  <div class="card"><div class="label">Backup terakhir</div>
    <div class="value" id="t-backup">—</div>
    <div class="small" id="s-backup">—</div></div>
  <div class="card"><div class="label">Server load</div>
    <div class="value" id="t-load">—</div>
    <div class="bar"><i id="b-disk" style="width:0%"></i></div>
    <div class="small" id="s-disk">—</div></div>
</div>

<div class="actions">
  <a class="btn" href="https://txadmin.nikonabena.my.id" target="_blank" rel="noopener">Buka txAdmin</a>
  <a class="btn ghost" href="https://files.nikonabena.my.id" target="_blank" rel="noopener">Buka File Manager</a>
  <a class="btn ghost" href="fivem://connect/play.nikonabena.my.id:30120">Connect FiveM</a>
  <button class="btn" id="btn-bk" onclick="backupNow()">Backup sekarang</button>
</div>
<div class="sub" id="bk-msg" style="margin-top:10px"></div>

<div class="card creds">
  <div class="label">Kredensial login</div>
  <div id="creds"></div>
</div>

<div class="foot"><span id="updated">—</span><span><a href="#" onclick="logout()" style="color:#8b9bb0">keluar</a></span></div>

<script>
const $=id=>document.getElementById(id);
function ago(iso){
  if(!iso) return "belum pernah";
  const s=Math.max(0,Math.floor((Date.now()-new Date(iso).getTime())/1000));
  if(s<60) return s+" detik lalu";
  if(s<3600) return Math.floor(s/60)+" menit lalu";
  if(s<86400) return Math.floor(s/3600)+" jam lalu";
  return Math.floor(s/86400)+" hari lalu";
}
function copy(txt,btn){ navigator.clipboard.writeText(txt).then(()=>{const o=btn.textContent;btn.textContent='tersalin';setTimeout(()=>btn.textContent=o,1200);}); }
function row(k,v){ return '<div class="cred"><div><div class="k">'+k+'</div><div class="v">'+(v||'—')+'</div></div>'+
  '<button class="copy" data-v="'+String(v||'').replace(/"/g,'&quot;')+'">copy</button></div>'; }
async function tick(){
  try{
    const r=await fetch('/api/status',{cache:'no-store'}); if(r.status===401){location.reload();return;}
    const d=await r.json();
    $('hostname').textContent=d.server.hostname||'FiveM Server';
    $('sub').textContent=(d.server.online?'Server berjalan':'Server belum aktif')+' · '+(d.server.maxclients||0)+' slot';
    $('d-game').className='dot '+(d.server.online?'ok':'bad');
    $('t-game').textContent=d.server.online?'ONLINE':'OFFLINE';
    $('s-game').textContent=d.server.online?('build '+d.server.build+' · '+(d.server.hostname||'')):'txAdmin belum start server';
    $('t-players').textContent=d.server.players.length;
    $('s-players').textContent='dari '+(d.server.maxclients||0)+' slot';
    $('d-txa').className='dot '+(d.txadmin?'ok':'bad');
    $('t-txa').textContent=d.txadmin?'ONLINE':'OFFLINE';
    $('d-fb').className='dot '+(d.filebrowser?'ok':'bad');
    $('t-fb').textContent=d.filebrowser?'ONLINE':'OFFLINE';
    $('t-backup').textContent=ago(d.backup.last);
    $('s-backup').textContent=d.backup.last?('sha '+d.backup.sha.slice(0,10)+'…'):'jalankan fivem-manager backup';
    $('t-load').textContent=d.system.load.toFixed(2);
    $('b-disk').style.width=Math.min(100,d.system.disk_pct)+'%';
    $('s-disk').textContent='disk '+d.system.disk_pct+'% · RAM '+d.system.mem_used_mb+'/'+d.system.mem_total_mb+' MB';
    $('updated').textContent='diperbarui '+new Date(d.ts).toLocaleTimeString();
  }catch(e){}
}
async function creds(){
  try{
    const r=await fetch('/api/creds',{cache:'no-store'}); if(!r.ok) return;
    const c=await r.json(); let h='';
    h+=row('txAdmin · username', c.txadmin.user);
    h+=row('txAdmin · sandi', c.txadmin.note);
    h+=row('File Manager · username', c.filebrowser.user);
    h+=row('File Manager · sandi', c.filebrowser.pass);
    h+=row('Database · host:port', c.database.host+':'+c.database.port);
    h+=row('Database · user', c.database.user);
    h+=row('Database · sandi', c.database.pass);
    h+=row('Database · nama', c.database.name);
    h+=row('Connect FiveM', c.connect);
    $('creds').innerHTML=h;
    $('creds').querySelectorAll('.copy').forEach(b=>b.onclick=()=>copy(b.dataset.v,b));
  }catch(e){}
}
async function backupNow(){
  const b=$('btn-bk'), m=$('bk-msg');
  b.disabled=true; b.textContent='Memulai…'; m.textContent='';
  try{
    const r=await fetch('/api/backup',{method:'POST'});
    const d=await r.json();
    if(r.ok){
      m.textContent = d.running ? 'Backup lain sedang jalan — tunggu selesai.' : 'Backup dimulai, tunggu ±1 menit…';
      b.textContent='Backup jalan…';
      let n=0;
      const iv=setInterval(async()=>{
        n++; await tick();
        if(!(await fetch('/api/status',{cache:'no-store'}).then(x=>x.json()).then(x=>x.backup_running)) || n>18){
          clearInterval(iv); b.disabled=false; b.textContent='Backup sekarang';
          m.textContent='Backup selesai — cek "Backup terakhir".';
        }
      },10000);
    } else { m.textContent='Gagal memulai backup'; b.disabled=false; b.textContent='Backup sekarang'; }
  }catch(e){ m.textContent='Gagal: '+e; b.disabled=false; b.textContent='Backup sekarang'; }
}
async function logout(){ await fetch('/api/logout',{method:'POST'}); location.reload(); }
tick(); creds(); setInterval(tick,10000);
</script></div></body></html>"""


def _get(url, timeout=2.0):
    try:
        with urllib.request.urlopen(url, timeout=timeout) as r:
            return r.read().decode("utf-8", "replace")
    except Exception:
        return None


LOCK_FILE = "/run/fivem-manager-backup.lock"


def backup_running():
    try:
        with open(LOCK_FILE, "a") as f:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(f, fcntl.LOCK_UN)
        return False
    except Exception:
        return True


def start_backup():
    if backup_running():
        return {"ok": True, "running": True}
    subprocess.Popen(["/usr/local/sbin/fivem-backup"],
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     start_new_session=True)
    return {"ok": True, "started": True}


def _read(path):
    try:
        with open(path) as f:
            return f.read()
    except OSError:
        return ""


def status():
    hostname = socket.gethostname()
    info = _get(f"http://127.0.0.1:{FIVEM}/info.json")
    players = _get(f"http://127.0.0.1:{FIVEM}/players.json")

    srv = {"online": False, "hostname": "", "maxclients": 0, "players": [], "build": ""}
    if info:
        try:
            d = json.loads(info)
            srv["online"] = True
            v = d.get("vars", {})
            srv["hostname"] = v.get("sv_projectName") or v.get("sv_hostname") or hostname
            srv["maxclients"] = int(v.get("sv_maxClients") or 0)
            srv["build"] = str(v.get("sv_enforceGameBuild") or "")
        except Exception:
            pass
    if players:
        try:
            srv["players"] = [p.get("name", "?") for p in json.loads(players)]
        except Exception:
            pass

    last = _read(os.path.join(STATE, "last-backup")).strip() or None
    sha = _read(os.path.join(STATE, "last-backup.sha256")).strip()

    mem = {}
    try:
        with open("/proc/meminfo") as f:
            for line in f:
                k, v = line.split(":", 1)
                mem[k] = int(v.split()[0]) // 1024
    except Exception:
        pass
    st = os.statvfs("/")
    disk_pct = round(100 * (1 - st.f_bavail / st.f_blocks), 1) if st.f_blocks else 0.0

    return {
        "hostname": hostname,
        "ts": datetime.now(timezone.utc).isoformat(),
        "server": srv,
        "txadmin": bool(_get(f"http://127.0.0.1:{TXA}/", 2.0)),
        "filebrowser": bool(_get(f"http://127.0.0.1:{FB}/", 2.0)),
        "backup": {"last": last, "sha": sha, "running": backup_running()},
        "system": {
            "load": os.getloadavg()[0],
            "mem_used_mb": mem.get("MemTotal", 0) - mem.get("MemAvailable", 0),
            "mem_total_mb": mem.get("MemTotal", 0),
            "disk_pct": disk_pct,
        },
    }


def creds():
    fb_user, fb_pass = "admin", ""
    for line in _read(FB_CREDS).splitlines():
        if line.startswith("USER="):
            fb_user = line.split("=", 1)[1].strip()
        elif line.startswith("PASS="):
            fb_pass = line.split("=", 1)[1].strip()

    conf = {}
    for line in _read(FM_CONF).splitlines():
        m = re.match(r'^([A-Z_]+)="?([^"]*)"?\s*$', line)
        if m:
            conf[m.group(1)] = m.group(2)

    txa_user, txa_note = "", "sandi yang kamu set saat register txAdmin"
    try:
        for a in json.loads(_read(ADMINS)):
            if a.get("master"):
                txa_user = a.get("name", "")
                break
    except Exception:
        pass

    domain = "play.nikonabena.my.id:30120"

    return {
        "txadmin": {"user": txa_user, "note": txa_note},
        "filebrowser": {"user": fb_user, "pass": fb_pass},
        "database": {
            "host": conf.get("DB_HOST", "127.0.0.1"),
            "port": conf.get("DB_PORT", "3306"),
            "user": conf.get("DB_USER", ""),
            "pass": conf.get("DB_PASSWORD", ""),
            "name": conf.get("DB_NAME", ""),
        },
        "connect": domain,
    }


def check_password(pw):
    real = _read(PASS_FILE).strip()
    return bool(real) and secrets.compare_digest(pw, real)


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _cookie(self):
        raw = self.headers.get("Cookie", "")
        for part in raw.split(";"):
            k, _, v = part.strip().partition("=")
            if k == "dash_sess":
                return v
        return None

    def _authed(self):
        tok = self._cookie()
        if not tok:
            return False
        exp = SESSIONS.get(tok)
        if not exp or exp < time.time():
            SESSIONS.pop(tok, None)
            return False
        return True

    def _send(self, code, body, ctype="text/html; charset=utf-8", headers=None):
        b = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(b)))
        self.send_header("Cache-Control", "no-store")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        p = self.path.split("?")[0]
        if p == "/api/status":
            if not self._authed():
                return self._send(401, json.dumps({"error": "auth"}), "application/json")
            return self._send(200, json.dumps(status()), "application/json")
        if p == "/api/creds":
            if not self._authed():
                return self._send(401, json.dumps({"error": "auth"}), "application/json")
            return self._send(200, json.dumps(creds()), "application/json")
        if p in ("/", "/index.html"):
            if self._authed():
                return self._send(200, DASH_HTML.replace("__STYLE__", STYLE))
            return self._send(200, LOGIN_HTML.replace("__STYLE__", STYLE))
        return self._send(404, "not found", "text/plain")

    def do_POST(self):
        p = self.path.split("?")[0]
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n) if n else b"{}"
        try:
            data = json.loads(body or b"{}")
        except Exception:
            data = {}
        if p == "/api/login":
            if check_password(str(data.get("password", ""))):
                tok = secrets.token_hex(24)
                SESSIONS[tok] = time.time() + SESSION_TTL
                return self._send(200, json.dumps({"ok": True}), "application/json",
                                  {"Set-Cookie": f"dash_sess={tok}; HttpOnly; SameSite=Lax; Path=/; Max-Age={SESSION_TTL}"})
            return self._send(403, json.dumps({"ok": False}), "application/json")
        if p == "/api/backup":
            if not self._authed():
                return self._send(401, json.dumps({"error": "auth"}), "application/json")
            return self._send(200, json.dumps(start_backup()), "application/json")
        if p == "/api/logout":
            tok = self._cookie()
            if tok:
                SESSIONS.pop(tok, None)
            return self._send(200, json.dumps({"ok": True}), "application/json",
                              {"Set-Cookie": "dash_sess=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0"})
        return self._send(404, "not found", "text/plain")


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
