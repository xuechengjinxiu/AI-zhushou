import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import patch

import moderation
import store


class ModerationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.data = Path(self.temp.name)
        self.patches = [
            patch.object(store, "DATA", self.data),
            patch.object(store, "DB", self.data / "content.sqlite"),
            patch.object(moderation, "utc_now", return_value=datetime(2026, 11, 9, 10, 30, tzinfo=timezone.utc)),
        ]
        for active in self.patches:
            active.start()
        store.initialize()
        (self.data / "submissions").mkdir()

    def tearDown(self):
        for active in reversed(self.patches):
            active.stop()
        self.temp.cleanup()

    def submit(self, media_name):
        (self.data / "submissions" / media_name).write_bytes(b"fixture image")
        return moderation.create_submission(
            "article", "AI 入门图文教程", "用一个实例解释模型输入和输出",
            "第一步准备输入。第二步观察结果。第三步核对输出并记录问题。", "AI 基础", "测试作者",
            media_name, "", 0,
        )

    def test_approved_submission_appears_first_in_latest_and_status_needs_receipt(self):
        store.upsert({
            "id": "article-earlier", "kind": "article", "title": "Earlier article",
            "summary": "Earlier", "topic": "AI 基础", "source": "RSS",
            "published_at": "2026-11-09T18:00:00+08:00",
        })
        created = self.submit("a" * 32 + ".jpg")
        self.assertEqual(store.feed(tab="latest")[0]["id"], "article-earlier")
        self.assertEqual(moderation.receipt_status([{"id": created["id"], "receipt": "wrong"}]), [])
        self.assertEqual(moderation.review(created["id"], "approved"), "approved")
        latest = store.feed(tab="latest")
        self.assertEqual(latest[0]["id"], "submission-" + created["id"])
        self.assertEqual(latest[0]["source"], "测试作者")
        self.assertTrue((self.data / latest[0]["image_url"].lstrip("/")).is_file())
        self.assertEqual(moderation.receipt_status([created])[0]["status"], "approved")

    def test_rejected_submission_stays_private(self):
        created = self.submit("b" * 32 + ".jpg")
        moderation.review(created["id"], "rejected", "主题与平台内容不符")
        self.assertEqual(store.feed(tab="latest"), [])
        status = moderation.receipt_status([created])[0]
        self.assertEqual(status["status"], "rejected")
        self.assertEqual(status["review_note"], "主题与平台内容不符")
        with self.assertRaisesRegex(ValueError, "no longer pending"):
            moderation.review(created["id"], "approved")


if __name__ == "__main__":
    unittest.main()
