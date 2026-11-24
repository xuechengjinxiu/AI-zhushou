"""Community submissions, private preview, and admin session helpers."""

import hashlib
import hmac
import os
import secrets
import shutil
import subprocess
from datetime import datetime, timedelta, timezone
from pathlib import Path

import imageio_ffmpeg
from PIL import Image, ImageOps, UnidentifiedImageError

import store

TOPICS = {"AI 基础", "提示词", "智能体", "工具实践", "创意生成", "开源模型", "行业动态", "研究前沿"}
IMAGE_LIMIT = 10 * 1024 * 1024
VIDEO_LIMIT = 100 * 1024 * 1024
MAX_VIDEO_SECONDS = 600
SESSION_HOURS = 12


class InvalidMedia(ValueError):
    pass


def utc_now():
    return datetime.now(timezone.utc)


def digest(value):
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def admin_key_path():
    return store.DATA / "admin-key"


def ensure_admin_key():
    path = admin_key_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    if not path.exists():
        try:
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        except FileExistsError:
            pass
        else:
            with os.fdopen(fd, "w", encoding="utf-8") as output:
                output.write(secrets.token_urlsafe(32))
    return path


def admin_key():
    configured = os.environ.get("AI_DAILY_ADMIN_KEY", "").strip()
    return configured or ensure_admin_key().read_text(encoding="utf-8").strip()


def login(key):
    if not hmac.compare_digest(key, admin_key()):
        return ""
    token = secrets.token_urlsafe(32)
    expires = (utc_now() + timedelta(hours=SESSION_HOURS)).isoformat()
    with store.connection() as db:
        db.execute("DELETE FROM admin_sessions WHERE expires_at < ?", [utc_now().isoformat()])
        db.execute("INSERT INTO admin_sessions(token_hash, expires_at) VALUES (?, ?)", [digest(token), expires])
    return token


def session_valid(token):
    if not token:
        return False
    with store.connection() as db:
        row = db.execute("SELECT expires_at FROM admin_sessions WHERE token_hash = ?", [digest(token)]).fetchone()
    return bool(row and datetime.fromisoformat(row["expires_at"]) > utc_now())


def logout(token):
    if token:
        with store.connection() as db:
            db.execute("DELETE FROM admin_sessions WHERE token_hash = ?", [digest(token)])


async def save_upload(upload, path, limit):
    total = 0
    with path.open("wb") as output:
        while chunk := await upload.read(1024 * 1024):
            total += len(chunk)
            if total > limit:
                raise InvalidMedia(f"文件不能超过 {limit // (1024 * 1024)} MB")
            output.write(chunk)
    if total < 64:
        raise InvalidMedia("文件为空或无法识别")


def prepare_image(source, destination):
    try:
        with Image.open(source) as opened:
            if opened.format not in {"PNG", "JPEG", "WEBP"}:
                raise InvalidMedia("图片仅支持 PNG、JPEG 或 WebP")
            width, height = opened.size
            if width < 200 or height < 200 or width * height > 24_000_000:
                raise InvalidMedia("图片尺寸需至少 200px，且不超过 2400 万像素")
            image = ImageOps.exif_transpose(opened).convert("RGB")
            image.thumbnail((1440, 2560), Image.Resampling.LANCZOS)
            image.save(destination, "JPEG", quality=88, optimize=True)
    except (UnidentifiedImageError, Image.DecompressionBombError, OSError) as exc:
        raise InvalidMedia("图片无法读取") from exc


def prepare_video(source, destination, poster):
    with source.open("rb") as input_file:
        header = input_file.read(12)
    if not (header[4:8] == b"ftyp" or header[:4] == b"\x1a\x45\xdf\xa3"):
        raise InvalidMedia("视频仅支持 MP4、MOV 或 WebM")
    reader = imageio_ffmpeg.read_frames(str(source))
    try:
        meta = next(reader)
    except (StopIteration, RuntimeError, OSError, ValueError) as exc:
        raise InvalidMedia("视频无法读取") from exc
    finally:
        reader.close()
    duration = float(meta.get("duration") or 0)
    width, height = meta.get("source_size") or (0, 0)
    if duration < 2 or duration > MAX_VIDEO_SECONDS:
        raise InvalidMedia("视频时长需在 2 秒到 10 分钟之间")
    if width < 160 or height < 160 or width * height > 16_000_000:
        raise InvalidMedia("视频分辨率不受支持")
    ffmpeg = imageio_ffmpeg.get_ffmpeg_exe()
    filter_video = "scale=540:960:force_original_aspect_ratio=decrease,pad=540:960:(ow-iw)/2:(oh-ih)/2,fps=24"
    try:
        subprocess.run([ffmpeg, "-y", "-nostdin", "-loglevel", "error", "-i", str(source),
                        "-map", "0:v:0", "-map", "0:a:0?", "-vf", filter_video,
                        "-c:v", "libx264", "-preset", "ultrafast", "-crf", "27", "-pix_fmt", "yuv420p",
                        "-c:a", "aac", "-b:a", "96k", "-movflags", "+faststart", str(destination)],
                       check=True, timeout=300, capture_output=True)
        subprocess.run([ffmpeg, "-y", "-nostdin", "-loglevel", "error", "-ss", "0.5", "-i", str(destination),
                        "-frames:v", "1", "-q:v", "3", str(poster)],
                       check=True, timeout=30, capture_output=True)
    except (OSError, subprocess.SubprocessError) as exc:
        raise InvalidMedia("视频转码失败，请换一个 MP4 文件重试") from exc
    return round(duration)


