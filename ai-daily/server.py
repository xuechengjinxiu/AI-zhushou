import asyncio
import os
import secrets
import threading
import time
from contextlib import asynccontextmanager
from pathlib import Path
from threading import Lock
from urllib.parse import urlparse

from fastapi import FastAPI, File, Form, HTTPException, Query, Request, Response, UploadFile
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, Field

import moderation
from pipeline import run_daily, seed_guides
from store import DATA, ROOT, connection, feed, initialize, status

ADMIN_COOKIE = "ai_daily_admin_session"
LOGIN_LOCK = Lock()
FAILED_LOGINS = {}


def scheduler():
    while True:
        try:
            run_daily()
        except Exception as exc:
            print(f"Daily job failed: {exc}", flush=True)
        time.sleep(300)


@asynccontextmanager
async def lifespan(app):
    initialize()
    seed_guides()
    moderation.ensure_admin_key()
    if os.environ.get("AI_DAILY_SCHEDULER", "1") == "1":
        threading.Thread(target=scheduler, daemon=True, name="daily-content-worker").start()
    yield


app = FastAPI(title="AI 日课", lifespan=lifespan)
DATA.mkdir(parents=True, exist_ok=True)
(DATA / "media").mkdir(parents=True, exist_ok=True)
app.mount("/media", StaticFiles(directory=DATA / "media"), name="media")
app.mount("/static", StaticFiles(directory=ROOT / "static"), name="static")


class Event(BaseModel):
    client_id: str = Field(min_length=8, max_length=80)
    content_id: str = Field(min_length=5, max_length=100)
    action: str


class LoginRequest(BaseModel):
    key: str = Field(min_length=1, max_length=200)


class ReviewRequest(BaseModel):
    decision: str
    note: str = Field(default="", max_length=500)


class Receipt(BaseModel):
    id: str = Field(min_length=16, max_length=64)
    receipt: str = Field(min_length=16, max_length=100)


class ReceiptRequest(BaseModel):
    items: list[Receipt] = Field(max_length=20)


def check_origin(request):
    origin = request.headers.get("origin")
    if origin:
        parsed = urlparse(origin)
        if parsed.scheme != request.url.scheme or parsed.netloc != request.headers.get("host"):
            raise HTTPException(403, "Origin is not allowed")


def require_admin(request):
    if not moderation.session_valid(request.cookies.get(ADMIN_COOKIE, "")):
        raise HTTPException(401, "Administrator login required")


@app.middleware("http")
async def upload_size_guard(request, call_next):
    if request.url.path == "/api/submissions" and request.method == "POST":
        length = request.headers.get("content-length")
        if length and length.isdigit() and int(length) > moderation.VIDEO_LIMIT + 1024 * 1024:
            return JSONResponse({"detail": "上传文件不能超过 100 MB"}, status_code=413)
    response = await call_next(request)
    if request.url.path.startswith("/api/admin"):
        response.headers["Cache-Control"] = "no-store"
    return response


@app.get("/api/feed")
def get_feed(
    tab: str = Query("recommend", pattern="^(recommend|latest|lessons)$"),
    topic: str = Query("all", max_length=30),
    q: str = Query("", max_length=100),
    client_id: str = Query("", max_length=80),
    ids: str = Query("", max_length=4000),
):
    selected = [item for item in ids.split(",") if item] if ids else None
    if selected is not None and (len(selected) > 100 or any(len(item) > 100 for item in selected)):
        raise HTTPException(400, "Too many saved items")
    return {"items": feed(tab, topic, q, client_id, ids=selected), "status": status()}


@app.get("/api/status")
def get_status():
    return status()


@app.post("/api/events", status_code=204)
def record_event(event: Event):
    if event.action not in {"view", "like", "save", "complete", "open"}:
        raise HTTPException(400, "Unknown action")
    with connection() as db:
        if not db.execute("SELECT 1 FROM content WHERE id = ?", [event.content_id]).fetchone():
            raise HTTPException(404, "Content not found")
        db.execute("INSERT INTO events(client_id, content_id, action) VALUES (?, ?, ?)",
                   [event.client_id, event.content_id, event.action])


