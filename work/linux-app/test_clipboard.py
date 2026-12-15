"""Linux clipboard regression: stalled owners cannot block Tk or closing."""
import subprocess
import sys
import threading
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

here = Path(__file__).resolve().parent
if not (here / "codex_glm_windows.py").is_file():
    sys.path.insert(0, str(here.parent / "windows-app"))
import codex_glm_windows as app


class ClipboardTests(unittest.TestCase):
    def setUp(self):
        self.startup_patch = patch.object(app.CodexGLMWindow, 'startup')
        self.startup_patch.start()
        self.root = app.tk.Tk()
        self.window = app.CodexGLMWindow(self.root)
        self.root.update()

    def tearDown(self):
        if not self.window.closed:
            self.window.close_window()
        self.startup_patch.stop()

    def pump_until(self, predicate):
        deadline = time.monotonic() + 3
        while not predicate() and time.monotonic() < deadline:
            self.root.update()
            time.sleep(0.01)
        self.assertTrue(predicate())

    def test_unresponsive_clipboard_does_not_block_exit(self):
        release = threading.Event()
        started = threading.Event()
        def stalled(*args, **kwargs):
            self.assertEqual(kwargs['timeout'], 2)
            started.set()
            release.wait(3)
            raise subprocess.TimeoutExpired('xclip', 2)
        try:
            with patch.object(app.subprocess, 'run', side_effect=stalled):
                start = time.monotonic()
                self.assertEqual(self.window.paste_clipboard(), 'break')
                self.assertTrue(started.wait(1))
                self.root.update()
                self.window.close_window()
                self.assertLess(time.monotonic() - start, 1)
        finally:
            release.set()

    def test_timeout_is_reported_and_allows_retry(self):
        self.window.inline_event = Mock()
        with patch.object(app.subprocess, 'run', side_effect=subprocess.TimeoutExpired('xclip', 2)):
            self.window.paste_clipboard()
            self.pump_until(lambda: not self.window.clipboard_read_pending)
        self.assertIn('超时', self.window.inline_event.call_args.args[1])
        with patch.object(app.subprocess, 'run', side_effect=[
                SimpleNamespace(stdout=b'UTF8_STRING\n'), SimpleNamespace(stdout='恢复粘贴'.encode())]):
            self.window.paste_clipboard()
            self.pump_until(lambda: not self.window.clipboard_read_pending)
        self.assertEqual(self.window.input.get('1.0', 'end-1c'), '恢复粘贴')


if __name__ == '__main__':
    unittest.main(verbosity=2)
