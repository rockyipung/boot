#!/bin/bash
# ════════════════════════════════════════════════════
#  X Account Tracker - Bootstrap Script
#  Buat semua file langsung di VPS tanpa perlu GitHub
#  Usage: bash bootstrap.sh
# ════════════════════════════════════════════════════

set -e
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
info() { echo -e "${GREEN}[✓]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1"; exit 1; }

APP_DIR="/home/ubuntu/x-tracker"

info "=== X Account Tracker Bootstrap ==="
info "Membuat semua file di: $APP_DIR"

# ── INSTALL PACKAGES ─────────────────────────────────
info "Install system packages..."
sudo apt-get update -qq
sudo apt-get install -y python3 python3-pip python3-venv nginx curl

# ── BUAT FOLDER ──────────────────────────────────────
mkdir -p "$APP_DIR/backend"
mkdir -p "$APP_DIR/frontend"
mkdir -p "$APP_DIR/scripts"

# ── REQUIREMENTS.TXT ─────────────────────────────────
info "Membuat requirements.txt..."
cat > "$APP_DIR/backend/requirements.txt" <<'REQEOF'
fastapi==0.110.0
uvicorn[standard]==0.29.0
httpx==0.27.0
pydantic==2.6.4
python-multipart==0.0.9
REQEOF

# ── MAIN.PY ──────────────────────────────────────────
info "Membuat backend/main.py..."
cat > "$APP_DIR/backend/main.py" <<'PYEOF'
from fastapi import FastAPI, HTTPException, BackgroundTasks
from fastapi.middleware.cors import CORSMiddleware
from fastapi.staticfiles import StaticFiles
from fastapi.responses import FileResponse
from pydantic import BaseModel
from typing import Optional
import sqlite3
import httpx
import os
from datetime import datetime
import logging

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

app = FastAPI(title="X Account Tracker", version="1.0.0")
app.add_middleware(CORSMiddleware, allow_origins=["*"], allow_methods=["*"], allow_headers=["*"])

DB_PATH = os.getenv("DB_PATH", "tracker.db")
BEARER_TOKEN = os.getenv("X_BEARER_TOKEN", "")
FRONTEND_DIR = os.getenv("FRONTEND_DIR", "../frontend")

def get_db():
    conn = sqlite3.connect(DB_PATH)
    conn.row_factory = sqlite3.Row
    return conn

def init_db():
    conn = get_db()
    c = conn.cursor()
    c.executescript("""
        CREATE TABLE IF NOT EXISTS accounts (
            id              INTEGER PRIMARY KEY AUTOINCREMENT,
            x_id            TEXT UNIQUE NOT NULL,
            username        TEXT NOT NULL,
            display_name    TEXT,
            followers       INTEGER DEFAULT 0,
            following       INTEGER DEFAULT 0,
            tweets          INTEGER DEFAULT 0,
            verified        INTEGER DEFAULT 0,
            created_at_x    TEXT,
            profile_image   TEXT,
            description     TEXT,
            score           INTEGER DEFAULT 0,
            label           TEXT DEFAULT 'unrated',
            notes           TEXT,
            added_at        DATETIME DEFAULT CURRENT_TIMESTAMP,
            last_checked    DATETIME,
            is_active       INTEGER DEFAULT 1
        );
        CREATE TABLE IF NOT EXISTS username_history (
            id          INTEGER PRIMARY KEY AUTOINCREMENT,
            account_id  INTEGER REFERENCES accounts(id),
            old_username TEXT,
            new_username TEXT,
            changed_at  DATETIME DEFAULT CURRENT_TIMESTAMP
        );
        CREATE TABLE IF NOT EXISTS score_history (
            id          INTEGER PRIMARY KEY AUTOINCREMENT,
            account_id  INTEGER REFERENCES accounts(id),
            score       INTEGER,
            followers   INTEGER,
            label       TEXT,
            recorded_at DATETIME DEFAULT CURRENT_TIMESTAMP
        );
        CREATE TABLE IF NOT EXISTS follower_snapshots (
            id          INTEGER PRIMARY KEY AUTOINCREMENT,
            account_id  INTEGER REFERENCES accounts(id),
            followers   INTEGER,
            following   INTEGER,
            tweets      INTEGER,
            snapshot_at DATETIME DEFAULT CURRENT_TIMESTAMP
        );
    """)
    conn.commit()
    conn.close()

init_db()

def calculate_score(d: dict) -> dict:
    score = 0
    breakdown = {}
    followers = d.get("followers", 0) or 0
    following  = d.get("following", 0) or 0
    tweets     = d.get("tweets", 0) or 0
    verified   = d.get("verified", False)
    created_str = d.get("created_at_x", "") or ""

    fs = 30 if followers>=100000 else 22 if followers>=10000 else 15 if followers>=1000 else 8 if followers>=100 else 3 if followers>=10 else 0
    score += fs; breakdown["followers"] = fs

    ratio = followers / following if following > 0 else followers
    rs = 20 if ratio>=10 else 14 if ratio>=2 else 8 if ratio>=1 else 4 if ratio>=0.5 else 0
    score += rs; breakdown["ratio"] = rs

    age_score = 0
    if created_str:
        try:
            created = datetime.strptime(created_str[:10], "%Y-%m-%d")
            age_days = (datetime.utcnow() - created).days
            age_score = 20 if age_days>=1825 else 14 if age_days>=730 else 9 if age_days>=365 else 5 if age_days>=90 else 2 if age_days>=30 else 0
        except: pass
    score += age_score; breakdown["account_age"] = age_score

    vs = 15 if verified else 0
    score += vs; breakdown["verified"] = vs

    ts = 15 if tweets>=10000 else 10 if tweets>=1000 else 6 if tweets>=100 else 3 if tweets>=10 else 0
    score += ts; breakdown["tweets"] = ts

    auto_label = "legit" if score>=70 else "suspicious" if score>=40 else "scam"
    return {"score": min(score, 100), "breakdown": breakdown, "auto_label": auto_label}

