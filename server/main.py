"""
CrewDeck subscription receiver.

Endpoints:
  GET  /healthz        -> {"ok": true}            (health check)
  POST /verify         -> { code? | token?, fp } -> { valid, plan?, expiresAt?, reason?, token? }
  POST /webhook        -> arbitrary business event (activation / heartbeat) for analytics
  POST /admin/issue    -> issue an activation code (protected by ADMIN_TOKEN)
  POST /admin/revoke   -> revoke a code / token
  GET  /admin/stats    -> aggregate stats (protected by ADMIN_TOKEN)

Storage: a single SQLite file (server/store.db). Zero extra dependencies
(uses the standard-library `sqlite3`). Automatic table creation on first run.

Run:
  pip install -r requirements.txt
  ADMIN_TOKEN=xxx python main.py
"""
import os
import json
import time
import sqlite3
import secrets
import hashlib
from http import HTTPStatus

from fastapi import FastAPI, Request, HTTPException, Header
from fastapi.responses import JSONResponse, HTMLResponse
from fastapi.middleware.cors import CORSMiddleware

DB_PATH = os.environ.get("STORE_PATH", os.path.join(os.path.dirname(__file__), "store.db"))
ADMIN_TOKEN = os.environ.get("ADMIN_TOKEN", "")
VERIFY_SECRET = os.environ.get("VERIFY_SECRET", "")  # HMAC salt shared with the app fingerprint
ISSUED_CODE_TTL = int(os.environ.get("ISSUED_CODE_TTL_DAYS", "365"))  # default 1y
HOST = os.environ.get("HOST", "127.0.0.1")
PORT = int(os.environ.get("PORT", "8000"))

app = FastAPI(title="CrewDeck Receiver")

# Allow localhost and LAN clients to reach the server (the macOS app talks
# native HTTP so it is not subject to browser CORS, but LAN debug clients are).
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["GET", "POST", "OPTIONS"],
    allow_headers=["*"],
)


# ---------------------------------------------------------------------------
# SQLite store layer
# ---------------------------------------------------------------------------

def _conn() -> sqlite3.Connection:
    """Per-call connection. SQLite connections are cheap and not shared across
    threads, which keeps the FastAPI threadpool safe."""
    conn = sqlite3.connect(DB_PATH, timeout=30)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA busy_timeout=30000")
    return conn


