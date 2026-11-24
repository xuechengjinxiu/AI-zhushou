import os
import sqlite3
from pathlib import Path

ROOT = Path(__file__).resolve().parent
DATA = Path(os.environ.get("AI_DAILY_DATA", ROOT / "data"))
DB = DATA / "content.sqlite"


def connection():
    DATA.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(DB, timeout=30)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA journal_mode=WAL")
    return db


def initialize():
    with connection() as db:
        db.executescript("""
            CREATE TABLE IF NOT EXISTS content (
                id TEXT PRIMARY KEY,
                kind TEXT NOT NULL,
                title TEXT NOT NULL,
                summary TEXT NOT NULL,
                topic TEXT NOT NULL,
                source TEXT NOT NULL,
                source_url TEXT NOT NULL DEFAULT '',
                image_url TEXT NOT NULL DEFAULT '',
                video_url TEXT NOT NULL DEFAULT '',
                poster_url TEXT NOT NULL DEFAULT '',
                published_at TEXT NOT NULL,
                duration INTEGER NOT NULL DEFAULT 0,
                level TEXT NOT NULL DEFAULT '',
                takeaway TEXT NOT NULL DEFAULT '',
                example TEXT NOT NULL DEFAULT '',
                created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
            );
            CREATE TABLE IF NOT EXISTS events (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                client_id TEXT NOT NULL,
                content_id TEXT NOT NULL,
                action TEXT NOT NULL,
                created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
            );
            CREATE INDEX IF NOT EXISTS idx_events_client ON events(client_id, content_id);
            CREATE TABLE IF NOT EXISTS job_runs (
                run_date TEXT PRIMARY KEY,
                articles_added INTEGER NOT NULL DEFAULT 0,
                video_created INTEGER NOT NULL DEFAULT 0,
                error TEXT NOT NULL DEFAULT '',
                finished_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
            );
            CREATE TABLE IF NOT EXISTS video_jobs (
                lesson_slug TEXT PRIMARY KEY,
                job_id TEXT NOT NULL,
                status TEXT NOT NULL,
                updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
            );
            CREATE TABLE IF NOT EXISTS submissions (
                id TEXT PRIMARY KEY,
                receipt_hash TEXT NOT NULL,
                kind TEXT NOT NULL,
                title TEXT NOT NULL,
                summary TEXT NOT NULL,
                body TEXT NOT NULL DEFAULT '',
                topic TEXT NOT NULL,
                author TEXT NOT NULL,
                media_name TEXT NOT NULL,
                poster_name TEXT NOT NULL DEFAULT '',
                duration INTEGER NOT NULL DEFAULT 0,
                status TEXT NOT NULL DEFAULT 'pending',
                review_note TEXT NOT NULL DEFAULT '',
                submitted_at TEXT NOT NULL,
                reviewed_at TEXT NOT NULL DEFAULT ''
            );
            CREATE INDEX IF NOT EXISTS idx_submissions_status ON submissions(status, submitted_at);
            CREATE TABLE IF NOT EXISTS admin_sessions (
                token_hash TEXT PRIMARY KEY,
                expires_at TEXT NOT NULL
            );
        """)
        columns = {row[1] for row in db.execute("PRAGMA table_info(content)")}
        if "body" not in columns:
            db.execute("ALTER TABLE content ADD COLUMN body TEXT NOT NULL DEFAULT ''")
        if "submission_id" not in columns:
            db.execute("ALTER TABLE content ADD COLUMN submission_id TEXT NOT NULL DEFAULT ''")


def upsert(item):
    columns = list(item)
    updates = ", ".join(f"{name}=excluded.{name}" for name in columns if name != "id")
    with connection() as db:
        db.execute(
            f"INSERT INTO content ({', '.join(columns)}) VALUES ({', '.join('?' for _ in columns)}) "
            f"ON CONFLICT(id) DO UPDATE SET {updates}",
            [item[name] for name in columns],
        )


def feed(tab="recommend", topic="all", query="", client_id="", limit=60, ids=None):
    conditions = []
    params = []
    if tab == "lessons":
        conditions.append("kind IN ('video', 'guide')")
    elif tab == "latest":
        conditions.append("(kind = 'article' OR submission_id != '')")
    if ids is not None:
        if not ids:
            return []
        conditions.append(f"id IN ({', '.join('?' for _ in ids)})")
        params.extend(ids)
    if topic != "all":
        conditions.append("topic = ?")
        params.append(topic)
    if query:
        conditions.append("(title LIKE ? OR summary LIKE ? OR source LIKE ?)")
        params.extend([f"%{query}%"] * 3)
    where = "WHERE " + " AND ".join(conditions) if conditions else ""
    with connection() as db:
        rows = [dict(row) for row in db.execute(
            f"SELECT * FROM content {where} ORDER BY datetime(published_at) DESC LIMIT ?", params + [max(limit, 500) if tab == 'recommend' and ids is None else limit]
        )]
        if tab == "recommend" and ids is None:
            interests = {row["topic"]: row["score"] for row in db.execute("""
                SELECT c.topic, SUM(CASE e.action WHEN 'like' THEN 4 WHEN 'save' THEN 3
                    WHEN 'complete' THEN 2 ELSE 1 END) AS score
                FROM events e JOIN content c ON e.content_id = c.id
                WHERE e.client_id = ? GROUP BY c.topic
            """, [client_id])}
            lessons = [row for row in rows if row["kind"] in ("video", "guide")]
            articles = [row for row in rows if row["kind"] == "article"]
            lessons.sort(key=lambda row: (row["kind"] == "video", interests.get(row["topic"], 0), row["published_at"]), reverse=True)
            articles.sort(key=lambda row: (min(interests.get(row["topic"], 0), 12), row["published_at"]), reverse=True)
            mixed = []
            while lessons or articles:
                if lessons:
                    mixed.append(lessons.pop(0))
                for _ in range(3):
                    if articles:
                        mixed.append(articles.pop(0))
                if len(mixed) >= limit:
                    break
            rows = mixed
    return rows[:limit]


def status():
    with connection() as db:
        counts = dict(db.execute("SELECT kind, COUNT(*) FROM content GROUP BY kind").fetchall())
        last = db.execute("SELECT * FROM job_runs ORDER BY run_date DESC LIMIT 1").fetchone()
    return {"counts": counts, "last_run": dict(last) if last else None}
