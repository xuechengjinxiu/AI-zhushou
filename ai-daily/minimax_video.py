"""Small H3 video API client with resumable jobs and bounded downloads."""

import os
import subprocess
import sys
import time
from pathlib import Path
from urllib.parse import urlparse

import requests

from store import connection

DEFAULT_URL = "http://hs.wwszxc.tax:40119/v1/video"
DEFAULT_KEY_FILE = Path.home() / "Library" / "Application Support" / "AI-Daily" / "video-key"
MAX_BYTES = 150 * 1024 * 1024


class VideoServiceError(RuntimeError):
    pass


def api_key():
    for name in ("MINIMAX_VIDEO_KEY", "OCR_KEY"):
        value = os.environ.get(name, "").strip()
        if value:
            return value
    path = Path(os.environ.get("AI_DAILY_VIDEO_KEY_FILE", DEFAULT_KEY_FILE)).expanduser()
    if path.is_file():
        try:
            return path.read_text(encoding="utf-8").strip()
        except OSError:
            return ""
    if sys.platform == "darwin":
        import pwd

        try:
            result = subprocess.run(
                ["/usr/bin/security", "find-generic-password", "-w", "-a", pwd.getpwuid(os.getuid()).pw_name,
                 "-s", "unlimited-ocr-api-key"], capture_output=True, text=True, timeout=10,
            )
        except (OSError, subprocess.TimeoutExpired):
            return ""
        if result.returncode == 0:
            return result.stdout.strip()
    return ""


class VideoClient:
    def __init__(self, key, base_url=None, session=None, sleep=time.sleep):
        self.base_url = (base_url or os.environ.get("MINIMAX_VIDEO_URL") or DEFAULT_URL).rstrip("/")
        if urlparse(self.base_url).scheme not in ("http", "https"):
            raise ValueError("Video API URL must use http or https")
        self.session = session or requests.Session()
        self.session.headers.update({"Authorization": f"Bearer {key}"})
        self.sleep = sleep

    def _request(self, method, path, **kwargs):
        try:
            response = self.session.request(method, self.base_url + path, timeout=(10, 60), **kwargs)
        except requests.RequestException as exc:
            raise VideoServiceError(f"H3 network error: {exc}") from exc
        if response.status_code == 429:
            raise VideoServiceError("H3 queue is full (429)")
        try:
            response.raise_for_status()
        except requests.HTTPError as exc:
            raise VideoServiceError(f"H3 HTTP {response.status_code} on {path}") from exc
        return response

    def health(self):
        return self._request("GET", "/health").json()

    def submit(self, slug, prompt):
        self.health()
        response = self._request("POST", "/jobs", json={
            "prompt": prompt, "width": 576, "height": 1024, "duration": 8,
            "turbo": True,
        })
        data = response.json()
        job_id = data.get("id")
        if not isinstance(job_id, str) or not job_id:
            raise VideoServiceError("H3 job response has no id")
        self._save_job(slug, job_id, data.get("status", "queued"))
        return job_id

    @staticmethod
    def _save_job(slug, job_id, status):
        with connection() as db:
            db.execute("""INSERT INTO video_jobs(lesson_slug, job_id, status, updated_at)
                VALUES (?, ?, ?, CURRENT_TIMESTAMP) ON CONFLICT(lesson_slug) DO UPDATE SET
                job_id=excluded.job_id, status=excluded.status, updated_at=excluded.updated_at""",
                [slug, job_id, status])

    @staticmethod
    def previous_job(slug):
        with connection() as db:
            row = db.execute("SELECT job_id, status FROM video_jobs WHERE lesson_slug = ?", [slug]).fetchone()
        return dict(row) if row else None

    def wait_for_output(self, slug, job_id, max_wait=900, interval=10):
        deadline = time.monotonic() + max_wait
        while True:
            data = self._request("GET", f"/jobs/{job_id}").json()
            status = data.get("status", "")
            self._save_job(slug, job_id, status)
            if status == "completed":
                outputs = data.get("outputs") or []
                if not outputs or not isinstance(outputs[0].get("index"), int):
                    raise VideoServiceError("H3 job completed without an output index")
                return outputs[0]["index"]
            if status == "failed":
                raise VideoServiceError("H3 job failed")
            if status not in ("queued", "running"):
                raise VideoServiceError(f"Unexpected H3 job status: {status}")
            if time.monotonic() + interval >= deadline:
                raise VideoServiceError(f"H3 job {job_id} did not finish within {max_wait}s")
            self.sleep(interval)

    def download(self, job_id, index, destination):
        destination = Path(destination)
        destination.parent.mkdir(parents=True, exist_ok=True)
        temp = destination.with_suffix(destination.suffix + ".part")
        response = self._request("GET", f"/jobs/{job_id}/files/{index}", stream=True)
        size = 0
        try:
            with temp.open("wb") as file:
                for chunk in response.iter_content(chunk_size=1024 * 1024):
                    size += len(chunk)
                    if size > MAX_BYTES:
                        raise VideoServiceError("H3 video exceeds 150 MiB")
                    file.write(chunk)
            if size < 1024:
                raise VideoServiceError("H3 video download is empty")
            temp.replace(destination)
        finally:
            response.close()
            temp.unlink(missing_ok=True)
        return destination

    def get_clip(self, lesson, destination):
        destination = Path(destination)
        if destination.exists() and destination.stat().st_size > 1024:
            return destination
        slug = lesson["slug"]
        previous = self.previous_job(slug)
        if previous and previous["status"] == "failed":
            previous = None
        job_id = previous["job_id"] if previous else self.submit(slug, lesson["video_prompt"])
        index = self.wait_for_output(slug, job_id)
        return self.download(job_id, index, destination)
