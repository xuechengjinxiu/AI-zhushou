import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import minimax_video
import store


class Response:
    def __init__(self, data=None, content=b"", status=200):
        self.data = data or {}
        self.content = content
        self.status_code = status

    def raise_for_status(self):
        if self.status_code >= 400:
            raise minimax_video.requests.HTTPError(str(self.status_code))

    def json(self):
        return self.data

    def iter_content(self, chunk_size):
        yield self.content

    def close(self):
        pass


class Session:
    def __init__(self, responses):
        self.responses = iter(responses)
        self.calls = []
        self.headers = {}

    def request(self, method, url, **kwargs):
        self.calls.append((method, url, kwargs))
        return next(self.responses)


class VideoClientTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.db_patch = patch.object(store, "DB", Path(self.temp.name) / "test.sqlite")
        self.db_patch.start()
        store.initialize()
        self.lesson = {"slug": "test-lesson", "video_prompt": "A realistic workspace"}
        self.output = Path(self.temp.name) / "clip.mp4"

    def tearDown(self):
        self.db_patch.stop()
        self.temp.cleanup()

    def test_submit_poll_download_and_resume(self):
        session = Session([
            Response({"ok": True}), Response({"id": "job-123", "status": "queued"}),
            Response({"status": "running"}), Response({"status": "completed", "outputs": [{"index": 0}]}),
            Response(content=b"x" * 2048),
        ])
        client = minimax_video.VideoClient("test-secret", base_url="http://example.test/v1/video", session=session, sleep=lambda _: None)
        self.assertEqual(client.get_clip(self.lesson, self.output), self.output)
        self.assertEqual(self.output.stat().st_size, 2048)
        self.assertEqual(minimax_video.VideoClient.previous_job("test-lesson")["job_id"], "job-123")
        self.assertEqual(session.calls[1][2]["json"], {
            "prompt": "A realistic workspace", "width": 576, "height": 1024, "duration": 8, "turbo": True,
        })
        self.assertEqual(session.headers["Authorization"], "Bearer test-secret")
        self.assertEqual(len(session.calls), 5)
        self.assertEqual(client.get_clip(self.lesson, self.output), self.output)
        self.assertEqual(len(session.calls), 5)

    def test_existing_job_resumes_without_submit(self):
        minimax_video.VideoClient._save_job("test-lesson", "saved-job", "queued")
        session = Session([Response({"status": "completed", "outputs": [{"index": 2}]}), Response(content=b"y" * 2048)])
        client = minimax_video.VideoClient("test-secret", session=session)
        client.get_clip(self.lesson, self.output)
        self.assertEqual([call[0] for call in session.calls], ["GET", "GET"])
        self.assertTrue(session.calls[1][1].endswith("/jobs/saved-job/files/2"))

    def test_queue_full_is_reported_without_saving_a_job(self):
        session = Session([Response({"ok": True}), Response(status=429)])
        client = minimax_video.VideoClient("test-secret", session=session)
        with self.assertRaisesRegex(minimax_video.VideoServiceError, "queue is full"):
            client.get_clip(self.lesson, self.output)
        self.assertIsNone(minimax_video.VideoClient.previous_job("test-lesson"))

    def test_keychain_fallback_and_timeout(self):
        env = {"MINIMAX_VIDEO_KEY": "", "OCR_KEY": "", "AI_DAILY_VIDEO_KEY_FILE": str(Path(self.temp.name) / "missing")}
        with patch.dict(minimax_video.os.environ, env), patch.object(minimax_video.sys, "platform", "darwin"):
            with patch.object(minimax_video.subprocess, "run", return_value=SimpleNamespace(returncode=0, stdout="test-secret\n")):
                self.assertEqual(minimax_video.api_key(), "test-secret")
            with patch.object(minimax_video.subprocess, "run", side_effect=minimax_video.subprocess.TimeoutExpired("security", 10)):
                self.assertEqual(minimax_video.api_key(), "")


if __name__ == "__main__":
    unittest.main()