def create_submission(kind, title, summary, body, topic, author, media_name, poster_name, duration):
    submission_id = media_name.split(".", 1)[0]
    receipt = secrets.token_urlsafe(24)
    with store.connection() as db:
        db.execute("""INSERT INTO submissions
            (id, receipt_hash, kind, title, summary, body, topic, author, media_name, poster_name,
             duration, submitted_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
            [submission_id, digest(receipt), kind, title, summary, body, topic, author,
             media_name, poster_name, duration, utc_now().isoformat()])
    return {"id": submission_id, "receipt": receipt, "status": "pending"}


def receipt_status(items):
    result = []
    with store.connection() as db:
        for item in items[:20]:
            row = db.execute("SELECT id, title, kind, status, review_note, submitted_at, receipt_hash FROM submissions WHERE id = ?",
                             [item["id"]]).fetchone()
            if row and hmac.compare_digest(row["receipt_hash"], digest(item["receipt"])):
                result.append({key: row[key] for key in ("id", "title", "kind", "status", "review_note", "submitted_at")})
    return result


def submissions(status="pending"):
    with store.connection() as db:
        rows = db.execute("""SELECT id, kind, title, summary, body, topic, author, media_name,
            poster_name, duration, status, review_note, submitted_at, reviewed_at
            FROM submissions WHERE status = ? ORDER BY submitted_at DESC LIMIT 100""", [status]).fetchall()
    return [dict(row) for row in rows]


def submission(submission_id):
    with store.connection() as db:
        row = db.execute("""SELECT id, kind, title, summary, body, topic, author, media_name,
            poster_name, duration, status, review_note, submitted_at, reviewed_at
            FROM submissions WHERE id = ?""", [submission_id]).fetchone()
    return dict(row) if row else None


def review(submission_id, decision, note=""):
    if decision not in {"approved", "rejected"}:
        raise ValueError("Invalid review decision")
    media_dir = store.DATA / "media"
    pending_dir = store.DATA / "submissions"
    media_dir.mkdir(parents=True, exist_ok=True)
    copied = []
    with store.connection() as db:
        db.execute("BEGIN IMMEDIATE")
        row = db.execute("SELECT * FROM submissions WHERE id = ?", [submission_id]).fetchone()
        if not row or row["status"] != "pending":
            raise ValueError("Submission is no longer pending")
        if decision == "approved":
            try:
                public_name = secrets.token_hex(16) + Path(row["media_name"]).suffix
                public_media = media_dir / public_name
                shutil.copyfile(pending_dir / row["media_name"], public_media)
                copied.append(public_media)
                poster_url = ""
                if row["poster_name"]:
                    public_poster = media_dir / (secrets.token_hex(16) + ".jpg")
                    shutil.copyfile(pending_dir / row["poster_name"], public_poster)
                    copied.append(public_poster)
                    poster_url = "/media/" + public_poster.name
                now = utc_now().isoformat()
                db.execute("""INSERT INTO content (id, kind, title, summary, topic, source, image_url,
                    video_url, poster_url, published_at, duration, takeaway, body, submission_id)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""", [
                    "submission-" + row["id"], row["kind"], row["title"], row["summary"],
                    row["topic"], row["author"], "/media/" + public_name if row["kind"] == "article" else "",
                    "/media/" + public_name if row["kind"] == "video" else "", poster_url,
                    now, row["duration"], row["summary"], row["body"], row["id"],
                ])
            except Exception:
                for path in copied:
                    path.unlink(missing_ok=True)
                raise
        db.execute("UPDATE submissions SET status = ?, review_note = ?, reviewed_at = ? WHERE id = ?",
                   [decision, note, utc_now().isoformat(), submission_id])
    return decision
