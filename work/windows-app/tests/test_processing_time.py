import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import codex_glm_windows as app


class ProcessingTimeTests(unittest.TestCase):
    def test_units_and_missing_legacy_timestamps(self):
        for seconds, expected in [(0, "0秒"), (65.9, "1分钟 5秒"),
                                  (5300, "1小时 28分钟 20秒"), (3600, "1小时 0分钟 0秒")]:
            self.assertEqual(app.processing_time_text(seconds), "已处理 " + expected)
        self.assertEqual(app.processing_duration({"durationMs": 1250}), 1.25)
        self.assertEqual(app.processing_duration({"startedAt": 100, "completedAt": 165}), 65)
        for turn in [{}, {"durationMs": None}, {"durationMs": -1}, {"durationMs": True},
                     {"durationMs": float("nan")}, {"startedAt": 165, "completedAt": 100}]:
            self.assertIsNone(app.processing_duration(turn))

    def test_timer_completion_pause_failure_and_history(self):
        with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {"APPDATA": temporary}):
            root = app.tk.Tk()
            window = app.CodexGLMWindow(root)
            try:
                for timer in root.tk.call("after", "info"):
                    root.after_cancel(timer)
                window._start_processing_timer()
                window.processing_started_at -= 5300
                window._update_processing_timer()
                self.assertEqual(window.processing_hint.cget("text"), "已处理 1小时 28分钟 20秒")
                window.client.completed_turn_duration = 5300
                window.turn_completed("completed")
                window.turn_completed("completed")
                self.assertEqual(window.chat.get("1.0", "end").count("已处理"), 1)
                self.assertIsNone(window.processing_timer)
                self.assertEqual(window.processing_hint.cget("text"), app.COMPOSER_HINT)
                window._start_processing_timer()
                window.client.completed_turn_duration = None
                window.turn_completed("interrupted")
                window._start_processing_timer()
                window.busy = True
                window.turn_failed()
                self.assertEqual(window.chat.get("1.0", "end").count("已处理"), 3)
                window.resume_thread({"turns": [{"items": [], "durationMs": 5300000}]})
                self.assertEqual(window.chat.get("1.0", "end").count("已处理 1小时 28分钟 20秒"), 1)
                window._start_processing_timer()
                window.clear_chat()
                self.assertIsNone(window.processing_timer)
                self.assertIsNone(window.processing_started_at)
            finally:
                window.close_window()