async def fetch_x_user(username: str):
    if not BEARER_TOKEN:
        return None
    url = f"https://api.twitter.com/2/users/by/username/{username}"
    params = {"user.fields": "id,name,username,public_metrics,verified,created_at,description,profile_image_url"}
    headers = {"Authorization": f"Bearer {BEARER_TOKEN}"}
    try:
        async with httpx.AsyncClient(timeout=10) as client:
            r = await client.get(url, params=params, headers=headers)
            if r.status_code == 200:
                data = r.json().get("data", {})
                metrics = data.get("public_metrics", {})
                return {
                    "x_id": data.get("id"), "username": data.get("username"),
                    "display_name": data.get("name"),
                    "followers": metrics.get("followers_count", 0),
                    "following": metrics.get("following_count", 0),
                    "tweets": metrics.get("tweet_count", 0),
                    "verified": data.get("verified", False),
                    "created_at_x": data.get("created_at", ""),
                    "profile_image": data.get("profile_image_url", ""),
                    "description": data.get("description", ""),
                }
    except Exception as e:
        logger.error(f"X API error: {e}")
    return None

class AddAccount(BaseModel):
    username: str
    notes: Optional[str] = None

class UpdateLabel(BaseModel):
    label: str
    notes: Optional[str] = None

class ManualAccount(BaseModel):
    username: str
    display_name: Optional[str] = ""
    followers: int = 0
    following: int = 0
    tweets: int = 0
    verified: bool = False
    created_at_x: Optional[str] = ""
    description: Optional[str] = ""
    notes: Optional[str] = ""

@app.get("/")
async def root():
    return FileResponse(os.path.join(FRONTEND_DIR, "index.html"))

@app.get("/api/accounts")
async def list_accounts(label: Optional[str] = None, search: Optional[str] = None):
    conn = get_db(); c = conn.cursor()
    query = "SELECT * FROM accounts WHERE is_active = 1"
    params = []
    if label and label != "all":
        query += " AND label = ?"; params.append(label)
    if search:
        query += " AND (username LIKE ? OR display_name LIKE ?)"; params.extend([f"%{search}%", f"%{search}%"])
    query += " ORDER BY score DESC"
    c.execute(query, params)
    accounts = [dict(r) for r in c.fetchall()]
    for acc in accounts:
        c.execute("SELECT COUNT(*) as cnt FROM username_history WHERE account_id=?", (acc["id"],))
        acc["username_changes"] = c.fetchone()["cnt"]
    conn.close()
    return {"accounts": accounts, "total": len(accounts)}

@app.post("/api/accounts/add")
async def add_account(body: AddAccount):
    username = body.username.lstrip("@")
    conn = get_db(); c = conn.cursor()
    c.execute("SELECT id FROM accounts WHERE username = ?", (username,))
    if c.fetchone():
        conn.close(); raise HTTPException(400, f"@{username} already tracked")
    x_data = await fetch_x_user(username)
    if x_data:
        sr = calculate_score(x_data)
        c.execute("""INSERT INTO accounts (x_id,username,display_name,followers,following,tweets,verified,created_at_x,profile_image,description,score,label,notes,last_checked)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,CURRENT_TIMESTAMP)""",
            (x_data["x_id"],x_data["username"],x_data["display_name"],x_data["followers"],x_data["following"],
             x_data["tweets"],1 if x_data["verified"] else 0,x_data["created_at_x"],x_data["profile_image"],
             x_data["description"],sr["score"],sr["auto_label"],body.notes))
    else:
        c.execute("INSERT INTO accounts (x_id,username,score,label,notes) VALUES (?,?,0,'unrated',?)",
                  (f"manual_{username}", username, body.notes))
    account_id = c.lastrowid
    c.execute("INSERT INTO score_history (account_id,score,followers,label) SELECT id,score,followers,label FROM accounts WHERE id=?", (account_id,))
    conn.commit()
    c.execute("SELECT * FROM accounts WHERE id=?", (account_id,))
    acc = dict(c.fetchone()); conn.close()
    return {"success": True, "account": acc, "api_fetched": x_data is not None}

@app.post("/api/accounts/add-manual")
async def add_manual(body: ManualAccount):
    username = body.username.lstrip("@")
    conn = get_db(); c = conn.cursor()
    c.execute("SELECT id FROM accounts WHERE username=?", (username,))
    if c.fetchone():
        conn.close(); raise HTTPException(400, f"@{username} already exists")
    sr = calculate_score(body.model_dump())
    c.execute("""INSERT INTO accounts (x_id,username,display_name,followers,following,tweets,verified,created_at_x,description,score,label,notes,last_checked)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,CURRENT_TIMESTAMP)""",
        (f"manual_{username}",username,body.display_name,body.followers,body.following,body.tweets,
         1 if body.verified else 0,body.created_at_x,body.description,sr["score"],sr["auto_label"],body.notes))
    account_id = c.lastrowid
    c.execute("INSERT INTO score_history (account_id,score,followers,label) VALUES (?,?,?,?)",
              (account_id,sr["score"],body.followers,sr["auto_label"]))
    conn.commit()
    c.execute("SELECT * FROM accounts WHERE id=?", (account_id,))
    acc = dict(c.fetchone()); conn.close()
    return {"success": True, "account": acc}

