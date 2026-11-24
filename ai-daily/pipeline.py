"""Daily RSS ingestion and narrated lesson rendering."""

import hashlib
import html
import os
import re
import subprocess
import sys
import tempfile
from datetime import datetime, timedelta, timezone
from pathlib import Path
from threading import Lock
from urllib.parse import urlparse
from zoneinfo import ZoneInfo

import feedparser
import imageio_ffmpeg
import requests
from PIL import Image, ImageDraw, ImageFont

from content import LESSONS
from minimax_video import VideoClient, VideoServiceError, api_key
from store import DATA, connection, initialize, upsert

TZ = ZoneInfo("Asia/Shanghai")
LOCK = Lock()
SOURCES = [
    ("Hugging Face", "https://huggingface.co/blog/feed.xml", "开源模型"),
    ("Google AI", "https://blog.google/technology/ai/rss/", "行业动态"),
    ("Google DeepMind", "https://deepmind.google/blog/rss.xml", "研究前沿"),
    ("OpenAI", "https://openai.com/news/rss.xml", "行业动态"),
    ("MIT News AI", "https://news.mit.edu/rss/topic/artificial-intelligence2", "研究前沿"),
]
AI_WORDS = re.compile(r"\b(ai|artificial intelligence|machine learning|llm|model|agent|robot|deep learning|generative)\b", re.I)
TAG_RE = re.compile(r"<[^>]+>")


def now():
    return datetime.now(TZ)


def plain(value):
    value = re.sub(r"<(br|/p|/div)\b[^>]*>", " ", value or "", flags=re.I)
    return re.sub(r"\s+", " ", html.unescape(TAG_RE.sub("", value))).strip()


def safe_url(value):
    return value if value and urlparse(value).scheme == "https" else ""


def published(entry):
    date = entry.get("published_parsed") or entry.get("updated_parsed")
    if date:
        return datetime(*date[:6], tzinfo=timezone.utc).astimezone(TZ)
    return now()


def image_from(entry):
    for key in ("media_thumbnail", "media_content", "links"):
        for media in entry.get(key, []):
            url = safe_url(media.get("url") or media.get("href"))
            if url and (key != "links" or (media.get("type") or "").startswith("image/")):
                return url
    match = re.search(r'<img[^>]+src=["\']([^"\']+)', entry.get("summary", ""), re.I)
    return safe_url(match.group(1)) if match else ""


def collect_articles(session=None):
    session = session or requests.Session()
    total = 0
    errors = []
    for source, feed_url, topic in SOURCES:
        try:
            response = session.get(feed_url, timeout=12, headers={"User-Agent": "AI-Daily/0.1 (+educational feed reader)"})
            response.raise_for_status()
            parsed = feedparser.parse(response.content)
            if not parsed.entries:
                raise ValueError("empty feed")
            for entry in parsed.entries[:80]:
                title = plain(entry.get("title", ""))[:180]
                content = entry.get("content") or []
                summary = plain(entry.get("summary") or entry.get("description") or (content[0].get("value") if content else ""))[:600]
                link = safe_url(entry.get("link", ""))
                date = published(entry)
                if not title or not link or date < now() - timedelta(days=30) or date > now() + timedelta(days=1):
                    continue
                if source == "Google AI" and not AI_WORDS.search(title + " " + summary):
                    continue
                item = {
                    "id": "article-" + hashlib.sha256(link.encode()).hexdigest()[:20],
                    "kind": "article", "title": title,
                    "summary": summary or "打开原文了解完整内容。", "topic": topic,
                    "source": source, "source_url": link, "image_url": image_from(entry),
                    "published_at": date.isoformat(), "takeaway": summary[:240],
                }
                with connection() as db:
                    exists = db.execute("SELECT 1 FROM content WHERE id = ?", [item["id"]]).fetchone()
                upsert(item)
                total += int(not exists)
        except (requests.RequestException, ValueError, OSError) as exc:
            errors.append(f"{source}: {exc}")
    return total, errors


def seed_guides():
    for lesson in LESSONS:
        with connection() as db:
            exists = db.execute("SELECT 1 FROM content WHERE id = ?", [f"guide-{lesson['slug']}"]).fetchone()
        if exists:
            continue
        upsert({
            "id": f"guide-{lesson['slug']}", "kind": "guide", "title": lesson["title"],
            "summary": lesson["summary"], "topic": lesson["topic"], "source": "AI 日课编辑部",
            "published_at": "2026-01-01T00:00:00+08:00", "level": lesson["level"],
            "takeaway": lesson["takeaway"], "example": lesson["example"],
        })


