import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import codex_glm_windows as app


class HistoryLifecycleTests(unittest.TestCase):
    def test_initialization_does_not_create_an_empty_thread(self):
        client = object.__new__(app.AppServerClient)
        client.pending = {1: "initialize"}
        client.initialized = False
        client.resume_after_start_id = None
        client.send = Mock()
        client.request = Mock(return_value=2)
        client.ui = SimpleNamespace()

        client._handle({"id": 1, "result": {}})

        client.request.assert_called_once_with(
            "thread/list",
            {"limit": 100, "sortKey": "recency_at", "sortDirection": "desc", "modelProviders": ["glm"]},
            "history",
        )
        self.assertTrue(client.initialized)

    def test_first_message_defers_thread_start_until_submission(self):
        client = app.AppServerClient(SimpleNamespace(root=Mock(), inline_event=Mock(), turn_started=Mock()))
        client.initialized = True
        client.process = SimpleNamespace(poll=lambda: None)
        client.thread_id = None
        client.pending_initial_inputs = None
        client._thread_params = Mock(return_value={"cwd": "workspace"})
        client.request = Mock(return_value=9)
        inputs = [{"type": "text", "text": "hello"}]

        client.send_turn(inputs)

        client.request.assert_called_once_with("thread/start", {"cwd": "workspace"}, "start")
        self.assertEqual(client.pending_initial_inputs, inputs)
        client.ui.turn_started.assert_not_called()

    def test_deleted_thread_stays_filtered_after_stale_server_history(self):
        with patch.object(app.CodexGLMWindow, "instances", []), \
             patch.object(app.CodexGLMWindow, "shared_history", {}), \
             patch.object(app.CodexGLMWindow, "shared_history_order", []), \
             patch.object(app.CodexGLMWindow, "deleted_history_ids", {"deleted"}):
            app.CodexGLMWindow.sync_history([
                {"id": "deleted", "cwd": "通用会话", "preview": "未命名会话"},
                {"id": "kept", "cwd": "workspace", "preview": "保留会话"},
            ])

            self.assertNotIn("deleted", app.CodexGLMWindow.shared_history)
            self.assertEqual(app.CodexGLMWindow.shared_history_order, ["kept"])

    def test_deleting_open_thread_releases_every_window(self):
        owner = object.__new__(app.CodexGLMWindow)
        owner.inline_event = Mock()
        owner.client = SimpleNamespace(thread_id="deleted")
        owner.resume_thread_id = "deleted"
        owner.deleting_history_ids = {"deleted"}
        owner.busy = True
        owner.pending_direction_queue = [object()]
        owner.pending_dispatch_token = "queued"
        owner.new_task = Mock()
        other = SimpleNamespace(
            client=SimpleNamespace(thread_id="deleted"), resume_thread_id=None,
            busy=True, pending_direction_queue=[object()], pending_dispatch_token="queued",
            new_task=Mock(), running_thread_ids={"deleted"},
        )
        with patch.object(app.CodexGLMWindow, "_live_windows", return_value=[owner, other]), \
             patch.object(app.CodexGLMWindow, "forget_history"), \
             patch.object(app.CodexGLMWindow, "refresh_running_indicators"), \
             patch.object(app.CodexGLMWindow, "running_thread_ids", {"deleted"}):
            owner.history_deleted({"deleted": None})

        for window in (owner, other):
            self.assertIsNone(window.resume_thread_id)
            self.assertFalse(window.busy)
            self.assertFalse(window.pending_direction_queue)
            self.assertIsNone(window.pending_dispatch_token)
            window.new_task.assert_called_once_with()


if __name__ == "__main__":
    unittest.main()