@app.get("/api/accounts/{account_id}")
async def get_account(account_id: int):
    conn = get_db(); c = conn.cursor()
    c.execute("SELECT * FROM accounts WHERE id=?", (account_id,))
    acc = c.fetchone()
    if not acc:
        conn.close(); raise HTTPException(404, "Account not found")
    acc = dict(acc)
    c.execute("SELECT * FROM username_history WHERE account_id=? ORDER BY changed_at DESC", (account_id,))
    acc["username_history"] = [dict(r) for r in c.fetchall()]
    c.execute("SELECT * FROM score_history WHERE account_id=? ORDER BY recorded_at DESC LIMIT 30", (account_id,))
    acc["score_history"] = [dict(r) for r in c.fetchall()]
    acc["score_breakdown"] = calculate_score(acc)["breakdown"]
    conn.close()
    return acc

@app.patch("/api/accounts/{account_id}/label")
async def update_label(account_id: int, body: UpdateLabel):
    if body.label not in ["scam","legit","suspicious","unrated"]:
        raise HTTPException(400, "Invalid label")
    conn = get_db(); c = conn.cursor()
    c.execute("SELECT id FROM accounts WHERE id=?", (account_id,))
    if not c.fetchone():
        conn.close(); raise HTTPException(404, "Not found")
    if body.notes is not None:
        c.execute("UPDATE accounts SET label=?, notes=? WHERE id=?", (body.label, body.notes, account_id))
    else:
        c.execute("UPDATE accounts SET label=? WHERE id=?", (body.label, account_id))
    c.execute("SELECT score,followers FROM accounts WHERE id=?", (account_id,))
    row = c.fetchone()
    c.execute("INSERT INTO score_history (account_id,score,followers,label) VALUES (?,?,?,?)",
              (account_id, row["score"], row["followers"], body.label))
    conn.commit(); conn.close()
    return {"success": True}

@app.post("/api/accounts/{account_id}/refresh")
async def refresh_account(account_id: int):
    conn = get_db(); c = conn.cursor()
    c.execute("SELECT * FROM accounts WHERE id=?", (account_id,))
    acc = c.fetchone()
    if not acc:
        conn.close(); raise HTTPException(404, "Not found")
    acc = dict(acc)
    x_data = await fetch_x_user(acc["username"])
    if not x_data:
        conn.close(); return {"success": False, "message": "X API unavailable"}
    if x_data["username"].lower() != acc["username"].lower():
        c.execute("INSERT INTO username_history (account_id,old_username,new_username) VALUES (?,?,?)",
                  (account_id, acc["username"], x_data["username"]))
    c.execute("INSERT INTO follower_snapshots (account_id,followers,following,tweets) VALUES (?,?,?,?)",
              (account_id, x_data["followers"], x_data["following"], x_data["tweets"]))
    sr = calculate_score(x_data)
    c.execute("""UPDATE accounts SET username=?,display_name=?,followers=?,following=?,tweets=?,
        verified=?,profile_image=?,description=?,score=?,last_checked=CURRENT_TIMESTAMP WHERE id=?""",
        (x_data["username"],x_data["display_name"],x_data["followers"],x_data["following"],x_data["tweets"],
         1 if x_data["verified"] else 0,x_data["profile_image"],x_data["description"],sr["score"],account_id))
    c.execute("INSERT INTO score_history (account_id,score,followers,label) VALUES (?,?,?,?)",
              (account_id, sr["score"], x_data["followers"], acc["label"]))
    conn.commit(); conn.close()
    return {"success": True, "new_score": sr["score"]}

@app.delete("/api/accounts/{account_id}")
async def delete_account(account_id: int):
    conn = get_db(); c = conn.cursor()
    c.execute("UPDATE accounts SET is_active=0 WHERE id=?", (account_id,))
    conn.commit(); conn.close()
    return {"success": True}

@app.get("/api/stats")
async def get_stats():
    conn = get_db(); c = conn.cursor()
    c.execute("SELECT COUNT(*) as total FROM accounts WHERE is_active=1")
    total = c.fetchone()["total"]
    c.execute("SELECT label, COUNT(*) as cnt FROM accounts WHERE is_active=1 GROUP BY label")
    label_counts = {r["label"]: r["cnt"] for r in c.fetchall()}
    c.execute("SELECT COUNT(*) as cnt FROM username_history")
    username_changes = c.fetchone()["cnt"]
    c.execute("SELECT AVG(score) as avg FROM accounts WHERE is_active=1")
    avg_score = round(c.fetchone()["avg"] or 0, 1)
    conn.close()
    return {"total": total, "by_label": label_counts, "username_changes": username_changes, "avg_score": avg_score}

if __name__ == "__main__":
    import uvicorn
    uvicorn.run("main:app", host="0.0.0.0", port=8000, reload=False)
PYEOF

