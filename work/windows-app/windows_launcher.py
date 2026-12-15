"""Keep startup diagnostics available even if a native module cannot import."""

from __future__ import annotations

import argparse
import json
import os
import sys
import traceback
from pathlib import Path


_dll_directory_handles = []


def configure_dll_search() -> Path | None:
    """Keep PyInstaller's private runtime directory in Windows DLL search."""
    if sys.platform != "win32" or not getattr(sys, "frozen", False):
        return None
    runtime = Path(getattr(sys, "_MEIPASS", Path(sys.executable).parent / "_internal"))
    if hasattr(os, "add_dll_directory") and runtime.is_dir():
        _dll_directory_handles.append(os.add_dll_directory(str(runtime)))
    current = os.environ.get("PATH", "")
    os.environ["PATH"] = str(runtime) + (os.pathsep + current if current else "")
    return runtime


def self_test() -> dict[str, object]:
    if sys.platform != "win32":
        raise RuntimeError("The packaged runtime self-test requires Windows.")

    import ctypes
    import hashlib
    import ssl
    import subprocess
    import tempfile
    from types import SimpleNamespace

    import codex_glm_windows as app

    callback = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_int)(lambda value: value + 1)
    if callback(41) != 42:
        raise RuntimeError("ctypes/libffi callback failed.")
    ssl.create_default_context()
    hashlib.sha256(b"runtime-test").hexdigest()

    # No saved credentials, model requests, or project files are used by this test.
    with tempfile.TemporaryDirectory(prefix="codex-glm-self-test-") as temporary:
        previous_appdata = os.environ.get("APPDATA")
        os.environ["APPDATA"] = temporary
        root = None
        window = None
        try:
            store = app.SecretStore()
            test_value = "codex-glm-packaging-test"
            if not store.save(test_value) or store.read() != test_value:
                raise RuntimeError("Windows DPAPI round-trip failed.")

            root = app.TkinterDnD.Tk() if app.TkinterDnD is not None else app.tk.Tk()
            root.withdraw()
            window = app.CodexGLMWindow(root)
            for timer in root.tk.call("after", "info"):
                root.after_cancel(timer)
            root.update_idletasks()
            if app.TkinterDnD is not None and not (
                getattr(window, "drop_enabled", False)
                or getattr(window, "native_drop_enabled", False)
            ):
                raise RuntimeError("No Windows file-drop target could be registered.")

            server = window.client.executable()
            code_mode_host = window.client.code_mode_executable()
            if not code_mode_host.is_file():
                raise RuntimeError(f"Bundled Code Mode Host is missing: {code_mode_host}")
            code_mode_help = subprocess.run(
                [str(code_mode_host), "--help"],
                cwd=temporary,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=15,
                creationflags=subprocess.CREATE_NO_WINDOW,
            )
            if code_mode_help.returncode != 0 or "Usage:" not in code_mode_help.stdout:
                raise RuntimeError(f"Bundled Code Mode Host failed: {code_mode_help.stderr.strip()}")
            version = subprocess.run(
                [str(server), "--version"],
                cwd=temporary,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=15,
                creationflags=subprocess.CREATE_NO_WINDOW,
            )
            if version.returncode != 0 or not version.stdout.strip():
                raise RuntimeError(f"Bundled App Server failed: {version.stderr.strip()}")

            requests = []
            window.client.thread_id = "packaging-self-test"
            window.client.active_turn_id = "packaging-self-test-turn"
            window.client.process = SimpleNamespace(poll=lambda: None)
            window.client.initialized = True
            window.client.steer_turn = lambda inputs: requests.append(("steer", inputs))
            window.client.send_turn = lambda inputs: requests.append(("send", inputs))
            window.busy = True
            window.turn_server_started()
            if window.send_button.winfo_manager() or not window.stop_button.winfo_manager():
                raise RuntimeError("Running composer controls are not mutually exclusive.")
            window.input.insert("1.0", "adjust direction")
            window.send_message()
            if requests or not window.pending_direction_inputs:
                raise RuntimeError("A running message must queue before steering.")
            window.apply_pending_direction()
            if len(requests) != 1 or requests[0][0] != "steer":
                raise RuntimeError("Adjust direction did not steer the running turn.")
            window.turn_completed("completed")
            if not window.send_button.winfo_manager() or window.stop_button.winfo_manager():
                raise RuntimeError("Idle composer controls are not mutually exclusive.")
            window.queue_pending_direction([{"type": "text", "text": "next"}], "next")
            window.apply_pending_direction()
            if len(requests) != 2 or requests[-1][0] != "send":
                raise RuntimeError("An idle pending message must start a new turn.")
            window.turn_completed("completed")
            window.clear_pending_direction()
            del window.client.send_turn
            del window.client.steer_turn
            from ui_checks import run_ui_checks
            run_ui_checks(window)
        finally:
            if window is not None:
                # The turn-control checks above use a minimal process stub.
                # Restore the client before exercising normal app shutdown.
                if window.client.process is not None and not hasattr(window.client.process, "terminate"):
                    window.client.process = None
                window.close_window()
            elif root is not None:
                root.destroy()
            if previous_appdata is None:
                os.environ.pop("APPDATA", None)
            else:
                os.environ["APPDATA"] = previous_appdata

    return {
        "ok": True,
        "python": sys.version.split()[0],
        "frozen": bool(getattr(sys, "frozen", False)),
        "version": app.APP_VERSION,
        "build": app.APP_BUILD,
        "checks": ["ctypes/libffi", "ssl", "DPAPI", "Tk UI", "turn controls", "App Server", "Code Mode Host",
                   "long input scrolling with hidden scrollbar", "running marquee", "attachment layout",
                   "mac-style content scrollbars", "persistent reasoning folding", "history truncation",
                   "full-card reasoning click", "expandable command and output details",
                   "adjustable side panes", "image sidebar: rectangle, mask, brush, undo and aligned export",
                "image preview and Escape", "edit and resend latest message",
                   "folder-grouped history and deletion", "extra-high reasoning effort",
                   "consecutive question cards, reply retry and pending navigation"],
        "app_server": version.stdout.strip(),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--self-test", metavar="REPORT", help="Write offline runtime checks to JSON.")
    args = parser.parse_args(argv)
    report = Path(args.self_test) if args.self_test else (
        Path(os.environ.get("APPDATA", str(Path.home()))) / "CodexGLM" / "startup-error.json"
    )
    try:
        configure_dll_search()
        if args.self_test:
            result = self_test()
            report.parent.mkdir(parents=True, exist_ok=True)
            report.write_text(json.dumps(result, indent=2), encoding="utf-8")
        else:
            import codex_glm_windows

            codex_glm_windows.main()
        return 0
    except Exception:
        detail = traceback.format_exc()
        report.parent.mkdir(parents=True, exist_ok=True)
        report.write_text(json.dumps({"ok": False, "error": detail}, indent=2), encoding="utf-8")
        if not args.self_test:
            raise RuntimeError(f"Zhushou could not start. Diagnostic report: {report}")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