def font(size, bold=False):
    paths = [
        "/System/Library/Fonts/PingFang.ttc",
        "/System/Library/Fonts/Hiragino Sans GB.ttc",
        "/usr/share/fonts/truetype/noto/NotoSansCJK-Regular.ttc",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    ]
    for path in paths:
        if Path(path).exists():
            return ImageFont.truetype(path, size, index=0)
    return ImageFont.load_default()


def wrap(draw, value, face, max_width):
    lines = []
    for paragraph in value.split("\n"):
        line = ""
        for char in paragraph:
            if draw.textlength(line + char, font=face) > max_width and line:
                lines.append(line)
                line = char
            else:
                line += char
        lines.append(line)
    return lines


def slide_image(lesson, index, path, transparent=False):
    width, height = 540, 960
    palettes = [
        ((12, 29, 36), (106, 223, 191), (228, 241, 234)),
        ((31, 33, 42), (245, 196, 100), (246, 242, 226)),
        ((34, 31, 39), (199, 174, 247), (242, 236, 248)),
        ((24, 41, 42), (237, 139, 122), (249, 239, 230)),
    ]
    bg, accent, fg = palettes[index % len(palettes)]
    if transparent:
        bg, accent, fg = (9, 25, 25, 0), (160, 238, 205), (255, 255, 249)
    image = Image.new("RGBA" if transparent else "RGB", (width, height), bg)
    draw = ImageDraw.Draw(image)
    if transparent:
        draw.rectangle((0, 0, width, height), fill=(7, 19, 19, 95))
        draw.rounded_rectangle((20, 195, 520, 560), radius=6, fill=(7, 19, 19, 185))
        draw.rectangle((0, 580, width, height), fill=(7, 19, 19, 255))
        draw.text((300, 76), "AI 生成示意画面", font=font(18), fill=(230, 244, 232, 220))
    regular, bold, small = font(32), font(48, True), font(24)
    draw.rounded_rectangle((40, 44, 112, 50), radius=3, fill=accent)
    draw.text((40, 78), "AI 日课  /  每天学一点", font=small, fill=accent)
    heading, body = lesson["slides"][index]
    y = 230
    for line in wrap(draw, heading, bold, 460):
        draw.text((40, y), line, font=bold, fill=fg)
        y += 65
    y += 46
    for line in wrap(draw, body, regular, 460):
        draw.text((40, y), line, font=regular, fill=fg)
        y += 57
    draw.line((40, 827, 500, 827), fill=accent, width=2)
    draw.text((40, 849), lesson["topic"] + "  ·  " + lesson["level"], font=small, fill=accent)
    draw.text((440, 849), f"{index + 1:02}/04", font=small, fill=accent)
    image.save(path)


def make_video(lesson, run_date, h3_clip=None):
    media = DATA / "media"
    media.mkdir(parents=True, exist_ok=True)
    video_path = media / f"{run_date}-{lesson['slug']}.mp4"
    poster_path = media / f"{run_date}-{lesson['slug']}.jpg"
    if video_path.exists():
        return video_path, poster_path, False
    with tempfile.TemporaryDirectory() as temp:
        folder = Path(temp)
        images = []
        for index in range(4):
            path = folder / f"slide-{index}.png"
            slide_image(lesson, index, path)
            images.append(path)
        Image.open(images[0]).save(poster_path, quality=90)
        concat = folder / "slides.txt"
        concat.write_text("".join(f"file '{path}'\nduration 8\n" for path in images) + f"file '{images[-1]}'\n", encoding="utf-8")
        audio = folder / "voice.aiff"
        voice = []
        if sys.platform == "darwin":
            subprocess.run(["say", "-v", "Tingting", "-r", "225", "-o", str(audio), lesson["narration"]], check=True, timeout=90)
            voice = ["-i", str(audio)]
        ffmpeg = imageio_ffmpeg.get_ffmpeg_exe()
        slides_path = folder / "slides.mp4"
        subprocess.run([ffmpeg, "-y", "-loglevel", "error", "-f", "concat", "-safe", "0", "-i", str(concat),
                        "-an", "-c:v", "libx264", "-preset", "ultrafast", "-crf", "28", "-pix_fmt", "yuv420p",
                        "-r", "15", "-t", "32", str(slides_path)], check=True, timeout=180)
        visual_path = slides_path
        if h3_clip:
            joined_path = folder / "visual.mp4"
            overlay_path = folder / "intro-overlay.png"
            slide_image(lesson, 0, overlay_path, transparent=True)
            # The generated clip carries slide one; slides two through four keep the 32s lesson length.
            filter_complex = (
                "[0:v]trim=duration=8,scale=540:960:force_original_aspect_ratio=increase,crop=540:960,"
                "fps=15,format=yuv420p,setsar=1,setpts=PTS-STARTPTS[base];"
                "[base][1:v]overlay=shortest=1,format=yuv420p,setpts=PTS-STARTPTS[a];"
                "[2:v]trim=start=8,scale=540:960,fps=15,format=yuv420p,setsar=1,setpts=PTS-STARTPTS[b];"
                "[a][b]concat=n=2:v=1:a=0[out]"
            )
            try:
                subprocess.run([ffmpeg, "-y", "-loglevel", "error", "-ss", "0", "-t", "8", "-i", str(h3_clip),
                                "-loop", "1", "-t", "8", "-i", str(overlay_path), "-i", str(slides_path),
                                "-filter_complex", filter_complex, "-map", "[out]", "-an",
                                "-c:v", "libx264", "-preset", "ultrafast", "-crf", "28", "-pix_fmt", "yuv420p",
                                str(joined_path)], check=True, timeout=240)
                visual_path = joined_path
            except (OSError, subprocess.SubprocessError) as exc:
                print(f"H3 clip could not be combined; using slides: {exc}", file=sys.stderr)
                h3_clip = None
        command = [ffmpeg, "-y", "-loglevel", "error", "-i", str(visual_path)] + voice + ["-map", "0:v:0"]
        if voice:
            command += ["-map", "1:a:0", "-c:a", "aac", "-b:a", "96k"]
        command += ["-c:v", "copy", "-t", "32", "-movflags", "+faststart", str(video_path)]
        try:
            subprocess.run(command, check=True, timeout=180)
            if h3_clip:
                try:
                    subprocess.run([ffmpeg, "-y", "-loglevel", "error", "-ss", "0.5", "-i", str(visual_path),
                                    "-frames:v", "1", "-q:v", "3", str(poster_path)], check=True, timeout=30)
                except (OSError, subprocess.SubprocessError):
                    pass
        except Exception:
            video_path.unlink(missing_ok=True)
            poster_path.unlink(missing_ok=True)
            raise
    return video_path, poster_path, bool(h3_clip)