# ── FRONTEND INDEX.HTML ───────────────────────────────
info "Membuat frontend/index.html..."
cat > "$APP_DIR/frontend/index.html" <<'HTMLEOF'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>X Account Tracker</title>
  <style>
    :root{--bg:#0d0d0d;--surface:#161616;--surface2:#1e1e1e;--border:#2a2a2a;--text:#e8e8e8;--muted:#888;--accent:#1d9bf0;--green:#22c55e;--yellow:#f59e0b;--red:#ef4444;--purple:#a855f7}
    *{box-sizing:border-box;margin:0;padding:0}
    body{background:var(--bg);color:var(--text);font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;min-height:100vh}
    .header{background:var(--surface);border-bottom:1px solid var(--border);padding:0 24px;display:flex;align-items:center;gap:16px;height:60px;position:sticky;top:0;z-index:100}
    .logo{font-size:20px;font-weight:700;color:var(--accent)}
    .header-spacer{flex:1}
    .main{max-width:1200px;margin:0 auto;padding:24px 16px}
    .stats-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:12px;margin-bottom:24px}
    .stat-card{background:var(--surface);border:1px solid var(--border);border-radius:12px;padding:16px}
    .stat-label{font-size:12px;color:var(--muted);margin-bottom:4px;text-transform:uppercase;letter-spacing:.5px}
    .stat-value{font-size:28px;font-weight:700}
    .stat-card.green .stat-value{color:var(--green)}.stat-card.red .stat-value{color:var(--red)}
    .stat-card.yellow .stat-value{color:var(--yellow)}.stat-card.blue .stat-value{color:var(--accent)}
    .stat-card.purple .stat-value{color:var(--purple)}
    .toolbar{display:flex;gap:10px;align-items:center;flex-wrap:wrap;margin-bottom:20px}
    .search-box{flex:1;min-width:200px;background:var(--surface);border:1px solid var(--border);border-radius:8px;padding:9px 14px;color:var(--text);font-size:14px;outline:none}
    .search-box:focus{border-color:var(--accent)}
    .filter-btn{padding:8px 14px;border-radius:8px;border:1px solid var(--border);background:var(--surface);color:var(--muted);cursor:pointer;font-size:13px;transition:all .15s}
    .filter-btn.active,.filter-btn:hover{border-color:var(--accent);color:var(--text)}
    .btn{padding:9px 18px;border-radius:8px;border:none;cursor:pointer;font-size:14px;font-weight:600;transition:opacity .15s}
    .btn:hover{opacity:.85}.btn-primary{background:var(--accent);color:#fff}.btn-danger{background:var(--red);color:#fff}
    .table-wrap{background:var(--surface);border:1px solid var(--border);border-radius:12px;overflow:hidden}
    table{width:100%;border-collapse:collapse}
    th{background:var(--surface2);padding:12px 16px;text-align:left;font-size:12px;color:var(--muted);text-transform:uppercase;letter-spacing:.5px}
    td{padding:12px 16px;border-top:1px solid var(--border);font-size:14px;vertical-align:middle}
    tr:hover td{background:var(--surface2)}
    .user-cell{display:flex;align-items:center;gap:10px}
    .avatar{width:36px;height:36px;border-radius:50%;background:var(--surface2);overflow:hidden;flex-shrink:0;display:flex;align-items:center;justify-content:center;font-weight:700;color:var(--accent)}
    .avatar img{width:100%;height:100%;object-fit:cover}
    .user-name{font-weight:600}.user-handle{font-size:12px;color:var(--muted)}
    .score-badge{display:inline-flex;align-items:center;padding:4px 10px;border-radius:20px;font-size:13px;font-weight:700}
    .score-high{background:rgba(34,197,94,.15);color:var(--green)}.score-mid{background:rgba(245,158,11,.15);color:var(--yellow)}.score-low{background:rgba(239,68,68,.15);color:var(--red)}
    .label-badge{display:inline-block;padding:3px 10px;border-radius:20px;font-size:12px;font-weight:600}
    .label-legit{background:rgba(34,197,94,.15);color:var(--green);border:1px solid rgba(34,197,94,.3)}
    .label-scam{background:rgba(239,68,68,.15);color:var(--red);border:1px solid rgba(239,68,68,.3)}
    .label-suspicious{background:rgba(245,158,11,.15);color:var(--yellow);border:1px solid rgba(245,158,11,.3)}
    .label-unrated{background:rgba(136,136,136,.15);color:var(--muted);border:1px solid var(--border)}
    .changes-badge{display:inline-flex;align-items:center;gap:4px;padding:3px 8px;border-radius:6px;font-size:12px;background:rgba(168,85,247,.15);color:var(--purple)}
    .changes-badge.none{background:transparent;color:var(--muted)}
    .modal-overlay{display:none;position:fixed;inset:0;background:rgba(0,0,0,.7);z-index:200;align-items:center;justify-content:center;padding:16px}
    .modal-overlay.open{display:flex}
    .modal{background:var(--surface);border:1px solid var(--border);border-radius:16px;width:100%;max-width:520px;max-height:90vh;overflow-y:auto}
    .modal-header{padding:20px 24px 0;display:flex;align-items:center;justify-content:space-between}
    .modal-title{font-size:18px;font-weight:700}
    .modal-close{background:none;border:none;color:var(--muted);cursor:pointer;font-size:22px;line-height:1}
    .modal-body{padding:20px 24px 24px}
    .form-group{margin-bottom:16px}
    .form-label{display:block;font-size:13px;color:var(--muted);margin-bottom:6px}
    .form-input{width:100%;background:var(--surface2);border:1px solid var(--border);border-radius:8px;padding:10px 14px;color:var(--text);font-size:14px;outline:none}
    .form-input:focus{border-color:var(--accent)}
    .form-row{display:grid;grid-template-columns:1fr 1fr;gap:12px}
    .form-actions{display:flex;gap:10px;margin-top:20px}.form-actions .btn{flex:1}
    .detail-overlay{display:none;position:fixed;top:0;right:0;height:100vh;width:100%;max-width:480px;background:var(--surface);border-left:1px solid var(--border);z-index:150;overflow-y:auto;transition:transform .25s;transform:translateX(100%)}
    .detail-overlay.open{display:block;transform:translateX(0)}
    .detail-header{padding:20px;border-bottom:1px solid var(--border);display:flex;align-items:center;gap:12px}
    .detail-avatar{width:52px;height:52px;border-radius:50%;background:var(--surface2);display:flex;align-items:center;justify-content:center;font-size:20px;font-weight:700;color:var(--accent);overflow:hidden}
    .detail-avatar img{width:100%;height:100%;object-fit:cover}
    .detail-body{padding:20px}
    .detail-section{margin-bottom:20px}
    .detail-section-title{font-size:12px;color:var(--muted);text-transform:uppercase;letter-spacing:.5px;margin-bottom:10px}
    .metric-row{display:flex;justify-content:space-between;padding:8px 0;border-bottom:1px solid var(--border);font-size:14px}
    .metric-row:last-child{border-bottom:none}.metric-label{color:var(--muted)}.metric-value{font-weight:600}
    .score-bar-wrap{margin:10px 0}
    .score-bar-label{display:flex;justify-content:space-between;font-size:13px;margin-bottom:5px}
    .score-bar-track{height:8px;background:var(--surface2);border-radius:4px;overflow:hidden}
    .score-bar-fill{height:100%;border-radius:4px;transition:width .4s}
    .history-list{list-style:none}
    .history-item{padding:8px 0;border-bottom:1px solid var(--border);font-size:13px;display:flex;justify-content:space-between;gap:8px}
    .history-item:last-child{border-bottom:none}.history-meta{color:var(--muted);font-size:11px}
    .label-select{background:var(--surface2);border:1px solid var(--border);color:var(--text);padding:8px 12px;border-radius:8px;font-size:14px;width:100%;outline:none}
    .toast{position:fixed;bottom:24px;right:24px;background:var(--surface2);border:1px solid var(--border);border-radius:10px;padding:12px 20px;font-size:14px;z-index:999;transform:translateY(100px);opacity:0;transition:all .25s}
    .toast.show{transform:translateY(0);opacity:1}.toast.success{border-color:var(--green)}.toast.error{border-color:var(--red)}
    .tabs{display:flex;gap:4px;margin-bottom:14px;background:var(--surface2);border-radius:8px;padding:4px}
    .tab-btn{flex:1;padding:7px;border:none;background:none;color:var(--muted);cursor:pointer;border-radius:6px;font-size:13px;font-weight:500}
    .tab-btn.active{background:var(--surface);color:var(--text)}
    .empty-state{text-align:center;padding:60px 20px;color:var(--muted)}
    @media(max-width:768px){.desktop-only{display:none}.detail-overlay{max-width:100%}}
  </style>
</head>
<body>
<header class="header">
  <div class="logo">𝕏 Account Tracker</div>
  <div class="header-spacer"></div>
  <button class="btn btn-primary" onclick="openAddModal()">+ Add Account</button>
</header>
<div class="main">
  <div class="stats-grid">
    <div class="stat-card blue"><div class="stat-label">Total Tracked</div><div class="stat-value" id="statTotal">-</div></div>
    <div class="stat-card green"><div class="stat-label">Legit</div><div class="stat-value" id="statLegit">-</div></div>
    <div class="stat-card red"><div class="stat-label">Scam</div><div class="stat-value" id="statScam">-</div></div>
    <div class="stat-card yellow"><div class="stat-label">Suspicious</div><div class="stat-value" id="statSuspicious">-</div></div>
    <div class="stat-card purple"><div class="stat-label">Username Changes</div><div class="stat-value" id="statChanges">-</div></div>
    <div class="stat-card"><div class="stat-label">Avg Score</div><div class="stat-value" id="statAvg">-</div></div>
  </div>
  <div class="toolbar">
    <input class="search-box" type="text" placeholder="Search username or name..." id="searchInput" oninput="renderTable()" />
    <button class="filter-btn active" onclick="setFilter('all',this)">All</button>
    <button class="filter-btn" onclick="setFilter('legit',this)">✅ Legit</button>
    <button class="filter-btn" onclick="setFilter('scam',this)">🚨 Scam</button>
    <button class="filter-btn" onclick="setFilter('suspicious',this)">⚠️ Suspicious</button>
    <button class="filter-btn" onclick="setFilter('unrated',this)">❓ Unrated</button>
  </div>
  <div class="table-wrap">
    <table>
      <thead><tr>
        <th>Account</th><th>Score</th><th>Label</th>
        <th class="desktop-only">Followers</th><th class="desktop-only">Following</th>
        <th class="desktop-only">Username Changes</th><th class="desktop-only">Last Checked</th>
        <th>Actions</th>
      </tr></thead>
      <tbody id="accountsTable"><tr><td colspan="8"><div class="empty-state">Loading...</div></td></tr></tbody>
    </table>
  </div>
</div>

<!-- Add Modal -->
<div class="modal-overlay" id="addModal">
  <div class="modal">
    <div class="modal-header"><span class="modal-title">Add Account</span><button class="modal-close" onclick="closeModal('addModal')">×</button></div>
    <div class="modal-body">
      <div class="tabs">
        <button class="tab-btn active" onclick="switchTab('auto')">Auto (X API)</button>
        <button class="tab-btn" onclick="switchTab('manual')">Manual Entry</button>
      </div>
      <div id="tab-auto">
        <div class="form-group"><label class="form-label">Username</label><input class="form-input" type="text" id="addUsername" placeholder="@username" /></div>
        <div class="form-group"><label class="form-label">Notes (optional)</label><textarea class="form-input" id="addNotes" rows="2"></textarea></div>
        <p style="font-size:12px;color:var(--muted);margin-bottom:12px">Jika X Bearer Token dikonfigurasi, data diambil otomatis. Jika tidak, ditambahkan sebagai manual.</p>
        <div class="form-actions">
          <button class="btn" onclick="closeModal('addModal')" style="background:var(--surface2)">Cancel</button>
          <button class="btn btn-primary" onclick="addAccount()">Add Account</button>
        </div>
      </div>
      <div id="tab-manual" style="display:none">
        <div class="form-group"><label class="form-label">Username *</label><input class="form-input" type="text" id="mUsername" placeholder="@username" /></div>
        <div class="form-group"><label class="form-label">Display Name</label><input class="form-input" type="text" id="mDisplayName" /></div>
        <div class="form-row">
          <div class="form-group"><label class="form-label">Followers</label><input class="form-input" type="number" id="mFollowers" value="0" /></div>
          <div class="form-group"><label class="form-label">Following</label><input class="form-input" type="number" id="mFollowing" value="0" /></div>
        </div>
        <div class="form-row">
          <div class="form-group"><label class="form-label">Tweets</label><input class="form-input" type="number" id="mTweets" value="0" /></div>
          <div class="form-group"><label class="form-label">Account Created</label><input class="form-input" type="date" id="mCreated" /></div>
        </div>
        <div class="form-group"><label class="form-label" style="display:flex;align-items:center;gap:8px"><input type="checkbox" id="mVerified" /> Verified / Blue Check</label></div>
        <div class="form-group"><label class="form-label">Description</label><textarea class="form-input" id="mDescription" rows="2"></textarea></div>
        <div class="form-group"><label class="form-label">Notes</label><textarea class="form-input" id="mNotes" rows="2"></textarea></div>
        <div class="form-actions">
          <button class="btn" onclick="closeModal('addModal')" style="background:var(--surface2)">Cancel</button>
          <button class="btn btn-primary" onclick="addManual()">Add Account</button>
        </div>
      </div>
    </div>
  </div>
</div>

<!-- Detail Panel -->
<div class="detail-overlay" id="detailPanel"><div id="detailContent"></div></div>
<div id="detailBackdrop" onclick="closeDetail()" style="display:none;position:fixed;inset:0;z-index:149;background:rgba(0,0,0,.3)"></div>
<div class="toast" id="toast"></div>

<script>
const API='';
let allAccounts=[];
let currentFilter='all';
let currentDetail=null;

async function loadAccounts(){
  try{
    const r=await fetch(`${API}/api/accounts`);
    const data=await r.json();
    allAccounts=data.accounts;
    renderTable();
    loadStats();
  }catch(e){showToast('Failed to load accounts','error')}
}

async function loadStats(){
  const r=await fetch(`${API}/api/stats`);
  const s=await r.json();
  document.getElementById('statTotal').textContent=s.total;
  document.getElementById('statLegit').textContent=s.by_label?.legit||0;
  document.getElementById('statScam').textContent=s.by_label?.scam||0;
  document.getElementById('statSuspicious').textContent=s.by_label?.suspicious||0;
  document.getElementById('statChanges').textContent=s.username_changes;
  document.getElementById('statAvg').textContent=s.avg_score;
}

function renderTable(){
  const search=document.getElementById('searchInput').value.toLowerCase();
  const filtered=allAccounts.filter(a=>{
    const ml=currentFilter==='all'||a.label===currentFilter;
    const ms=!search||a.username.toLowerCase().includes(search)||(a.display_name||'').toLowerCase().includes(search);
    return ml&&ms;
  });
  const tbody=document.getElementById('accountsTable');
  if(!filtered.length){tbody.innerHTML=`<tr><td colspan="8"><div class="empty-state">No accounts found</div></td></tr>`;return}
  tbody.innerHTML=filtered.map(a=>`
    <tr>
      <td><div class="user-cell">
        <div class="avatar">${a.profile_image?`<img src="${a.profile_image}" onerror="this.parentElement.textContent='${a.username[0].toUpperCase()}'" />`:`${a.username[0].toUpperCase()}`}</div>
        <div><div class="user-name">${esc(a.display_name||a.username)}</div><div class="user-handle">@${esc(a.username)}</div></div>
      </div></td>
      <td><span class="score-badge ${sc(a.score)}">${a.score}</span></td>
      <td><span class="label-badge label-${a.label}">${le(a.label)} ${a.label}</span></td>
      <td class="desktop-only">${fn(a.followers)}</td>
      <td class="desktop-only">${fn(a.following)}</td>
      <td class="desktop-only">${a.username_changes>0?`<span class="changes-badge">🔄 ${a.username_changes}x</span>`:`<span class="changes-badge none">—</span>`}</td>
      <td class="desktop-only" style="color:var(--muted);font-size:12px">${a.last_checked?fd(a.last_checked):'Never'}</td>
      <td><div style="display:flex;gap:6px">
        <button class="btn btn-primary" style="padding:6px 12px;font-size:12px" onclick="openDetail(${a.id})">View</button>
        <button class="btn" style="padding:6px 12px;font-size:12px;background:var(--surface2)" onclick="refreshAccount(${a.id})">↻</button>
      </div></td>
    </tr>`).join('');
}

function sc(s){return s>=60?'score-high':s>=35?'score-mid':'score-low'}
function le(l){return{legit:'✅',scam:'🚨',suspicious:'⚠️',unrated:'❓'}[l]||'❓'}
function fn(n){if(!n)return'0';if(n>=1e6)return(n/1e6).toFixed(1)+'M';if(n>=1e3)return(n/1e3).toFixed(1)+'K';return n}
function fd(s){return new Date(s+'Z').toLocaleDateString()}
function esc(s){const d=document.createElement('div');d.textContent=s||'';return d.innerHTML}

function setFilter(f,btn){
  currentFilter=f;
  document.querySelectorAll('.filter-btn').forEach(b=>b.classList.remove('active'));
  btn.classList.add('active');
  renderTable();
}

function openAddModal(){document.getElementById('addUsername').value='';document.getElementById('addNotes').value='';document.getElementById('addModal').classList.add('open')}
function closeModal(id){document.getElementById(id).classList.remove('open')}
function switchTab(t){
  document.getElementById('tab-auto').style.display=t==='auto'?'':'none';
  document.getElementById('tab-manual').style.display=t==='manual'?'':'none';
  document.querySelectorAll('.tab-btn').forEach((b,i)=>b.classList.toggle('active',(i===0&&t==='auto')||(i===1&&t==='manual')));
}

async function addAccount(){
  const username=document.getElementById('addUsername').value.trim().replace('@','');
  const notes=document.getElementById('addNotes').value.trim();
  if(!username){showToast('Masukkan username','error');return}
  const btn=event.target;btn.textContent='Adding...';btn.disabled=true;
  try{
    const r=await fetch(`${API}/api/accounts/add`,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({username,notes})});
    const data=await r.json();
    if(!r.ok)throw new Error(data.detail||'Error');
    showToast(`@${username} ditambahkan! Score: ${data.account.score}`,'success');
    closeModal('addModal');loadAccounts();
  }catch(e){showToast(e.message,'error')}
  finally{btn.textContent='Add Account';btn.disabled=false}
}

