"""Offline Linux UI and engine checks using isolated data and dummy credentials."""
import json
import os
from pathlib import Path
import queue
import subprocess
import tempfile
import threading
import time
from unittest.mock import patch


def main():
    import codex_glm_windows as app
    from PIL import Image
    assert app.IS_LINUX
    with tempfile.TemporaryDirectory(prefix="zhushou-linux-test-") as temporary:
        with patch.dict(os.environ, {"XDG_DATA_HOME": temporary}):
            store = app.SecretStore()
            assert store.save("offline-test") and store.read() == "offline-test"
            assert store.path.stat().st_mode & 0o777 == 0o600
            assert app.app_data_dir().stat().st_mode & 0o777 == 0o700
            root = app.TkinterDnD.Tk(className="Zhushou") if app.TkinterDnD else app.tk.Tk(className="Zhushou")
            errors = []
            root.report_callback_exception = lambda *args: errors.append(str(args))
            with patch.object(app.CodexGLMWindow, "startup"):
                window = app.CodexGLMWindow(root)
                root.update()
                assert "Linux" in root.title()
                image = Path(temporary) / "测试图片.png"
                Image.new("RGB", (640, 360), "#335577").save(image)
                window.attachments = [image]
                window.update_attachment_label()
                root.update()
                assert len(window.attachment_cards.winfo_children()) == 1
                window.edit_token(first=True)
                root.update()
                dialogs = [w for w in root.winfo_children() if isinstance(w, app.tk.Toplevel)]
                assert dialogs, "First-run API settings dialog did not open"
                for dialog in dialogs:
                    dialog.destroy()
                window.append_chat("Agent", "Linux 离线界面测试通过。", "agent")
                root.update()
                assert not errors, errors
                executable = window.client.executable()
                code_host = window.client.code_mode_executable()
                assert executable.is_file() and code_host.is_file()
                window.close_window()
            (Path(temporary) / "engine").mkdir()
            process = subprocess.Popen([str(executable), "app-server", "--stdio"],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                text=True, env={**os.environ, "CODEX_HOME": str(Path(temporary) / "engine")})
            messages = queue.Queue()
            def read():
                for line in process.stdout:
                    messages.put(json.loads(line))
            threading.Thread(target=read, daemon=True).start()
            try:
                request = {"id": 1, "method": "initialize", "params": {
                    "clientInfo": {"name": "zhushou_linux_test", "version": "1"},
                    "capabilities": {"experimentalApi": True}}}
                process.stdin.write(json.dumps(request) + "\n")
                process.stdin.flush()
                deadline = time.monotonic() + 15
                while time.monotonic() < deadline:
                    message = messages.get(timeout=15)
                    if message.get("id") == 1:
                        assert "result" in message, message
                        break
                else:
                    raise AssertionError("Engine initialize timed out")
            finally:
                process.terminate()
                process.wait(timeout=5)
    print(json.dumps({"ok": True, "version": app.APP_VERSION, "build": app.APP_BUILD,
                      "checks": ["Linux Tk UI", "attachments", "API settings dialog", "private API storage",
                                 "native runtime paths", "App Server initialize"]}, ensure_ascii=False))


if __name__ == "__main__":
    main()