def create_daily_video(run_date):
    with connection() as db:
        completed = {row[0] for row in db.execute("SELECT id FROM content WHERE kind = 'video'")}
    lesson = next((item for item in LESSONS if f"guide-{item['slug']}" not in completed), None)
    if lesson is None:
        return False, ""
    h3_clip = None
    h3_error = ""
    key = api_key()
    if key:
        try:
            h3_clip = VideoClient(key).get_clip(lesson, DATA / "media" / f"{lesson['slug']}-h3.mp4")
        except (VideoServiceError, requests.RequestException, ValueError, OSError) as exc:
            h3_error = str(exc)
    video, poster, used_h3 = make_video(lesson, run_date, h3_clip=h3_clip)
    if h3_clip and not used_h3:
        h3_error = "clip could not be combined with lesson"
    upsert({
        "id": f"guide-{lesson['slug']}", "kind": "video", "title": lesson["title"],
        "summary": lesson["summary"], "topic": lesson["topic"], "source": "AI 日课编辑部",
        "video_url": f"/media/{video.name}", "poster_url": f"/media/{poster.name}",
        "published_at": now().isoformat(), "duration": 32, "level": lesson["level"],
        "takeaway": lesson["takeaway"], "example": lesson["example"],
    })
    return True, h3_error


def run_daily(force=False):
    initialize()
    seed_guides()
    run_date = now().date().isoformat()
    if not LOCK.acquire(blocking=False):
        return None
    try:
        with connection() as db:
            existing = db.execute("SELECT 1 FROM job_runs WHERE run_date = ?", [run_date]).fetchone()
        if existing and not force:
            return None
        video_created = False
        errors = []
        try:
            video_created, h3_error = create_daily_video(run_date)
            if h3_error:
                errors.append(f"H3: {h3_error}")
        except (OSError, subprocess.SubprocessError, ValueError) as exc:
            errors.append(f"video: {exc}")
        added, source_errors = collect_articles()
        errors.extend(source_errors)
        with connection() as db:
            db.execute("""INSERT INTO job_runs(run_date, articles_added, video_created, error, finished_at)
                VALUES (?, ?, ?, ?, CURRENT_TIMESTAMP) ON CONFLICT(run_date) DO UPDATE SET
                articles_added=excluded.articles_added, video_created=excluded.video_created,
                error=excluded.error, finished_at=excluded.finished_at""",
                [run_date, added, int(video_created), " | ".join(errors)[:1000]])
        return {"articles_added": added, "video_created": video_created, "errors": errors}
    finally:
        LOCK.release()


if __name__ == "__main__":
    result = run_daily(force="--force" in sys.argv)
    print(result or "Already ran today")