async function addManual(){
  const username=document.getElementById('mUsername').value.trim().replace('@','');
  if(!username){showToast('Username wajib diisi','error');return}
  const body={username,display_name:document.getElementById('mDisplayName').value,
    followers:+document.getElementById('mFollowers').value||0,following:+document.getElementById('mFollowing').value||0,
    tweets:+document.getElementById('mTweets').value||0,verified:document.getElementById('mVerified').checked,
    created_at_x:document.getElementById('mCreated').value||'',description:document.getElementById('mDescription').value,
    notes:document.getElementById('mNotes').value};
  const btn=event.target;btn.textContent='Adding...';btn.disabled=true;
  try{
    const r=await fetch(`${API}/api/accounts/add-manual`,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)});
    const data=await r.json();
    if(!r.ok)throw new Error(data.detail||'Error');
    showToast(`@${username} ditambahkan! Score: ${data.account.score}`,'success');
    closeModal('addModal');loadAccounts();
  }catch(e){showToast(e.message,'error')}
  finally{btn.textContent='Add Account';btn.disabled=false}
}

async function refreshAccount(id){
  const r=await fetch(`${API}/api/accounts/${id}/refresh`,{method:'POST'});
  const data=await r.json();
  if(data.success){showToast(`Refreshed! Score: ${data.new_score}`,'success');loadAccounts();if(currentDetail===id)openDetail(id)}
  else showToast(data.message||'Refresh gagal','error');
}

