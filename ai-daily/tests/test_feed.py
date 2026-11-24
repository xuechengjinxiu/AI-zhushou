import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import patch

import store
from pipeline import seed_guides


class FeedTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.db_patch = patch.object(store, "DB", Path(self.temp.name) / "content.sqlite")
        self.db_patch.start()
        store.initialize()
        seed_guides()

    def tearDown(self):
        self.db_patch.stop()
        self.temp.cleanup()

    def test_recommendation_keeps_lessons_visible_among_many_articles(self):
        for number in range(75):
            store.upsert({
                "id": f"article-{number}", "kind": "article", "title": f"Article {number}",
                "summary": "Summary", "topic": "研究前沿", "source": "Test RSS",
                "source_url": f"https://example.org/{number}",
                "published_at": (datetime.now(timezone.utc) - timedelta(hours=number)).isoformat(),
            })
        recommended = store.feed(limit=60)
        latest = store.feed(tab="latest", limit=60)
        lessons = store.feed(tab="lessons", limit=60)
        self.assertEqual(len(recommended), 60)
        self.assertEqual(recommended[0]["kind"], "guide")
        self.assertEqual(len([item for item in recommended if item["kind"] == "guide"]), 6)
        self.assertTrue(all(item["kind"] == "article" for item in latest))
        self.assertEqual(len(lessons), 6)

    def test_saved_ids_can_reach_items_outside_current_page(self):
        selected = store.feed(ids=["guide-image-prompt"], limit=60)
        self.assertEqual([item["id"] for item in selected], ["guide-image-prompt"])


if __name__ == "__main__":
    unittest.main()