@app.post("/api/submissions", status_code=201)
async def submit_content(
    request: Request,
    kind: str = Form(...),
    title: str = Form(...),
    summary: str = Form(...),
    body: str = Form(""),
    topic: str = Form(...),
    author: str = Form(...),
    media: UploadFile = File(...),
):
    check_origin(request)
    kind, title, summary, body, topic, author = (value.strip() for value in (kind, title, summary, body, topic, author))
    if kind not in {"article", "video"} or topic not in moderation.TOPICS:
        raise HTTPException(422, "投稿类型或话题不支持")
    if not (2 <= len(author) <= 40 and 5 <= len(title) <= 120 and 15 <= len(summary) <= 280):
        raise HTTPException(422, "请检查昵称、标题和简介长度")
    if len(body) > 5000 or (kind == "article" and len(body) < 50):
        raise HTTPException(422, "图文正文至少 50 字，最多 5000 字")
    pending_dir = DATA / "submissions"
    pending_dir.mkdir(parents=True, exist_ok=True)
    submission_id = secrets.token_hex(16)
    incoming = pending_dir / f"{submission_id}.upload"
    media_name = submission_id + (".jpg" if kind == "article" else ".mp4")
    poster_name = submission_id + "-poster.jpg" if kind == "video" else ""
    normalized = pending_dir / media_name
    poster = pending_dir / poster_name if poster_name else None
    try:
        await moderation.save_upload(media, incoming, moderation.IMAGE_LIMIT if kind == "article" else moderation.VIDEO_LIMIT)
        if kind == "article":
            await asyncio.to_thread(moderation.prepare_image, incoming, normalized)
            duration = 0
        else:
            duration = await asyncio.to_thread(moderation.prepare_video, incoming, normalized, poster)
        return moderation.create_submission(kind, title, summary, body, topic, author,
                                            media_name, poster_name, duration)
    except moderation.InvalidMedia as exc:
        raise HTTPException(422, str(exc)) from exc
    finally:
        await media.close()
        incoming.unlink(missing_ok=True)
        with connection() as db:
            created = db.execute("SELECT 1 FROM submissions WHERE id = ?", [submission_id]).fetchone()
        if not created:
            normalized.unlink(missing_ok=True)
            if poster:
                poster.unlink(missing_ok=True)


@app.post("/api/submissions/status")
def get_submission_status(request: Request, payload: ReceiptRequest):
    check_origin(request)
    return {"items": moderation.receipt_status([item.model_dump() for item in payload.items])}


@app.post("/api/admin/login")
def admin_login(request: Request, payload: LoginRequest, response: Response):
    check_origin(request)
    client = request.client.host if request.client else "unknown"
    with LOGIN_LOCK:
        recent = [when for when in FAILED_LOGINS.get(client, []) if time.monotonic() - when < 900]
        FAILED_LOGINS[client] = recent
        if len(recent) >= 5:
            raise HTTPException(429, "登录尝试过多，请稍后再试")
    token = moderation.login(payload.key)
    if not token:
        with LOGIN_LOCK:
            FAILED_LOGINS.setdefault(client, []).append(time.monotonic())
        raise HTTPException(401, "管理员口令错误")
    with LOGIN_LOCK:
        FAILED_LOGINS.pop(client, None)
    response.set_cookie(ADMIN_COOKIE, token, max_age=12 * 3600, path="/api/admin",
                        httponly=True, samesite="strict", secure=request.url.scheme == "https")
    return {"authenticated": True}


@app.get("/api/admin/me")
def admin_me(request: Request):
    require_admin(request)
    return {"authenticated": True}


@app.post("/api/admin/logout")
def admin_logout(request: Request, response: Response):
    check_origin(request)
    require_admin(request)
    moderation.logout(request.cookies.get(ADMIN_COOKIE, ""))
    response.delete_cookie(ADMIN_COOKIE, path="/api/admin")
    return {"authenticated": False}


@app.get("/api/admin/submissions")
def admin_submissions(request: Request, review_status: str = Query("pending", pattern="^(pending|approved|rejected)$")):
    require_admin(request)
    with connection() as db:
        counts = dict(db.execute("SELECT status, COUNT(*) FROM submissions GROUP BY status").fetchall())
    return {"items": moderation.submissions(review_status), "counts": counts}


@app.get("/api/admin/submissions/{submission_id}/media")
def admin_submission_media(request: Request, submission_id: str, poster: bool = False):
    require_admin(request)
    item = moderation.submission(submission_id)
    if not item:
        raise HTTPException(404, "投稿不存在")
    name = item["poster_name"] if poster else item["media_name"]
    if not name:
        raise HTTPException(404, "媒体不存在")
    path = DATA / "submissions" / name
    if path.parent.resolve() != (DATA / "submissions").resolve() or not path.is_file():
        raise HTTPException(404, "媒体不存在")
    return FileResponse(path, headers={"Cache-Control": "no-store"})


@app.post("/api/admin/submissions/{submission_id}/review")
def admin_review(request: Request, submission_id: str, payload: ReviewRequest):
    check_origin(request)
    require_admin(request)
    if payload.decision not in {"approved", "rejected"}:
        raise HTTPException(422, "审核决定不支持")
    note = payload.note.strip()
    if payload.decision == "rejected" and len(note) < 5:
        raise HTTPException(422, "驳回时请填写至少 5 字的原因")
    try:
        decision = moderation.review(submission_id, payload.decision, note)
    except ValueError as exc:
        raise HTTPException(409, str(exc)) from exc
    return {"status": decision}


@app.get("/")
def index():
    return FileResponse(ROOT / "static" / "index.html")


@app.get("/admin")
def admin_page():
    return FileResponse(ROOT / "static" / "admin.html")


@app.get("/vendor/lucide.js")
def lucide_script():
    return FileResponse(ROOT / "node_modules" / "lucide" / "dist" / "umd" / "lucide.min.js", media_type="text/javascript")