async function openDetail(id){
  currentDetail=id;
  const panel=document.getElementById('detailPanel');
  const backdrop=document.getElementById('detailBackdrop');
  document.getElementById('detailContent').innerHTML='<div style="padding:40px;text-align:center;color:var(--muted)">Loading...</div>';
  panel.classList.add('open');backdrop.style.display='block';
  const r=await fetch(`${API}/api/accounts/${id}`);
  const a=await r.json();
  const scoreColor=a.score>=60?'var(--green)':a.score>=35?'var(--yellow)':'var(--red)';
  const bd=a.score_breakdown||{};
  const bars=[{label:'Followers',key:'followers',max:30},{label:'Follower Ratio',key:'ratio',max:20},
    {label:'Account Age',key:'account_age',max:20},{label:'Verified',key:'verified',max:15},{label:'Tweet Activity',key:'tweets',max:15}];
  const uh=a.username_history?.length?a.username_history.map(h=>`<li class="history-item"><span><span style="color:var(--red)">@${esc(h.old_username)}</span> → <span style="color:var(--green)">@${esc(h.new_username)}</span></span><span class="history-meta">${fd(h.changed_at)}</span></li>`).join('')
    :'<li class="history-item" style="color:var(--muted)">Tidak ada perubahan username</li>';
  document.getElementById('detailContent').innerHTML=`
    <div class="detail-header">
      <div class="detail-avatar">${a.profile_image?`<img src="${a.profile_image}" onerror="this.parentElement.textContent='${(a.username||'?')[0].toUpperCase()}'" />`:(a.username||'?')[0].toUpperCase()}</div>
      <div style="flex:1"><div style="font-weight:700;font-size:16px">${esc(a.display_name||a.username)}</div><div style="color:var(--muted);font-size:13px">@${esc(a.username)}</div></div>
      <button onclick="closeDetail()" style="background:none;border:none;color:var(--muted);cursor:pointer;font-size:22px">×</button>
    </div>
    <div class="detail-body">
      <div class="detail-section">
        <div class="detail-section-title">Trust Score</div>
        <div style="display:flex;align-items:center;gap:16px;margin-bottom:12px">
          <div style="font-size:52px;font-weight:800;color:${scoreColor}">${a.score}</div>
          <div><span class="label-badge label-${a.label}">${le(a.label)} ${a.label}</span>${a.verified?'<div style="margin-top:4px;font-size:12px;color:var(--accent)">✓ Verified</div>':''}</div>
        </div>
        ${bars.map(item=>`<div class="score-bar-wrap"><div class="score-bar-label"><span style="color:var(--muted)">${item.label}</span><span>${bd[item.key]||0}/${item.max}</span></div><div class="score-bar-track"><div class="score-bar-fill" style="width:${((bd[item.key]||0)/item.max*100)}%;background:${scoreColor}"></div></div></div>`).join('')}
      </div>
      <div class="detail-section">
        <div class="detail-section-title">Account Metrics</div>
        <div class="metric-row"><span class="metric-label">Followers</span><span class="metric-value">${fn(a.followers)}</span></div>
        <div class="metric-row"><span class="metric-label">Following</span><span class="metric-value">${fn(a.following)}</span></div>
        <div class="metric-row"><span class="metric-label">Tweets</span><span class="metric-value">${fn(a.tweets)}</span></div>
        <div class="metric-row"><span class="metric-label">Created At</span><span class="metric-value">${a.created_at_x?fd(a.created_at_x):'—'}</span></div>
        <div class="metric-row"><span class="metric-label">Last Checked</span><span class="metric-value">${a.last_checked?fd(a.last_checked):'Never'}</span></div>
      </div>
      ${a.description?`<div class="detail-section"><div class="detail-section-title">Bio</div><p style="font-size:13px;color:var(--muted);line-height:1.5">${esc(a.description)}</p></div>`:''}
      <div class="detail-section">
        <div class="detail-section-title">Manual Label</div>
        <select class="label-select" id="labelSelect" onchange="updateLabel(${a.id})">
          <option value="unrated" ${a.label==='unrated'?'selected':''}>❓ Unrated</option>
          <option value="legit" ${a.label==='legit'?'selected':''}>✅ Legit</option>
          <option value="suspicious" ${a.label==='suspicious'?'selected':''}>⚠️ Suspicious</option>
          <option value="scam" ${a.label==='scam'?'selected':''}>🚨 Scam</option>
        </select>
        <textarea class="form-input" id="notesInput" rows="2" placeholder="Notes..." style="margin-top:8px">${esc(a.notes||'')}</textarea>
      </div>
      <div class="detail-section">
        <div class="detail-section-title">Username History (${a.username_history?.length||0} changes)</div>
        <ul class="history-list">${uh}</ul>
      </div>
      ${a.score_history?.length?`<div class="detail-section"><div class="detail-section-title">Score History</div><ul class="history-list">${a.score_history.slice(0,8).map(h=>`<li class="history-item"><span><span class="score-badge ${sc(h.score)}">${h.score}</span> <span class="label-badge label-${h.label}" style="font-size:11px">${h.label}</span></span><span class="history-meta">${fd(h.recorded_at)}</span></li>`).join('')}</ul></div>`:''}
      <div style="display:flex;gap:10px;margin-top:8px">
        <button class="btn btn-primary" style="flex:1" onclick="refreshAccount(${a.id})">↻ Refresh Data</button>
        <button class="btn btn-danger" onclick="deleteAccount(${a.id})">🗑</button>
      </div>
    </div>`;
}