def init_db() -> None:
    """Idempotent schema creation."""
    conn = _conn()
    try:
        conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS codes (
                code            TEXT PRIMARY KEY,
                plan            TEXT NOT NULL,
                issued_at       INTEGER NOT NULL,
                expires_at      INTEGER NOT NULL,
                max_activations INTEGER NOT NULL,
                activated_count INTEGER NOT NULL DEFAULT 0,
                revoked         INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS tokens (
                token       TEXT PRIMARY KEY,
                code        TEXT NOT NULL,
                fp          TEXT NOT NULL,
                plan        TEXT NOT NULL,
                expires_at  INTEGER NOT NULL,
                revoked     INTEGER NOT NULL DEFAULT 0,
                issued_at   INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS webhook_events (
                id   INTEGER PRIMARY KEY AUTOINCREMENT,
                ts   INTEGER NOT NULL,
                type TEXT NOT NULL,
                body TEXT NOT NULL
            );
            """
        )
        conn.commit()
    finally:
        conn.close()


def normalize_code(code: str) -> str:
    return code.strip().upper().replace(" ", "")


def gen_code() -> str:
    alphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"  # no 0/O/1/I/L
    def block(n):
        return "".join(secrets.choice(alphabet) for _ in range(n))
    return f"CRD-{block(8)}-{block(8)}"


def sign_token(code: str, fp: str, expires_at: int) -> str:
    raw = f"{code}|{fp}|{expires_at}|{VERIFY_SECRET}"
    return hashlib.sha256(raw.encode()).hexdigest()[:48]


# ---------------------------------------------------------------------------
# /verify
# ---------------------------------------------------------------------------

@app.post("/verify")
async def verify(req: Request):
    body = await req.json()
    fp = body.get("fp", "")
    if not fp:
        return JSONResponse({"valid": False, "reason": "missing_fp"}, status_code=HTTPStatus.BAD_REQUEST)

    now = int(time.time() * 1000)

    # Token-based periodic check
    token = body.get("token")
    if token:
        conn = _conn()
        try:
            rec = conn.execute("SELECT * FROM tokens WHERE token = ?", (token,)).fetchone()
        finally:
            conn.close()
        if not rec or rec["revoked"]:
            return JSONResponse({"valid": False, "reason": "invalid_token"}, status_code=HTTPStatus.UNAUTHORIZED)
        if rec["expires_at"] < now:
            return JSONResponse({"valid": False, "reason": "expired"}, status_code=HTTPStatus.UNAUTHORIZED)
        if rec["fp"] != fp:
            # device mismatch — still allow offline grace on client side, but mark
            return JSONResponse({"valid": False, "reason": "fp_mismatch"}, status_code=HTTPStatus.UNAUTHORIZED)
        return JSONResponse({"valid": True, "plan": rec["plan"], "expiresAt": rec["expires_at"]})

    # Code-based activation
    code = normalize_code(body.get("code", ""))
    if not code:
        return JSONResponse({"valid": False, "reason": "missing_code"}, status_code=HTTPStatus.BAD_REQUEST)

    conn = _conn()
    try:
        # Atomic activation: acquire a write lock with IMMEDIATE, then perform a
        # conditional UPDATE so only one request "claims" the last slot.
        conn.execute("BEGIN IMMEDIATE")
        rec = conn.execute("SELECT * FROM codes WHERE code = ?", (code,)).fetchone()
        if not rec:
            conn.execute("COMMIT")
            return JSONResponse({"valid": False, "reason": "unknown_code"}, status_code=HTTPStatus.UNAUTHORIZED)
        if rec["revoked"]:
            conn.execute("COMMIT")
            return JSONResponse({"valid": False, "reason": "revoked"}, status_code=HTTPStatus.UNAUTHORIZED)
        if rec["expires_at"] < now:
            conn.execute("COMMIT")
            return JSONResponse({"valid": False, "reason": "code_expired"}, status_code=HTTPStatus.UNAUTHORIZED)
        if rec["activated_count"] >= rec["max_activations"]:
            conn.execute("COMMIT")
            return JSONResponse({"valid": False, "reason": "activation_limit"}, status_code=HTTPStatus.FORBIDDEN)

        # Claim a slot atomically; rowcount tells us if we won the race.
        cur = conn.execute(
            "UPDATE codes SET activated_count = activated_count + 1 "
            "WHERE code = ? AND activated_count < max_activations",
            (code,),
        )
        if cur.rowcount == 0:
            conn.execute("COMMIT")
            return JSONResponse({"valid": False, "reason": "activation_limit"}, status_code=HTTPStatus.FORBIDDEN)

        token = sign_token(code, fp, rec["expires_at"])
        conn.execute(
            "INSERT INTO tokens (token, code, fp, plan, expires_at, revoked, issued_at) "
            "VALUES (?, ?, ?, ?, ?, 0, ?)",
            (token, code, fp, rec["plan"], rec["expires_at"], now),
        )
        conn.execute("COMMIT")
    except Exception:
        conn.execute("ROLLBACK")
        raise
    finally:
        conn.close()

    return JSONResponse({"valid": True, "plan": rec["plan"], "expiresAt": rec["expires_at"], "token": token})


# ---------------------------------------------------------------------------
# /webhook  (analytics only)
# ---------------------------------------------------------------------------

@app.post("/webhook")
async def webhook(req: Request):
    body = await req.json()
    etype = body.get("type", "unknown")
    conn = _conn()
    try:
        conn.execute(
            "INSERT INTO webhook_events (ts, type, body) VALUES (?, ?, ?)",
            (int(time.time()), etype, json.dumps(body)),
        )
        conn.commit()
    finally:
        conn.close()
    return JSONResponse({"ok": True})


# ---------------------------------------------------------------------------
# Admin
# ---------------------------------------------------------------------------

def require_admin(x_admin_token: str = Header("")):
    if not ADMIN_TOKEN or x_admin_token != ADMIN_TOKEN:
        raise HTTPException(status_code=HTTPStatus.UNAUTHORIZED, detail="unauthorized")


@app.post("/admin/issue")
async def issue(req: Request, x_admin_token: str = Header("")):
    require_admin(x_admin_token)
    body = await req.json()
    plan = body.get("plan", "yearly")
    duration_days = int(body.get("durationDays", ISSUED_CODE_TTL))
    max_activations = int(body.get("maxActivations", 2))
    code = gen_code()
    now = int(time.time() * 1000)
    expires_at = now + duration_days * 24 * 60 * 60 * 1000
    conn = _conn()
    try:
        conn.execute(
            "INSERT INTO codes (code, plan, issued_at, expires_at, max_activations, activated_count, revoked) "
            "VALUES (?, ?, ?, ?, ?, 0, 0)",
            (code, plan, now, expires_at, max_activations),
        )
        conn.commit()
    finally:
        conn.close()
    return JSONResponse({"code": code, "plan": plan, "expiresAt": expires_at})


@app.post("/admin/revoke")
async def revoke(req: Request, x_admin_token: str = Header("")):
    require_admin(x_admin_token)
    body = await req.json()
    conn = _conn()
    try:
        changed = False
        if "code" in body:
            c = normalize_code(body["code"])
            cur = conn.execute("UPDATE codes SET revoked = 1 WHERE code = ?", (c,))
            changed = changed or cur.rowcount > 0
        if "token" in body:
            t = body["token"]
            cur = conn.execute("UPDATE tokens SET revoked = 1 WHERE token = ?", (t,))
            changed = changed or cur.rowcount > 0
        conn.commit()
    finally:
        conn.close()
    return JSONResponse({"ok": changed})


@app.get("/admin/stats")
async def stats(x_admin_token: str = Header("")):
    require_admin(x_admin_token)
    conn = _conn()
    try:
        now = int(time.time() * 1000)
        codes_issued = conn.execute("SELECT COUNT(*) AS n FROM codes").fetchone()["n"]
        activations_total = conn.execute(
            "SELECT COALESCE(SUM(activated_count), 0) AS n FROM codes"
        ).fetchone()["n"]
        tokens_active = conn.execute(
            "SELECT COUNT(*) AS n FROM tokens WHERE revoked = 0 AND expires_at > ?",
            (now,),
        ).fetchone()["n"]
    finally:
        conn.close()
    return JSONResponse({
        "codes_issued": codes_issued,
        "tokens_active": tokens_active,
        "activations_total": activations_total,
    })


@app.get("/admin/codes")
async def list_codes(x_admin_token: str = Header("")):
    """Return all issued codes with activation status for the admin UI.

    `activated_count` already tracks bound tokens, so no extra scan is needed.
    """
    require_admin(x_admin_token)
    conn = _conn()
    try:
        now = int(time.time() * 1000)
        rows = conn.execute(
            "SELECT code, plan, issued_at, expires_at, max_activations, "
            "activated_count, revoked FROM codes ORDER BY issued_at DESC"
        ).fetchall()
        codes = [
            {
                "code": r["code"],
                "plan": r["plan"],
                "issuedAt": r["issued_at"],
                "expiresAt": r["expires_at"],
                "maxActivations": r["max_activations"],
                "activatedCount": r["activated_count"],
                "revoked": bool(r["revoked"]),
                "expired": r["expires_at"] < now,
            }
            for r in rows
        ]
    finally:
        conn.close()
    return JSONResponse({"codes": codes})


# ---------------------------------------------------------------------------
# Health check
# ---------------------------------------------------------------------------

@app.get("/healthz")
async def healthz():
    return JSONResponse({"ok": True})


# ---------------------------------------------------------------------------
# Admin UI (built-in single-page console)
# ---------------------------------------------------------------------------

@app.get("/", response_class=HTMLResponse)
async def admin_ui():
    return HTMLResponse(ADMIN_UI_HTML)


# The HTML is kept in a plain (non-f-string) module-level constant so that the
# many `{...}` JS template literals do not clash with Python string formatting.
ADMIN_UI_HTML = """<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>CrewDeck 验证服务后台</title>
<style>
  :root{
    --bg0:#0B1120; --bg1:#111827; --txt:#E5E7EB; --sub:#94A3B8;
    --cyan:#22D3EE; --blue:#3B82F6; --sky:#0EA5E9;
    --green:#22C55E; --red:#EF4444; --amber:#F59E0B;
    --card:rgba(255,255,255,.06); --border:rgba(255,255,255,.10);
  }
  *{box-sizing:border-box}
  body{
    margin:0; font-family:Inter,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;
    color:var(--txt); background:
      radial-gradient(1200px 600px at 10% -10%, rgba(34,211,238,.18), transparent 60%),
      radial-gradient(1000px 500px at 110% 10%, rgba(59,130,246,.18), transparent 55%),
      linear-gradient(160deg,var(--bg0),var(--bg1));
    min-height:100vh; padding:28px 22px 60px;
  }
  .wrap{max-width:1080px;margin:0 auto}
  header.top{
    display:flex;align-items:center;gap:14px;flex-wrap:wrap;margin-bottom:22px;
  }
  .logo{
    width:42px;height:42px;border-radius:12px;flex:none;
    background:linear-gradient(135deg,var(--cyan),var(--blue));
    display:flex;align-items:center;justify-content:center;font-weight:700;font-size:20px;
    box-shadow:0 8px 24px rgba(34,211,238,.35);
  }
  h1{font-size:22px;font-weight:600;margin:0}
  .sub{color:var(--sub);font-size:13px;margin-top:2px}
  .tokenbar{
    margin-left:auto;display:flex;align-items:center;gap:8px;
  }
  input,select,button{font-family:inherit;font-size:14px}
  input,select{
    background:rgba(255,255,255,.05);border:1px solid var(--border);color:var(--txt);
    border-radius:10px;padding:10px 12px;outline:none;transition:.2s;
  }
  input:focus,select:focus{border-color:var(--cyan);box-shadow:0 0 0 3px rgba(34,211,238,.18)}
  input::placeholder{color:var(--sub)}
  button{
    cursor:pointer;border:none;border-radius:10px;padding:10px 16px;font-weight:600;
    color:#04121f;background:linear-gradient(135deg,var(--cyan),var(--blue));
    transition:transform .12s ease, box-shadow .2s ease;
  }
  button:hover{transform:translateY(-1px);box-shadow:0 8px 20px rgba(34,211,238,.3)}
  button:active{transform:translateY(0)}
  button.ghost{background:rgba(255,255,255,.08);color:var(--txt);border:1px solid var(--border)}
  button.danger{background:linear-gradient(135deg,#F87171,var(--red));color:#fff}
  .card{
    background:var(--card);border:1px solid var(--border);border-radius:18px;
    padding:20px;margin-bottom:20px;backdrop-filter:blur(12px);
    box-shadow:0 10px 30px rgba(0,0,0,.25);
  }
  .card h2{font-size:15px;font-weight:600;margin:0 0 16px;display:flex;align-items:center;gap:8px}
  .stats{display:grid;grid-template-columns:repeat(3,1fr);gap:14px}
  .stat{background:rgba(255,255,255,.04);border:1px solid var(--border);border-radius:14px;padding:16px}
  .stat .n{font-size:28px;font-weight:700;background:linear-gradient(135deg,var(--cyan),var(--sky));-webkit-background-clip:text;background-clip:text;color:transparent}
  .stat .l{color:var(--sub);font-size:12px;margin-top:4px}
  .form-grid{display:grid;grid-template-columns:repeat(2,1fr);gap:14px}
  .field{display:flex;flex-direction:column;gap:6px}
  .field label{font-size:12px;color:var(--sub)}
  .toggle{display:flex;gap:8px;margin-bottom:4px}
  .toggle button{padding:7px 12px;font-size:12px;background:rgba(255,255,255,.06);color:var(--sub);border:1px solid var(--border)}
  .toggle button.on{background:linear-gradient(135deg,var(--cyan),var(--blue));color:#04121f}
  .result{margin-top:16px;display:none;align-items:center;gap:10px;flex-wrap:wrap;
    background:rgba(34,197,94,.12);border:1px solid rgba(34,197,94,.4);border-radius:12px;padding:12px 14px}
  .result code{font-size:15px;letter-spacing:.5px;color:#bbf7d0}
  table{width:100%;border-collapse:collapse;font-size:13px}
  th,td{text-align:left;padding:10px 8px;border-bottom:1px solid var(--border)}
  th{color:var(--sub);font-weight:500;font-size:12px}
  td.code{font-family:ui-monospace,Menlo,monospace;letter-spacing:.4px}
  .pill{display:inline-block;padding:2px 9px;border-radius:999px;font-size:11px;font-weight:600}
  .pill.ok{background:rgba(34,197,94,.18);color:#86efac}
  .pill.bad{background:rgba(239,68,68,.18);color:#fca5a5}
  .pill.warn{background:rgba(245,158,11,.18);color:#fcd34d}
  .row-actions{display:flex;gap:6px}
  .row-actions button{padding:6px 10px;font-size:12px}
  .revoke-row{display:flex;gap:10px;flex-wrap:wrap;align-items:center}
  .revoke-row input{flex:1;min-width:220px}
  .toast{
    position:fixed;bottom:26px;left:50%;transform:translateX(-50%) translateY(20px);
    background:rgba(17,24,39,.95);border:1px solid var(--border);color:var(--txt);
    padding:12px 18px;border-radius:12px;font-size:13px;opacity:0;pointer-events:none;
    transition:.25s;box-shadow:0 10px 30px rgba(0,0,0,.4);z-index:50;
  }
  .toast.show{opacity:1;transform:translateX(-50%) translateY(0)}
  .muted{color:var(--sub);font-size:12px}
  @media(max-width:720px){
    .stats,.form-grid{grid-template-columns:1fr}
    .tokenbar{margin-left:0;width:100%}
  }
</style>
</head>
<body>
<div class="wrap">
  <header class="top">
    <div class="logo">C</div>
    <div>
      <h1>CrewDeck 验证服务</h1>
      <div class="sub">激活码分发 · 校验 · 统计 控制台</div>
    </div>
    <div class="tokenbar">
      <input id="token" placeholder="Admin Token" style="width:240px" />
      <button class="ghost" onclick="saveToken()">保存</button>
    </div>
  </header>

  <section class="card">
    <h2>运营统计</h2>
    <div class="stats">
      <div class="stat"><div class="n" id="s-codes">–</div><div class="l">已发校验码</div></div>
      <div class="stat"><div class="n" id="s-active">–</div><div class="l">活跃令牌</div></div>
      <div class="stat"><div class="n" id="s-acts">–</div><div class="l">累计激活数</div></div>
    </div>
  </section>

  <section class="card">
    <h2>发放校验码</h2>
    <div class="form-grid">
      <div class="field">
        <label>套餐 plan</label>
        <select id="plan">
          <option value="trial">trial（试用）</option>
          <option value="monthly">monthly（月付）</option>
          <option value="yearly" selected>yearly（年付）</option>
        </select>
      </div>
      <div class="field">
        <label>最大激活设备数</label>
        <input id="maxAct" type="number" min="1" value="2" />
      </div>
      <div class="field" style="grid-column:1 / -1">
        <label>过期时间</label>
        <div class="toggle">
          <button id="mode-days" class="on" onclick="setMode('days')">按天数</button>
          <button id="mode-date" onclick="setMode('date')">按到期日期</button>
        </div>
        <input id="days" type="number" min="1" value="365" placeholder="有效期（天）" />
        <input id="date" type="date" style="display:none" />
      </div>
    </div>
    <button style="margin-top:16px" onclick="issueCode()">生成校验码</button>
    <div class="result" id="result">
      <span class="muted">校验码：</span>
      <code id="result-code"></code>
      <button class="ghost" onclick="copyText(document.getElementById('result-code').textContent)">复制</button>
    </div>
  </section>

  <section class="card">
    <h2>校验码列表</h2>
    <div class="muted" style="margin-bottom:10px">点击「复制」可复制校验码，点击「吊销」立即失效。</div>
    <table>
      <thead>
        <tr><th>校验码</th><th>套餐</th><th>过期</th><th>激活</th><th>状态</th><th>操作</th></tr>
      </thead>
      <tbody id="codes-body">
        <tr><td colspan="6" class="muted">加载中…</td></tr>
      </tbody>
    </table>
  </section>

  <section class="card">
    <h2>吊销</h2>
    <div class="revoke-row">
      <input id="revoke-input" placeholder="输入校验码 code 或令牌 token" />
      <button class="danger" onclick="revoke()">吊销</button>
    </div>
  </section>
</div>

<div class="toast" id="toast"></div>

<script>
const $ = (id)=>document.getElementById(id);
let mode = 'days';

function setMode(m){
  mode = m;
  $('mode-days').classList.toggle('on', m==='days');
  $('mode-date').classList.toggle('on', m==='date');
  $('days').style.display = m==='days' ? '' : 'none';
  $('date').style.display = m==='date' ? '' : 'none';
}
function loadToken(){ $('token').value = localStorage.getItem('crewdeck_admin_token') || ''; }
function saveToken(){
  localStorage.setItem('crewdeck_admin_token', $('token').value.trim());
  toast('Token 已保存'); refresh();
}
function token(){ return $('token').value.trim(); }
async function api(path, opts={}){
  opts.headers = Object.assign({'X-Admin-Token': token(), 'Content-Type':'application/json'}, opts.headers||{});
  const r = await fetch(path, opts);
  let data = null; try{ data = await r.json(); }catch(e){}
  return {ok:r.ok, status:r.status, data};
}
function toast(msg){
  const t=$('toast'); t.textContent=msg; t.classList.add('show');
  clearTimeout(t._t); t._t=setTimeout(()=>t.classList.remove('show'),1800);
}
function copyText(t){
  if(!t){ toast('无可复制内容'); return; }
  // 优先使用异步 Clipboard API（仅 HTTPS / localhost 安全上下文可用）
  if(navigator.clipboard && navigator.clipboard.writeText){
    navigator.clipboard.writeText(t).then(()=>toast('已复制：'+t)).catch(()=>fallbackCopy(t));
    return;
  }
  fallbackCopy(t);
}
function fallbackCopy(t){
  // 兜底方案：临时 textarea + execCommand，兼容 HTTP / 127.0.0.1 / 局域网 IP
  try{
    const ta = document.createElement('textarea');
    ta.value = t;
    ta.style.position = 'fixed';
    ta.style.top = '-9999px';
    ta.style.opacity = '0';
    document.body.appendChild(ta);
    ta.focus();
    ta.select();
    ta.setSelectionRange(0, ta.value.length);
    const ok = document.execCommand('copy');
    document.body.removeChild(ta);
    if(ok){ toast('已复制：'+t); }
    else { toast('复制失败，请手动复制'); }
  }catch(e){
    toast('复制失败，请手动复制');
  }
}
function fmtDate(ms){
  if(!ms) return '–';
  const d = new Date(ms);
  return d.getFullYear()+'-'+String(d.getMonth()+1).padStart(2,'0')+'-'+String(d.getDate()).padStart(2,'0');
}
async function refresh(){
  if(!token()){ $('codes-body').innerHTML='<tr><td colspan=\"6\" class=\"muted\">请先在右上角填写 Admin Token</td></tr>'; return; }
  const s = await api('/admin/stats');
  if(s.ok){ $('s-codes').textContent=s.data.codes_issued; $('s-active').textContent=s.data.tokens_active; $('s-acts').textContent=s.data.activations_total; }
  const c = await api('/admin/codes');
  if(c.ok){
    if(!c.data.codes.length){ $('codes-body').innerHTML='<tr><td colspan=\"6\" class=\"muted\">暂无校验码</td></tr>'; return; }
    $('codes-body').innerHTML = c.data.codes.map(x=>{
      const expired = x.expired || x.revoked;
      const status = x.revoked ? '<span class=\"pill bad\">已吊销</span>'
        : (x.expired ? '<span class=\"pill warn\">已过期</span>' : '<span class=\"pill ok\">有效</span>');
      return '<tr>'+
        '<td class=\"code\">'+x.code+'</td>'+
        '<td>'+x.plan+'</td>'+
        '<td>'+fmtDate(x.expiresAt)+'</td>'+
        '<td>'+x.activatedCount+' / '+x.maxActivations+'</td>'+
        '<td>'+status+'</td>'+
        '<td><div class=\"row-actions\">'+
          '<button class=\"ghost\" data-action=\"copy\" data-code=\"'+x.code+'\">复制</button>'+
          '<button class=\"danger\" data-action=\"revoke\" data-code=\"'+x.code+'\">吊销</button>'+
        '</div></td>'+
      '</tr>';
    }).join('');
  } else if(c.status===401){ $('codes-body').innerHTML='<tr><td colspan=\"6\" class=\"muted\">Token 无效或无权限</td></tr>'; }
}
async function issueCode(){
  if(!token()){ toast('请先填写 Admin Token'); return; }
  const plan = $('plan').value;
  const maxAct = parseInt($('maxAct').value||'2',10);
  let durationDays;
  if(mode==='days'){ durationDays = parseInt($('days').value||'365',10); }
  else {
    const d = $('date').value;
    if(!d){ toast('请选择到期日期'); return; }
    const end = new Date(d+'T23:59:59');
    const diff = Math.ceil((end.getTime()-Date.now())/(24*3600*1000));
    if(diff<=0){ toast('到期日期需晚于今天'); return; }
    durationDays = diff;
  }
  const r = await api('/admin/issue',{method:'POST',body:JSON.stringify({plan,durationDays,maxActivations:maxAct})});
  if(r.ok){
    $('result-code').textContent = r.data.code;
    $('result').style.display='flex';
    toast('校验码已生成');
    refresh();
  } else { toast('发放失败：'+(r.data&&r.data.detail?r.data.detail:'err'+r.status)); }
}
async function revoke(v){
  if(v===undefined){ v = ($('revoke-input').value||''); }
  v = (v||'').trim();
  if(!v){ toast('请输入 code 或 token'); return; }
  if(!token()){ toast('请先填写 Admin Token'); return; }
  let body;
  if(v.toUpperCase().startsWith('CRD-')) body={code:v}; else body={token:v};
  const r = await api('/admin/revoke',{method:'POST',body:JSON.stringify(body)});
  if(r.status===401){ toast('Token 无效或无权限'); return; }
  if(r.ok && r.data && r.data.ok){ toast('已吊销：'+v); $('revoke-input').value=''; refresh(); }
  else {
    const detail = (r.data && r.data.detail) ? ('：'+r.data.detail) : '';
    toast('吊销失败（可能不存在）'+detail);
  }
}
// 列表行内按钮采用事件委托：codes-body 会被 refresh() 频繁重写 innerHTML，
// 内联 onclick 在重写后可能失效，改为在容器上统一监听一次，按 data 属性分发。
function bindCodesBody(){
  const tb = $('codes-body');
  if(!tb || tb._bound) return;
  tb.addEventListener('click', (e)=>{
    const btn = e.target.closest('button[data-action]');
    if(!btn) return;
    const code = btn.getAttribute('data-code');
    const action = btn.getAttribute('data-action');
    if(action==='copy'){ copyText(code); }
    else if(action==='revoke'){ revoke(code); }
  });
  tb._bound = true;
}
loadToken();
bindCodesBody();
refresh();
setInterval(refresh, 15000);
</script>
</body>
</html>"""


# ---------------------------------------------------------------------------
# Launch
# ---------------------------------------------------------------------------

# Ensure the schema exists whether launched via `python main.py` or
# `uvicorn main:app`.
init_db()

if __name__ == "__main__":
    import uvicorn

    print(f"CrewDeck verify server listening on http://{HOST}:{PORT}")
    uvicorn.run(app, host=HOST, port=PORT)