async function updateLabel(id){
  const label=document.getElementById('labelSelect').value;
  const notes=document.getElementById('notesInput').value;
  await fetch(`${API}/api/accounts/${id}/label`,{method:'PATCH',headers:{'Content-Type':'application/json'},body:JSON.stringify({label,notes})});
  showToast('Label updated!','success');loadAccounts();
}

async function deleteAccount(id){
  if(!confirm('Hapus akun ini dari tracking?'))return;
  await fetch(`${API}/api/accounts/${id}`,{method:'DELETE'});
  closeDetail();loadAccounts();showToast('Akun dihapus','success');
}

function closeDetail(){document.getElementById('detailPanel').classList.remove('open');document.getElementById('detailBackdrop').style.display='none';currentDetail=null}

function showToast(msg,type=''){
  const t=document.getElementById('toast');t.textContent=msg;t.className=`toast ${type} show`;
  setTimeout(()=>t.classList.remove('show'),3000);
}

loadAccounts();
setInterval(loadAccounts,60000);
</script>
</body>
</html>
HTMLEOF

# ── ENV FILE ─────────────────────────────────────────
if [ ! -f "$APP_DIR/.env" ]; then
cat > "$APP_DIR/.env" <<EOF
X_BEARER_TOKEN=
DB_PATH=$APP_DIR/backend/tracker.db
FRONTEND_DIR=$APP_DIR/frontend
HOST=0.0.0.0
PORT=8000
EOF
fi

# ── PYTHON VENV ──────────────────────────────────────
info "Setup Python virtual environment..."
python3 -m venv "$VENV_DIR"
"$VENV_DIR/bin/pip" install --upgrade pip -q
"$VENV_DIR/bin/pip" install -r "$APP_DIR/backend/requirements.txt"

# ── TEST ─────────────────────────────────────────────
info "Test backend..."
cd "$APP_DIR/backend"
timeout 5 "$VENV_DIR/bin/python" -c "import fastapi, uvicorn, httpx, pydantic; print('All packages OK')" || err "Package import gagal!"

# ── SYSTEMD ──────────────────────────────────────────
info "Setup systemd service..."
sudo tee /etc/systemd/system/x-tracker.service > /dev/null <<EOF
[Unit]
Description=X Account Tracker
After=network.target

[Service]
Type=simple
User=ubuntu
WorkingDirectory=$APP_DIR/backend
Environment=X_BEARER_TOKEN=
Environment=DB_PATH=$APP_DIR/backend/tracker.db
Environment=FRONTEND_DIR=$APP_DIR/frontend
ExecStart=$VENV_DIR/bin/uvicorn main:app --host 0.0.0.0 --port 8000 --workers 1
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable x-tracker
sudo systemctl restart x-tracker

# ── NGINX ─────────────────────────────────────────────
info "Setup Nginx..."
SERVER_IP=$(curl -s ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')

sudo tee /etc/nginx/sites-available/x-tracker > /dev/null <<EOF
server {
    listen 80;
    server_name $SERVER_IP _;

    root $APP_DIR/frontend;
    index index.html;

    location / {
        try_files \$uri \$uri/ /index.html;
    }
    location /api/ {
        proxy_pass http://127.0.0.1:8000;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_read_timeout 60s;
    }
    location /docs {
        proxy_pass http://127.0.0.1:8000/docs;
        proxy_set_header Host \$host;
    }
}
EOF

sudo ln -sf /etc/nginx/sites-available/x-tracker /etc/nginx/sites-enabled/
sudo rm -f /etc/nginx/sites-enabled/default
sudo nginx -t && sudo systemctl restart nginx

# ── FIREWALL ──────────────────────────────────────────
sudo ufw allow 80/tcp  2>/dev/null || true
sudo ufw allow 22/tcp  2>/dev/null || true

# ── DONE ──────────────────────────────────────────────
sleep 2
echo ""
info "=== SELESAI! ==="
echo ""
sudo systemctl status x-tracker --no-pager | head -10
echo ""
info "Dashboard : http://${SERVER_IP}"
info "API Docs  : http://${SERVER_IP}/docs"
echo ""
warn "Untuk set X Bearer Token:"
warn "  nano $APP_DIR/.env"
warn "  sudo systemctl restart x-tracker"
