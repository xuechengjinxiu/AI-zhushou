#!/usr/bin/env python3
"""Codex GLM Windows desktop client.

The executable is a small native Tk UI around the official Codex App Server.
The app-server binary is bundled by build-windows.ps1, so users do not need a
separate Codex CLI installation.
"""

from __future__ import annotations

import base64
import hashlib
import shutil
import ctypes
import ctypes.wintypes as wintypes
import json
import math
import os
import queue
import sys
import subprocess
import threading
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path
from tkinter import filedialog, messagebox, ttk
from tkinter import font as tkfont
import tkinter as tk
from urllib.parse import urlsplit

try:
    from tkinterdnd2 import DND_FILES, TkinterDnD
except ImportError:
    DND_FILES = None
    TkinterDnD = None


DEFAULT_MODEL = "glm-5.3-flash"
APP_VERSION = "0.6.0"
APP_BUILD = 56
AGENT_WATCHDOG_MS = 300_000
UI_POLL_MS = 16
UI_BATCH_LIMIT = 300
MODEL_OPTIONS = [
    ("glm-5.3-flash", "GLM 5.3 Flash"),
    ("gpt-5.6-sol", "GPT 5.6 Sol"),
    ("gpt-6-astra", "GPT 6 Astra"),
    ("gpt-6.1-sol", "GPT 6.1 Sol"),
]
MODEL_LABELS = {model: label for model, label in MODEL_OPTIONS}
MODEL_BY_LABEL = {label: model for model, label in MODEL_OPTIONS}
REASONING_OPTIONS = [("low", "低"), ("medium", "中"), ("high", "高"), ("xhigh", "极高")]
REASONING_LABELS = {value: label for value, label in REASONING_OPTIONS}
REASONING_BY_LABEL = {label: value for value, label in REASONING_OPTIONS}
DEFAULT_REASONING_EFFORT = "medium"
COMPOSER_HINT = "Enter 发送 · Shift + Enter 换行"
DEFAULT_API_ORIGIN = "https://toapis.cn"
GENERAL_WORKSPACE = "GeneralWorkspace"
EXECUTION_MODES = {"ask": "按需确认", "full": "完全访问"}


USER_QUESTION_INSTRUCTIONS = "当缺少会显著影响结果的信息、偏好或范围且无法从上下文推断时，优先调用 ask_user 工具向用户提问；没有该工具而提供了 request_user_input 时使用后者。每次 1 到 3 个简短问题，尽量给出 2 到 3 个选项，允许自由输入。常规实现细节自行决定，不要反复询问已回答的问题。收到回答后继续原任务；跳过表示未提供答案，不代表批准或同意。"
USER_QUESTION_TOOL = {
    "type": "function", "name": "ask_user",
    "description": "在任务途中向用户提出 1 到 3 个问题，可提供选项。等待回答后继续任务。",
    "inputSchema": {"type": "object", "properties": {
        "questions": {"type": "array", "minItems": 1, "maxItems": 3, "items": {
            "type": "object", "properties": {
                "id": {"type": "string"}, "header": {"type": "string"}, "question": {"type": "string"},
                "options": {"type": "array", "maxItems": 4, "items": {
                    "type": "object", "properties": {"label": {"type": "string"}, "description": {"type": "string"}},
                    "required": ["label"], "additionalProperties": False}}
            }, "required": ["id", "question"], "additionalProperties": False}}
    }, "required": ["questions"], "additionalProperties": False}
}


def processing_time_text(duration: float) -> str:
    seconds = int(min(315_576_000, max(0, duration if math.isfinite(duration) else 0)))
    hours, remainder = divmod(seconds, 3600)
    minutes, seconds = divmod(remainder, 60)
    return "已处理 " + (f"{hours}小时 " if hours else "") + (
        f"{minutes}分钟 " if hours or minutes else "") + f"{seconds}秒"


def processing_duration(turn: dict) -> float | None:
    def number(value):
        return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)
    milliseconds = turn.get("durationMs")
    if number(milliseconds) and milliseconds >= 0:
        return milliseconds / 1000
    start, end = turn.get("startedAt"), turn.get("completedAt")
    if number(start) and number(end) and end >= start:
        return end - start
    return None


def valid_user_questions(params: dict) -> list[dict] | None:
    questions = params.get("questions")
    if not isinstance(questions, list) or not 1 <= len(questions) <= 3:
        return None
    ids = set()
    for question in questions:
        if not isinstance(question, dict):
            return None
        key, text = question.get("id"), question.get("question")
        if not isinstance(key, str) or not key or key in ids or not isinstance(text, str) or not text.strip():
            return None
        ids.add(key)
    return questions


class UserQuestionCard(ttk.Frame):
    """Nonmodal task question; resolves once and never preselects an answer."""
    def __init__(self, parent, questions, on_submit):
        super().__init__(parent, padding=14)
        self.questions = questions
        self.on_submit = on_submit
        self.controls = []
        self.values = []
        self.status = tk.StringVar(value="问题 · 等待你的回答")
        ttk.Label(self, textvariable=self.status).pack(anchor="w", pady=(0, 8))
        for question in questions:
            ttk.Label(self, text=question["question"], wraplength=480, justify="left").pack(anchor="w", pady=(4, 6))
            selected, freeform = tk.StringVar(), tk.StringVar()
            options = question.get("options")
            for option in (options if isinstance(options, list) else [])[:4]:
                if not isinstance(option, dict) or not isinstance(option.get("label"), str):
                    continue
                label = option["label"]
                description = option.get("description")
                button = ttk.Radiobutton(self, text=label + (f" · {description}" if description else ""),
                                         variable=selected, value=label)
                button.pack(anchor="w", pady=2)
                self.controls.append(button)
            ttk.Label(self, text="或自行填写回复").pack(anchor="w", pady=(6, 2))
            entry = ttk.Entry(self, textvariable=freeform, width=48, show="•" if question.get("isSecret") else "")
            entry.bind("<Return>", self._submit_from_entry)
            entry.pack(fill="x", pady=(0, 8))
            self.controls.append(entry)
            self.values.append((selected, freeform))
        actions = ttk.Frame(self)
        actions.pack(fill="x", pady=(6, 0))
        for title, skip in [("发送", False), ("跳过", True)]:
            button = ttk.Button(actions, text=title, command=lambda skip=skip: self.submit(skip))
            button.pack(side="right", padx=4)
            self.controls.append(button)
            if not skip:
                self.send_button = button

    def _submit_from_entry(self, _event):
        self.submit()
        return "break"

    def submit(self, skip=False):
        if self.on_submit is None:
            return
        answers, summary = {}, []
        for question, (selected, freeform) in zip(self.questions, self.values):
            answer = "" if skip else (freeform.get().strip() or selected.get())
            if not skip and not answer:
                self.status.set("请回答所有问题，或选择跳过")
                return
            answers[question["id"]] = {"answers": [answer] if answer else []}
            summary.append("已填写私密回答" if question.get("isSecret") else answer)
        if not self.on_submit(answers, "已跳过问题" if skip else "；".join(summary)):
            self.status.set("回复未发送")
            return
        self.finish("已跳过 · 未提供答案" if skip else "已发送")

    def finish(self, status="问题已结束"):
        self.on_submit = None
        self.status.set(status)
        for control in self.controls:
            control.configure(state="disabled")


class NativeWindowsFileDrop:
    """Legacy Explorer drop fallback for machines where OLE/TkDnD is blocked."""

    WM_DROPFILES = 0x0233
    WM_NCDESTROY = 0x0082
    GWLP_WNDPROC = -4
    MSGFLT_ALLOW = 1

    def __init__(self, root: tk.Misc, callback) -> None:
        self.root = root
        self.callback = callback
        self.hwnd = int(root.winfo_id())
        self.old_proc = None
        self.proc = None
        self.enabled = False
        if sys.platform != "win32":
            return
        try:
            user32 = ctypes.windll.user32
            shell32 = ctypes.windll.shell32
            self.drag_query_file = shell32.DragQueryFileW
            self.drag_finish = shell32.DragFinish
            self.drag_accept_files = shell32.DragAcceptFiles
            self.change_filter = getattr(user32, "ChangeWindowMessageFilterEx", None)
            self.drag_query_file.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.c_wchar_p, ctypes.c_uint]
            self.drag_query_file.restype = ctypes.c_uint
            self.drag_finish.argtypes = [ctypes.c_void_p]
            self.drag_accept_files.argtypes = [wintypes.HWND, wintypes.BOOL]
            self.drag_accept_files.restype = None
            if self.change_filter is not None:
                self.change_filter.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.DWORD, ctypes.c_void_p]
                self.change_filter.restype = wintypes.BOOL
            lresult = ctypes.c_ssize_t
            self.call_window_proc = user32.CallWindowProcW
            self.call_window_proc.argtypes = [ctypes.c_void_p, wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM]
            self.call_window_proc.restype = lresult
            set_window_long_ptr = getattr(user32, "SetWindowLongPtrW", user32.SetWindowLongW)
            set_window_long_ptr.argtypes = [wintypes.HWND, ctypes.c_int, ctypes.c_void_p]
            set_window_long_ptr.restype = ctypes.c_void_p
            self.set_window_long_ptr = set_window_long_ptr

            @ctypes.WINFUNCTYPE(lresult, wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM)
            def window_proc(hwnd, message, wparam, lparam):
                if message == self.WM_DROPFILES:
                    paths = self._paths_from_hdrop(wparam)
                    if paths:
                        try:
                            self.root.after_idle(lambda values=paths: self.callback(values))
                        except tk.TclError:
                            pass
                    return 0
                return self.call_window_proc(self.old_proc, hwnd, message, wparam, lparam)

            self.proc = window_proc
            self.old_proc = self.set_window_long_ptr(self.hwnd, self.GWLP_WNDPROC, self.proc)
            if not self.old_proc:
                raise ctypes.WinError()
            self.drag_accept_files(self.hwnd, True)
            # Allow legacy file-drop messages across UIPI when the user has
            # accidentally launched the app elevated.
            if self.change_filter is not None:
                self.change_filter(self.hwnd, self.WM_DROPFILES, self.MSGFLT_ALLOW, None)
            self.enabled = True
        except (AttributeError, OSError, TypeError, ValueError):
            self.enabled = False

    def _paths_from_hdrop(self, hdrop: int) -> list[str]:
        count = int(self.drag_query_file(hdrop, 0xFFFFFFFF, None, 0))
        paths: list[str] = []
        for index in range(count):
            length = int(self.drag_query_file(hdrop, index, None, 0))
            buffer = ctypes.create_unicode_buffer(length + 1)
            if self.drag_query_file(hdrop, index, buffer, length + 1):
                paths.append(buffer.value)
        self.drag_finish(hdrop)
        return paths


def single_line(value: str) -> str:
    return " ".join(value.split())


def archived_image_path(path: Path) -> Path:
    directory = Path(os.environ.get("APPDATA", Path.home() / "AppData/Roaming")) / "CodexGLM/ImageHistory"
    if path.absolute().parent == directory.absolute():
        return path
    key = hashlib.sha256(str(path.absolute()).encode("utf-8")).hexdigest()
    saved = directory / (key + (path.suffix or ".png"))
    if saved.is_file():
        return saved
    if path.is_file():
        try:
            directory.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, saved)
            return saved
        except OSError:
            pass
    return path


def local_image_path(value: str, workspace: Path) -> Path | None:
    if not value:
        return None
    if value.startswith("file://"):
        parsed = urlsplit(value)
        if parsed.netloc not in {"", "localhost"}:
            return None
        value = urllib.request.url2pathname(parsed.path)
    elif "://" in value:
        return None
    path = Path(value).expanduser()
    return archived_image_path(path if path.is_absolute() else workspace / path)


class ImagePreview:
    """One local image, fitted inside a full-screen window without API calls."""
    def __init__(self, parent: tk.Tk, path: Path) -> None:
        from PIL import Image, ImageOps

        self.window = tk.Toplevel(parent)
        self.window.title("查看图片 — " + path.name)
        self.window.configure(bg="#111111")
        self.window.attributes("-fullscreen", True)
        self.window.bind("<Escape>", lambda _event: self.close())
        self.window.protocol("WM_DELETE_WINDOW", self.close)
        toolbar = tk.Frame(self.window, bg="#111111", padx=20, pady=15)
        toolbar.pack(fill="x")
        ttk.Button(toolbar, text="关闭（Esc）", command=self.close).pack(side="right")
        tk.Label(toolbar, text=path.name, bg="#111111", fg="#eeeeee", anchor="w").pack(side="left", fill="x", expand=True)
        self.label = tk.Label(self.window, bg="#111111", fg="#bbbbbb", text="正在读取图片…")
        self.label.pack(fill="both", expand=True, padx=20, pady=(0, 20))
        self.image = None
        self.photo = None
        self.resize_timer = None
        try:
            with Image.open(path) as original:
                self.image = ImageOps.exif_transpose(original).copy()
        except (OSError, ValueError, Image.DecompressionBombError):
            self.label.configure(text="图片文件已移动、删除或无法读取。")
        self.label.bind("<Configure>", self.schedule_resize)
        self.window.after_idle(self.render)
        self.window.focus_set()

    def schedule_resize(self, _event=None) -> None:
        if self.resize_timer:
            self.window.after_cancel(self.resize_timer)
        self.resize_timer = self.window.after(80, self.render)

    def render(self) -> None:
        from PIL import Image, ImageTk

        self.resize_timer = None
        if self.image is None or not self.window.winfo_exists():
            return
        width, height = self.label.winfo_width(), self.label.winfo_height()
        if min(width, height) < 2:
            return
        fitted = self.image.copy()
        fitted.thumbnail((width, height), Image.Resampling.LANCZOS)
        self.photo = ImageTk.PhotoImage(fitted, master=self.window)
        self.label.configure(image=self.photo, text="")

    def close(self) -> None:
        if self.resize_timer:
            self.window.after_cancel(self.resize_timer)
            self.resize_timer = None
        self.window.destroy()
        if self.image:
            self.image.close()
        self.image = self.photo = None


class MacScrollbar(tk.Canvas):
    """Slim, arrowless vertical scrollbar matching macOS overlay scrollers."""

    def __init__(self, parent: tk.Misc, command, background: str) -> None:
        super().__init__(parent, width=9, bg=background, highlightthickness=0, bd=0,
                         relief="flat", cursor="hand2", takefocus=False)
        self.command = command
        self.first = 0.0
        self.last = 1.0
        self.thumb_top = 0.0
        self.thumb_bottom = 0.0
        self.drag_y = 0.0
        self.drag_first = 0.0
        self.thumb = self.create_line(4, 0, 4, 0, fill="#55575a", width=5,
                                      capstyle="round", state="hidden")
        self.bind("<Configure>", self._redraw)
        self.bind("<Button-1>", self._press)
        self.bind("<B1-Motion>", self._drag)

    def set(self, first: str | float, last: str | float) -> None:
        self.first = max(0.0, min(1.0, float(first)))
        self.last = max(self.first, min(1.0, float(last)))
        self._redraw()

    def _redraw(self, _event=None) -> None:
        height = self.winfo_height()
        if height <= 1 or self.first <= 0.0 and self.last >= 1.0:
            self.itemconfigure(self.thumb, state="hidden")
            return
        inset = 4.0
        track = max(1.0, height - inset * 2)
        length = max(28.0, track * (self.last - self.first))
        travel = max(0.0, track - length)
        scroll_range = max(0.000001, 1.0 - (self.last - self.first))
        self.thumb_top = inset + travel * self.first / scroll_range
        self.thumb_bottom = self.thumb_top + length
        self.coords(self.thumb, 4, self.thumb_top, 4, self.thumb_bottom)
        self.itemconfigure(self.thumb, state="normal")

    def _press(self, event: tk.Event) -> None:
        self.drag_y = float(event.y)
        self.drag_first = self.first
        if not self.thumb_top <= event.y <= self.thumb_bottom:
            self._move_to_pointer(float(event.y))
            self.drag_first = self.first

    def _drag(self, event: tk.Event) -> None:
        height = max(1.0, float(self.winfo_height()) - 8.0)
        thumb_length = max(28.0, self.thumb_bottom - self.thumb_top)
        travel = max(1.0, height - thumb_length)
        visible = self.last - self.first
        target = self.drag_first + (float(event.y) - self.drag_y) / travel * (1.0 - visible)
        self.command("moveto", max(0.0, min(1.0 - visible, target)))

    def _move_to_pointer(self, y: float) -> None:
        height = max(1.0, float(self.winfo_height()) - 8.0)
        visible = self.last - self.first
        target = (y - 4.0) / height - visible / 2.0
        self.command("moveto", max(0.0, min(1.0 - visible, target)))


def execution_policy(mode: str, workspace: str) -> dict[str, object]:
    if mode == "full":
        return {"approvalPolicy": "never", "sandbox": "danger-full-access", "sandboxPolicy": {"type": "dangerFullAccess"}}
    return {"approvalPolicy": "on-request", "sandbox": "workspace-write", "sandboxPolicy": {"type": "workspaceWrite", "writableRoots": [workspace], "networkAccess": False}}


def text_value(value: object) -> str | None:
    if isinstance(value, str):
        return value
    if isinstance(value, (int, float)):
        return str(value)
    return None


def normalize_api_origin(raw_value: str) -> str | None:
    value = raw_value.strip()
    if not value:
        return None
    if "://" not in value:
        value = "https://" + value
    try:
        parsed = urlsplit(value)
        port = parsed.port
    except ValueError:
        return None
    if parsed.scheme.lower() not in {"http", "https"} or not parsed.hostname:
        return None
    if parsed.path not in {"", "/", "/v1", "/v1/"}:
        return None
    if parsed.username or parsed.password or parsed.query or parsed.fragment:
        return None
    host = f"[{parsed.hostname}]" if ":" in parsed.hostname else parsed.hostname
    return f"{parsed.scheme.lower()}://{host}" + (f":{port}" if port is not None else "")


def app_data_dir() -> Path:
    root = Path(os.environ.get("APPDATA", Path.home() / "AppData/Roaming")) / "CodexGLM"
    root.mkdir(parents=True, exist_ok=True)
    return root


class SecretStore:
    """Store the token using Windows DPAPI without adding a dependency."""

    class Blob(ctypes.Structure):
        _fields_ = [("cbData", wintypes.DWORD), ("pbData", ctypes.POINTER(ctypes.c_char))]

    def __init__(self) -> None:
        self.path = app_data_dir() / "api_key.dpapi"

    def read(self) -> str | None:
        try:
            raw = self.path.read_bytes()
            if sys.platform != "win32":
                return raw.decode("utf-8")
            data = self.Blob(len(raw), ctypes.cast(ctypes.create_string_buffer(raw), ctypes.POINTER(ctypes.c_char)))
            out = self.Blob()
            if not ctypes.windll.crypt32.CryptUnprotectData(ctypes.byref(data), None, None, None, None, 0, ctypes.byref(out)):
                return None
            value = ctypes.string_at(out.pbData, out.cbData).decode("utf-8")
            ctypes.windll.kernel32.LocalFree(out.pbData)
            return value
        except (OSError, UnicodeError, ValueError):
            return None

    def save(self, value: str) -> bool:
        try:
            raw = value.encode("utf-8")
            if sys.platform != "win32":
                self.path.write_bytes(raw)
                return True
            source = ctypes.create_string_buffer(raw)
            data = self.Blob(len(raw), ctypes.cast(source, ctypes.POINTER(ctypes.c_char)))
            out = self.Blob()
            if not ctypes.windll.crypt32.CryptProtectData(ctypes.byref(data), "Codex GLM".encode(), None, None, None, 0, ctypes.byref(out)):
                return False
            encrypted = ctypes.string_at(out.pbData, out.cbData)
            ctypes.windll.kernel32.LocalFree(out.pbData)
            self.path.write_bytes(encrypted)
            return True
        except OSError:
            return False


class ImageGenerator:
    def __init__(self, token: str, api_origin: str, output_root: Path, emit) -> None:
        self.token = token
        self.endpoint = f"{api_origin}/v1/images/generations"
        self.output_root = output_root
        self.emit = emit

    def generate(self, args: dict[str, object]) -> Path:
        prompt = str(args.get("prompt", "")).strip()
        if not prompt:
            raise RuntimeError("缺少图片提示词 prompt")
        model = str(args.get("model", "gpt-image-2.5-flare"))
        allowed_models = {"gpt-image-2.5-flare", "gpt-image-2.5-sunburst", "gpt-image-2.5-flare-official", "gpt-image-2.5-sunburst-official"}
        if model not in allowed_models:
            model = "gpt-image-2.5-flare"
        body = {
            "model": model,
            "prompt": prompt,
            "quality": "high",
            "size": str(args.get("size", "1:1")),
            "resolution": str(args.get("resolution", "1K")),
            "n": 1,
        }
        self.emit("正在提交图片任务", f"{model} · {body['size']} · {body['resolution']}")
        response = self._request("POST", self.endpoint, body)
        task_id = text_value(response.get("id"))
        if not task_id:
            raise RuntimeError("图片接口没有返回任务 ID")
        deadline = time.time() + 120
        while time.time() < deadline:
            time.sleep(5)
            status = self._request("GET", f"{self.endpoint}/{task_id}")
            state = text_value(status.get("status")) or "unknown"
            if state == "completed":
                result = status.get("result") or {}
                data = result.get("data") if isinstance(result, dict) else None
                remote = text_value(data[0].get("url")) if isinstance(data, list) and data and isinstance(data[0], dict) else None
                if not remote:
                    raise RuntimeError("图片任务完成但没有图片 URL")
                self.emit("图片生成完成", "正在保存到当前工作区")
                return self._download(remote)
            if state == "failed":
                error = status.get("error") or {}
                raise RuntimeError(text_value(error.get("message")) or "图片生成失败")
            self.emit("图片正在生成", f"进度：{text_value(status.get('progress')) or '等待中'}%")
        raise RuntimeError("图片生成等待超时，请稍后重试")

    def _request(self, method: str, url: str, body: dict[str, object] | None = None) -> dict[str, object]:
        request = urllib.request.Request(
            url,
            data=json.dumps(body, ensure_ascii=False).encode("utf-8") if body is not None else None,
            method=method,
            headers={"Authorization": f"Bearer {self.token}", **({"Content-Type": "application/json"} if body is not None else {})},
        )
        try:
            with urllib.request.urlopen(request, timeout=35) as response:
                value = json.loads(response.read().decode("utf-8"))
                if not isinstance(value, dict):
                    raise RuntimeError("图片接口返回格式错误")
                return value
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", errors="replace")[-1000:]
            raise RuntimeError(f"图片接口 HTTP {exc.code}: {detail}") from exc
        except urllib.error.URLError as exc:
            raise RuntimeError(f"无法连接图片接口：{exc.reason}") from exc

    def _download(self, remote: str) -> Path:
        directory = self.output_root / ".codex-glm" / "generated-images"
        directory.mkdir(parents=True, exist_ok=True)
        suffix = Path(remote.split("?", 1)[0]).suffix.lower()
        if suffix not in {".png", ".jpg", ".jpeg", ".webp", ".gif"}:
            suffix = ".png"
        destination = directory / f"image-{time.strftime('%Y%m%d-%H%M%S')}-{uuid.uuid4().hex[:8]}{suffix}"
        urllib.request.urlretrieve(remote, destination)
        return destination


class AppServerClient:
    def __init__(self, ui: "CodexGLMWindow") -> None:
        self.ui = ui
        self.process = None
        self.stdin = None
        self.reader_thread: threading.Thread | None = None
        self.write_lock = threading.Lock()
        self.next_id = 1
        self.pending: dict[int, str] = {}
        self.thread_id: str | None = None
        self.active_turn_id: str | None = None
        self.last_finished_turn_id: str | None = None
        self.retry_inputs: list[dict[str, object]] = []
        self.retry_timer = None
        self.workspace = ""
        self.token = ""
        self.thread_list_id: int | None = None
        self.history_pages: list[object] = []
        self.thread_start_id: int | None = None
        self.thread_resume_id: int | None = None
        self.delete_requests: dict[int, str] = {}
        self.delete_results: dict[str, str | None] = {}
        self.delete_timer = None
        self.pending_initial_inputs: list[dict[str, object]] | None = None
        self.initialized = False
        self.resume_after_start_id: str | None = None
        self.watchdog = None
        self.blocking_items: set[str] = set()
        self.pending_user_questions: dict[str, bool] = {}
        self.command_details: dict[str, tuple[str, str]] = {}
        self.active_command_id: str | None = None
        self.incoming: queue.Queue[tuple[object, dict[str, object] | None]] = queue.Queue()
        self.poll_timer = self.ui.root.after(UI_POLL_MS, self._drain_incoming)

    def cancel_watchdog(self) -> None:
        if self.watchdog is not None:
            self.ui.root.after_cancel(self.watchdog)
            self.watchdog = None

    def model_progress(self) -> None:
        self.cancel_watchdog()
        if self.ui.busy and not self.blocking_items and not self.pending_user_questions:
            self.watchdog = self.ui.root.after(AGENT_WATCHDOG_MS, self.model_timed_out)

    def model_timed_out(self) -> None:
        self.watchdog = None
        if not self.ui.busy or self.blocking_items or self.pending_user_questions:
            return
        self.ui.inline_event("等待响应超时", "已连续 5 分钟没有收到新进展，正在恢复连接。", True)
        self.interrupt_turn(completion_status="failed")

    def executable(self) -> Path:
        root = Path(getattr(sys, "_MEIPASS", Path(__file__).parent))
        bundled = root / "bin" / "codex.exe"
        if bundled.exists():
            return bundled
        return Path(__file__).parent / "vendor" / "codex-runtime" / "package" / "vendor" / "x86_64-pc-windows-msvc" / "bin" / "codex.exe"

    def code_mode_executable(self) -> Path:
        root = Path(getattr(sys, "_MEIPASS", Path(__file__).parent))
        bundled = root / "bin" / "codex-code-mode-host.exe"
        if bundled.exists():
            return bundled
        return Path(__file__).parent / "vendor" / "codex-runtime" / "package" / "vendor" / "x86_64-pc-windows-msvc" / "bin" / "codex-code-mode-host.exe"

    def start(self, workspace: Path, token: str, resume_id: str | None = None) -> None:
        self.stop()
        self.resume_after_start_id = resume_id
        executable = self.executable()
        if not executable.exists():
            self.ui.server_error("找不到内置 Windows App Server", f"缺少文件：{executable}")
            return
        code_mode_executable = self.code_mode_executable()
        if not code_mode_executable.exists():
            self.ui.server_error("找不到内置 Code Mode Host", f"缺少文件：{code_mode_executable}")
            return
        self.workspace = str(workspace)
        self.token = token
        home = app_data_dir()
        policy = execution_policy(self.ui.execution_mode, self.workspace)
        config = home / "config.toml"
        config.write_text(
            f'model = "{self.ui.selected_model}"\nmodel_provider = "glm"\napproval_policy = "{policy["approvalPolicy"]}"\nsandbox_mode = "{policy["sandbox"]}"\nmodel_context_window = 128000\nmodel_auto_compact_token_limit = 112000\n\n[features]\ncode_mode_host = true\nremote_compaction_v2 = false\ndefault_mode_request_user_input = true\n\n[model_providers.glm]\nname = "Compatible API"\nbase_url = "{self.ui.api_origin}/v1"\nenv_key = "TOAPIS_TOKEN"\nwire_api = "responses"\nrequest_max_retries = 0\nstream_max_retries = 5\nstream_idle_timeout_ms = 180000\n',
            encoding="utf-8",
        )
        env = os.environ.copy()
        env.update({"CODEX_HOME": str(home), "TOAPIS_TOKEN": token, "NO_COLOR": "1"})
        try:
            launch_flags = getattr(subprocess, "CREATE_NO_WINDOW", 0) if sys.platform == "win32" else 0
            self.process = subprocess.Popen(
                [str(executable), "app-server", "--stdio"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                env=env,
                text=True,
                encoding="utf-8",
                errors="replace",
                bufsize=1,
                creationflags=launch_flags,
            )
            self.stdin = self.process.stdin
            self.reader_thread = threading.Thread(target=self._read_loop, daemon=True)
            self.reader_thread.start()
            self.request("initialize", {"clientInfo": {"name": "codex_glm_windows", "title": "筑手 Windows", "version": APP_VERSION}, "capabilities": {"experimentalApi": True}}, "initialize")
            self.ui.server_status("正在连接", "orange")
        except OSError as exc:
            self.ui.server_error("App Server 启动失败", str(exc))

    def stop(self) -> None:
        self._cancel_retry_timer()
        if self.delete_timer is not None:
            self.ui.root.after_cancel(self.delete_timer)
            self.delete_timer = None
        self.delete_requests.clear()
        self.delete_results.clear()
        self.clear_user_questions()
        self.cancel_watchdog()
        self.blocking_items.clear()
        self.command_details.clear()
        self.active_command_id = None
        if self.process and self.process.poll() is None:
            self.process.terminate()
        self.process = None
        self.stdin = None
        self.thread_id = None
        self.active_turn_id = None
        self.last_finished_turn_id = None
        self.retry_inputs = []
        self.pending_initial_inputs = None
        self.initialized = False
        self.pending.clear()

    def request(self, method: str, params: dict[str, object], kind: str | None = None) -> int:
        request_id = self.next_id
        self.next_id += 1
        if kind:
            self.pending[request_id] = kind
        self.send({"method": method, "id": request_id, "params": params})
        return request_id

    def send(self, message: dict[str, object]) -> bool:
        pipe = self.stdin
        if pipe is None:
            return False
        payload = json.dumps(message, ensure_ascii=False) + "\n"
        with self.write_lock:
            try:
                pipe.write(payload)
                pipe.flush()
            except (OSError, ValueError):
                return False
        return True

    def response(self, request_id: object, result: dict[str, object]) -> bool:
        return self.send({"id": request_id, "result": result})

    def clear_user_questions(self) -> None:
        self.pending_user_questions.clear()
        if hasattr(self.ui, "close_user_questions"):
            self.ui.close_user_questions()

    def request_user_questions(self, request_id, params, dynamic=False) -> None:
        if valid_user_questions(params) is None:
            self.response(request_id, {"success": False, "contentItems": [{"type": "inputText", "text": "问题格式无效：提供 1 到 3 个具有唯一 id 和 question 的问题。"}]} if dynamic else {"answers": {}})
            return
        self.pending_user_questions[str(request_id)] = dynamic
        self.cancel_watchdog()
        self.ui.server_request(request_id, "local/userQuestions", params)

    def answer_user_questions(self, request_id, answers) -> bool:
        key = str(request_id)
        if key not in self.pending_user_questions:
            return False
        dynamic = self.pending_user_questions[key]
        result = {"answers": answers}
        if dynamic:
            result = {"success": True, "contentItems": [{"type": "inputText", "text": json.dumps(result, ensure_ascii=False)}]}
        if not self.response(request_id, result):
            return False
        self.pending_user_questions.pop(key)
        self.model_progress()
        return True

    def _read_loop(self) -> None:
        process = self.process
        assert process and process.stdout
        for line in process.stdout:
            try:
                message = json.loads(line)
            except json.JSONDecodeError:
                continue
            self.incoming.put((process, message))
        self.incoming.put((process, None))

    @staticmethod
    def _merge_stream_messages(messages: list[dict[str, object]]) -> list[dict[str, object]]:
        stream_methods = {
            "item/agentMessage/delta",
            "item/reasoning/summaryTextDelta",
            "item/reasoning/textDelta",
            "item/commandExecution/outputDelta",
            "command/exec/outputDelta",
            "process/outputDelta",
            "item/fileChange/outputDelta",
            "item/fileChange/patchUpdated",
        }
        merged: list[dict[str, object]] = []
        for message in messages:
            method = text_value(message.get("method")) or ""
            params = message.get("params") if isinstance(message.get("params"), dict) else {}
            if merged and method in stream_methods:
                previous = merged[-1]
                previous_params = previous.get("params") if isinstance(previous.get("params"), dict) else {}
                same_stream = (
                    previous.get("method") == method
                    and previous_params.get("threadId") == params.get("threadId")
                    and previous_params.get("turnId") == params.get("turnId")
                    and previous_params.get("itemId") == params.get("itemId")
                )
                if same_stream:
                    for field in ("delta", "output"):
                        value = text_value(params.get(field))
                        if value is not None:
                            previous_params[field] = (text_value(previous_params.get(field)) or "") + value
                    continue
            merged.append(message)
        return merged

    def _drain_incoming(self) -> None:
        self.poll_timer = None
        pending: list[tuple[object, dict[str, object] | None]] = []
        started = time.perf_counter()
        while len(pending) < UI_BATCH_LIMIT and time.perf_counter() - started < 0.008:
            try:
                pending.append(self.incoming.get_nowait())
            except queue.Empty:
                break
        current_messages: list[dict[str, object]] = []
        stopped = False
        for source, message in pending:
            if source is not self.process:
                continue
            if message is None:
                stopped = True
            else:
                current_messages.append(message)
        for message in self._merge_stream_messages(current_messages):
            self._handle(message)
        if stopped and self.process is not None:
            self.ui.server_status("已停止", "orange")
            if self.delete_requests:
                self._finish_deletes("连接已断开，无法确认删除结果。")
            if self.retrying:
                self._cancel_retry_timer()
                self.ui.retry_failed("连接已断开，请重新打开会话确认状态。")
            if self.ui.busy:
                self.ui.turn_failed()
        delay = 1 if not self.incoming.empty() else UI_POLL_MS
        try:
            self.poll_timer = self.ui.root.after(delay, self._drain_incoming)
        except tk.TclError:
            self.poll_timer = None

    def _handle(self, message: dict[str, object]) -> None:
        if "method" in message:
            method = text_value(message.get("method")) or ""
            params = message.get("params") if isinstance(message.get("params"), dict) else {}
            if "id" in message:
                if params.get("threadId") and params["threadId"] != self.thread_id:
                    return
                if params.get("turnId") and (not self.ui.busy or (self.active_turn_id and params["turnId"] != self.active_turn_id)):
                    return
                if method == "item/tool/requestUserInput":
                    self.request_user_questions(message["id"], params)
                elif method == "item/tool/call":
                    self._dynamic_tool(message["id"], params)
                else:
                    self.ui.server_request(message["id"], method, params)
            else:
                self._notification(method, params)
            return
        request_id = message.get("id")
        if isinstance(request_id, bool) or not isinstance(request_id, (int, float)):
            return
        request_id = int(request_id)
        kind = self.pending.pop(request_id, None)
        error = message.get("error")
        if kind == "delete":
            thread_id = self.delete_requests.pop(request_id)
            self.delete_results[thread_id] = (text_value(error.get("message")) or "删除请求失败") if isinstance(error, dict) else None
            if not self.delete_requests:
                self._finish_deletes()
            return
        if kind in {"retry_revert", "retry_rollback"}:
            self._handle_retry(kind, message)
            return
        if isinstance(error, dict):
            self.ui.inline_event("App Server 返回错误", text_value(error.get("message")) or "请求失败", True)
            if kind == "steer":
                self.ui.steer_failed()
            elif kind == "interrupt":
                self.ui.interrupt_failed()
            elif kind == "turn_start":
                self.cancel_watchdog()
                self.ui.turn_failed()
            elif kind == "start":
                self.pending_initial_inputs = None
                self.ui.turn_failed()
            return
        result = message.get("result") if isinstance(message.get("result"), dict) else {}
        if kind == "initialize":
            self.initialized = True
            self.send({"method": "initialized", "params": {}})
            self.refresh_history()
            if self.resume_after_start_id:
                resume_id = self.resume_after_start_id
                self.resume_after_start_id = None
                self.resume(resume_id)
        elif kind == "history" and request_id == self.thread_list_id:
            self.history_pages.extend(result.get("data") if isinstance(result.get("data"), list) else [])
            cursor = text_value(result.get("nextCursor"))
            if cursor:
                self._request_history_page(cursor)
            else:
                self.ui.update_history(self.history_pages)
                self.history_pages = []
        elif kind == "start":
            thread = result.get("thread") if isinstance(result.get("thread"), dict) else {}
            self.thread_id = text_value(thread.get("id"))
            if self.thread_id:
                type(self.ui).sync_history([thread])
                self.refresh_history()
            inputs = self.pending_initial_inputs
            self.pending_initial_inputs = None
            if self.thread_id and inputs is not None:
                self.send_turn(inputs)
            else:
                self.ui.turn_failed()
        elif kind == "resume":
            thread = result.get("thread") if isinstance(result.get("thread"), dict) else {}
            self.thread_id = text_value(thread.get("id"))
            self.workspace = text_value(thread.get("cwd")) or self.workspace
            self.active_turn_id = None
            turns = thread.get("turns")
            last = turns[-1] if isinstance(turns, list) and turns and isinstance(turns[-1], dict) else {}
            users = [item for item in (last.get("items") or []) if isinstance(item, dict) and item.get("type") == "userMessage"]
            self.last_finished_turn_id = text_value(last.get("id")) if last.get("status") != "inProgress" else None
            content = users[0].get("content") if len(users) == 1 else None
            self.retry_inputs = content if isinstance(content, list) and all(isinstance(item, dict) for item in content) else []
            type(self.ui).sync_history([thread])
            self.ui.resume_thread(thread)
            if self.can_retry:
                self.ui.show_retry_button()
        elif kind == "turn_start":
            turn = result.get("turn") if isinstance(result.get("turn"), dict) else {}
            self.active_turn_id = text_value(turn.get("id")) or self.active_turn_id

    def _thread_params(self) -> dict[str, object]:
        policy = execution_policy(self.ui.execution_mode, self.workspace)
        return {"cwd": self.workspace, "model": self.ui.selected_model, "modelProvider": "glm", "approvalPolicy": policy["approvalPolicy"], "sandbox": policy["sandbox"], "developerInstructions": USER_QUESTION_INSTRUCTIONS + "\n" + "当用户要求生成、绘制或创作图片时，调用 generate_image 工具。用户可以通过附件发送本地文件或文件夹：图片和音频会作为专用输入提供，其他附件以 mention 提供名称和绝对路径。需要了解内容时，主动使用文件或命令工具读取该路径，路径可能包含空格或中文。对于 PDF、Office、CAD、视频、压缩包等格式，先检查文件类型并尝试本机可用解析工具；没有解析能力时说明具体限制，不要只根据文件名猜测，也不要声称没有收到附件。当消息包含[筑手附件上下文]时，桌面端已确认所列路径存在且可读；必须先用文件或命令工具检查绝对路径，不得在检查前声称未收到或要求重传。", "dynamicTools": [USER_QUESTION_TOOL, {"type": "function", "name": "generate_image", "description": "使用 ToAPIs GPT-Image-2.5 生成图片并保存到当前工作区。", "inputSchema": {"type": "object", "properties": {"prompt": {"type": "string"}, "model": {"type": "string"}, "size": {"type": "string"}, "resolution": {"type": "string"}}, "required": ["prompt"]}}]}

    def send_turn(self, inputs: list[dict[str, object]]) -> None:
        if not self.can_send_turn:
            self.ui.inline_event("会话尚未准备好", "请等待 App Server 连接完成", True)
            return
        if not self.thread_id:
            if self.pending_initial_inputs is not None:
                return
            self.pending_initial_inputs = inputs
            self.thread_start_id = self.request("thread/start", self._thread_params(), "start")
            return
        policy = execution_policy(self.ui.execution_mode, self.workspace)
        self.last_finished_turn_id = None
        self.retry_inputs = inputs
        self.completed_turn_duration = None
        self.request("turn/start", {"threadId": self.thread_id, "model": self.ui.selected_model, "effort": self.ui.selected_reasoning_effort, "approvalPolicy": policy["approvalPolicy"], "sandboxPolicy": policy["sandboxPolicy"], "input": inputs}, "turn_start")
        self.ui.turn_started()
        self.blocking_items.clear()
        self.model_progress()

    def steer_turn(self, inputs: list[dict[str, object]]) -> None:
        if not self.thread_id or not self.active_turn_id:
            self.ui.inline_event("暂时无法调整方向", "当前没有可调整的进行中任务", True)
            self.ui.steer_failed()
            return
        # Steering can add another user message to the same server turn.
        self.retry_inputs = []
        self.request("turn/steer", {"threadId": self.thread_id, "expectedTurnId": self.active_turn_id, "input": inputs}, "steer")
        self.ui.turn_steered()

    @property
    def can_steer_turn(self) -> bool:
        return bool(self.process and self.process.poll() is None and self.thread_id and self.active_turn_id)

    @property
    def can_send_turn(self) -> bool:
        return bool(not self.retrying and self.initialized and self.process and self.process.poll() is None)

    @property
    def retrying(self) -> bool:
        return self.retry_timer is not None

    @property
    def can_retry(self) -> bool:
        return bool(self.can_send_turn and self.thread_id and self.last_finished_turn_id
                    and not self.active_turn_id and "resume" not in self.pending.values()
                    and "delete" not in self.pending.values() and not self.ui.busy
                    and self.retry_inputs and self.retry_inputs[0].get("type") == "text")

    def retry_latest(self) -> bool:
        if not self.can_retry:
            return False
        self._request_retry("retry_revert")
        return True

    def _request_retry(self, kind: str) -> None:
        if kind == "retry_revert":
            request_id = self.request("thread/revert", {"threadId": self.thread_id,
                                                       "beforeTurnId": self.last_finished_turn_id}, kind)
        else:
            request_id = self.request("thread/rollback", {"threadId": self.thread_id, "numTurns": 1}, kind)
        self.retry_timer = self.ui.root.after(30_000, lambda: self._retry_timed_out(request_id))

    def _cancel_retry_timer(self) -> None:
        if self.retry_timer is not None:
            self.ui.root.after_cancel(self.retry_timer)
            self.retry_timer = None

    def _retry_timed_out(self, request_id: int) -> None:
        self.retry_timer = None
        self.pending.pop(request_id, None)
        self.last_finished_turn_id = None
        self.ui.retry_failed("等待确认超时，请重新打开会话确认状态。")

    def _handle_retry(self, kind: str, message: dict[str, object]) -> None:
        self._cancel_retry_timer()
        error = message.get("error")
        if isinstance(error, dict):
            detail = text_value(error.get("message")) or "请求失败"
            if kind == "retry_revert" and "thread/revert only supports paginated threads" in detail.lower():
                self._request_retry("retry_rollback")
            else:
                self.ui.retry_failed(detail)
            return
        result = message.get("result")
        thread = result.get("thread") if isinstance(result, dict) else None
        self.last_finished_turn_id = None
        if not isinstance(thread, dict) or thread.get("id") != self.thread_id:
            self.ui.retry_failed("未收到会话确认，请重新打开会话确认状态。")
            return
        self.ui.retry_committed()

    def interrupt_turn(self, completion_status: str = "interrupted") -> None:
        self.cancel_watchdog()
        self.blocking_items.clear()
        process = self.process
        resume_id = self.thread_id
        workspace = Path(self.workspace)
        token = self.token
        if not process:
            self.ui.turn_completed(completion_status)
            return
        if self.thread_id and self.active_turn_id:
            self.request("turn/interrupt", {"threadId": self.thread_id, "turnId": self.active_turn_id}, "interrupt")
        self.ui.turn_completed(completion_status)
        self.process = None
        self.stdin = None
        self.thread_id = None
        self.active_turn_id = None
        self.pending.clear()

        def replace_server() -> None:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=2)
            self.ui.root.after(0, lambda: self._restart_after_interrupt(workspace, token, resume_id))

        threading.Thread(target=replace_server, daemon=True).start()

    def _restart_after_interrupt(self, workspace: Path, token: str, resume_id: str | None) -> None:
        if self.process is not None:
            return
        self.start(workspace, token, resume_id=resume_id)
        self.ui.inline_event("任务已暂停", "点击继续后，将从当前会话继续")

    def refresh_history(self) -> None:
        self.history_pages = []
        self._request_history_page()

    def _request_history_page(self, cursor: str | None = None) -> None:
        params = {"limit": 100, "sortKey": "recency_at", "sortDirection": "desc", "modelProviders": ["glm"]}
        if cursor:
            params["cursor"] = cursor
        self.thread_list_id = self.request("thread/list", params, "history")

    def resume(self, thread_id: str) -> None:
        policy = execution_policy(self.ui.execution_mode, self.workspace)
        self.thread_resume_id = self.request("thread/resume", {"threadId": thread_id, "developerInstructions": self._thread_params()["developerInstructions"], "model": self.ui.selected_model, "modelProvider": "glm", "approvalPolicy": policy["approvalPolicy"], "sandbox": policy["sandbox"], "config": {"model_reasoning_effort": self.ui.selected_reasoning_effort}}, "resume")

    def delete_history(self, thread_ids: list[str]) -> None:
        for thread_id in thread_ids:
            request_id = self.request("thread/delete", {"threadId": thread_id}, "delete")
            self.delete_requests[request_id] = thread_id
        self.delete_timer = self.ui.root.after(30_000, lambda: self._finish_deletes("等待删除确认超时。"))

    def _finish_deletes(self, error: str | None = None) -> None:
        if self.delete_timer is not None:
            self.ui.root.after_cancel(self.delete_timer)
            self.delete_timer = None
        for request_id, thread_id in self.delete_requests.items():
            self.pending.pop(request_id, None)
            self.delete_results[thread_id] = error
        self.delete_requests.clear()
        results, self.delete_results = self.delete_results, {}
        self.ui.history_deleted(results)
        if self.initialized:
            self.refresh_history()

    def _notification(self, method: str, params: dict[str, object]) -> None:
        if params.get("threadId") and params["threadId"] != self.thread_id:
            return
        event_turn = params.get("turnId") or (params.get("turn") or {}).get("id")
        if event_turn:
            if self.active_turn_id and event_turn != self.active_turn_id:
                return
            if not self.ui.busy and not (method == "turn/completed" and event_turn == self.active_turn_id):
                return
        if method == "serverRequest/resolved":
            request_id = params.get("requestId")
            self.pending_user_questions.pop(str(request_id), None)
            self.ui.server_request(request_id, "local/userQuestionsResolved", {})
            self.model_progress()
        elif method == "turn/started":
            turn = params.get("turn") if isinstance(params.get("turn"), dict) else {}
            self.active_turn_id = text_value(turn.get("id"))
            self.ui.turn_server_started()
            self.model_progress()
        elif method == "item/agentMessage/delta":
            self.model_progress()
            self.ui.agent_delta(text_value(params.get("delta")) or "")
        elif method in {"item/reasoning/summaryTextDelta", "item/reasoning/textDelta"}:
            self.model_progress()
            self.ui.reasoning_delta(text_value(params.get("delta")) or "")
        elif method == "item/started":
            item = params.get("item") if isinstance(params.get("item"), dict) else {}
            item_type = text_value(item.get("type")) or "工具"
            item_id = text_value(item.get("id"))
            if item_type in {"commandExecution", "fileChange", "mcpToolCall", "dynamicToolCall", "webSearch", "imageGeneration", "collabAgentToolCall"} and item.get("id"):
                self.blocking_items.add(str(item["id"]))
            self.model_progress()
            if item_type == "contextCompaction":
                self.ui.finish_reasoning()
                self.ui.inline_event("正在压缩上下文", "会话较长，整理后继续当前任务")
            elif item_type == "imageView":
                self.ui.finish_reasoning()
                path = local_image_path(text_value(item.get("path")) or "", Path(self.workspace))
                if path:
                    self.ui.image_ready(path)
            elif item_type == "commandExecution":
                self.ui.finish_reasoning()
                item_id = item_id or uuid.uuid4().hex
                command = text_value(item.get("command")) or "正在启动"
                self.active_command_id = item_id
                self.command_details[item_id] = (command, "")
                self.ui.command_update(item_id, command, "", False)
            elif item_type == "fileChange":
                self.ui.finish_reasoning()
                self.ui.activity_update("修改文件", text_value(item.get("name")) or "正在应用修改")
            elif item_type in {"reasoning", "agentMessage", "userMessage"}:
                self.ui.finish_reasoning()
            else:
                self.ui.finish_reasoning()
                self.ui.inline_event("准备" + item_type, text_value(item.get("command")) or text_value(item.get("name")) or "")
        elif method == "item/completed":
            item = params.get("item") if isinstance(params.get("item"), dict) else {}
            item_id = text_value(item.get("id")) or ""
            self.blocking_items.discard(item_id)
            self.model_progress()
            item_type = text_value(item.get("type"))
            if item_type == "reasoning":
                self.ui.finish_reasoning()
            elif item_type == "contextCompaction":
                self.ui.inline_event("上下文压缩完成", "已保留关键信息，继续当前任务")
            elif item_type == "commandExecution" and item_id in self.command_details:
                command, output = self.command_details.pop(item_id)
                self.ui.command_update(item_id, command, output, True)
                if self.active_command_id == item_id:
                    self.active_command_id = None
        elif method in {"item/commandExecution/outputDelta", "command/exec/outputDelta", "process/outputDelta"}:
            delta = text_value(params.get("delta")) or text_value(params.get("output")) or ""
            item_id = text_value(params.get("itemId")) or self.active_command_id
            if delta and item_id and item_id in self.command_details:
                command, output = self.command_details[item_id]
                output += delta
                if len(output) > 100_000:
                    output = "…较早的命令输出已省略…\n" + output[-99_980:]
                self.command_details[item_id] = (command, output)
                self.ui.command_update(item_id, command, output, False)
        elif method in {"item/fileChange/outputDelta", "item/fileChange/patchUpdated"}:
            self.ui.activity_update("修改文件", text_value(params.get("delta")) or "文件修改已生成")
        elif method == "turn/completed":
            turn = params.get("turn") if isinstance(params.get("turn"), dict) else {}
            self.completed_turn_duration = processing_duration(turn)
            self.cancel_watchdog()
            self.blocking_items.clear()
            self.active_turn_id = None
            self.last_finished_turn_id = text_value(turn.get("id"))
            if self.ui.busy:
                self.ui.turn_completed(text_value(turn.get("status")) or "completed")
            if self.last_finished_turn_id and self.can_retry:
                self.ui.show_retry_button()
            self.refresh_history()
        elif method == "error":
            if not self.ui.busy:
                return
            error = params.get("error") or {}
            detail = text_value(error.get("message")) or "模型连接失败"
            self.ui.inline_event("正在重新连接" if params.get("willRetry") else "模型连接失败", detail, True)
            if params.get("willRetry"):
                self.model_progress()
            else:
                self.cancel_watchdog()
                self.blocking_items.clear()
                self.ui.turn_completed("failed")

    def _dynamic_tool(self, request_id: object, params: dict[str, object]) -> None:
        args = params.get("arguments")
        if isinstance(args, str):
            try:
                args = json.loads(args)
            except json.JSONDecodeError:
                args = {}
        if not isinstance(args, dict):
            args = {}
        tool = text_value(params.get("tool"))
        if tool == "ask_user":
            self.request_user_questions(request_id, args, dynamic=True)
            return
        if tool != "generate_image":
            self.response(request_id, {"success": False, "contentItems": [{"type": "inputText", "text": "未知工具"}]})
            return
        self.ui.inline_event("Agent 调用图片生成", text_value(args.get("prompt")) or "")

        def work() -> None:
            try:
                path = ImageGenerator(self.token, self.ui.api_origin, Path(self.workspace), self.ui.inline_event_threadsafe).generate(args)
                self.ui.root.after(0, lambda: self.ui.image_ready(path))
                self.response(request_id, {"success": True, "contentItems": [{"type": "inputText", "text": f"图片已保存到：{path}"}]})
            except Exception as exc:
                self.ui.root.after(0, lambda: self.ui.inline_event("图片生成失败", str(exc), True))
                self.response(request_id, {"success": False, "contentItems": [{"type": "inputText", "text": f"图片生成失败：{exc}"}]})

        threading.Thread(target=work, daemon=True).start()


class CodexGLMWindow:
    instances: list["CodexGLMWindow"] = []
    activation_order: list["CodexGLMWindow"] = []
    active_window: "CodexGLMWindow | None" = None
    application_root: tk.Misc | None = None
    native_drop_target: NativeWindowsFileDrop | None = None
    running_thread_ids: set[str] = set()
    shared_history: dict[str, dict[str, object]] = {}
    shared_history_order: list[str] = []
    deleted_history_ids: set[str] = set()
    running_spinner_frames = ("◴", "◷", "◶", "◵")
    running_spinner_index = 0
    running_spinner_timer = None

    def __init__(self, root: tk.Misc, initial_workspace: Path | None = None,
                 resume_thread_id: str | None = None) -> None:
        cls = type(self)
        cls._live_windows()
        host = root if isinstance(root, (tk.Tk, tk.Toplevel)) else root.winfo_toplevel()
        if cls.application_root is None:
            cls.application_root = host
            host.title(f"筑手 Windows {APP_VERSION} · build{APP_BUILD}")
            host.geometry("1380x860")
            host.minsize(1040, 650)
            host.configure(bg="#101010")
            host.grid_columnconfigure(0, weight=1)
            host.grid_rowconfigure(0, weight=1)
        self.window = host
        self.root = tk.Frame(host, bg="#101010", bd=0, highlightthickness=0)
        self.root.grid(row=0, column=0, sticky="nsew")
        self.closed = False
        self.initial_workspace = initial_workspace
        self.resume_thread_id = resume_thread_id
        self.store = SecretStore()
        self.client = AppServerClient(self)
        self.token: str | None = None
        self.api_origin = DEFAULT_API_ORIGIN
        self.selected_model = DEFAULT_MODEL
        self.selected_reasoning_effort = DEFAULT_REASONING_EFFORT
        self.execution_mode = "ask"
        self.execution_settings_path = app_data_dir() / "execution_mode.txt"
        self.model_settings_path = app_data_dir() / "selected_model.txt"
        self.reasoning_settings_path = app_data_dir() / "reasoning_effort.txt"
        self.api_origin_settings_path = app_data_dir() / "api_origin.txt"
        self.workspace: Path | None = initial_workspace
        self.attachments: list[Path] = []
        self.pending_direction_queue: list[dict[str, object]] = []
        self.pending_dispatch_token = None
        self.history: list[dict[str, object]] = []
        self.history_groups: dict[str, tuple[Path | None, list[tuple[str, str]]]] = {}
        self.history_headers: dict[str, tuple[tk.Frame, tk.Label, tk.Button, tk.Button]] = {}
        self.history_buttons: dict[str, tk.Button] = {}
        self.deleting_history_ids: set[str] = set()
        self.history_menu = None
        self.history_font = tkfont.Font(root=host, family="Segoe UI", size=10)
        self.history_group_font = tkfont.Font(root=host, family="Segoe UI", size=10, weight="bold")
        self.general_history_path = self._history_path(str(app_data_dir() / GENERAL_WORKSPACE))
        self.image_buttons: list[tk.Button] = []
        self.question_cards: dict[str, UserQuestionCard] = {}
        self.attachment_photos: list[object] = []
        self.native_drop_enabled = False
        self.image_preview = None
        self.current_assistant = False
        self.retry_widget = None
        self.retry_editor = None
        self.retry_submission = None
        self.retry_prefix = (0, 0, 0)
        self.busy = False
        self.paused = False
        self.processing_started_at: float | None = None
        self.processing_timer = None
        self.resume_requested = False
        self.reasoning_chunks: list[str] = []
        self.reasoning_expanded = False
        self.reasoning_header_start = ""
        self.reasoning_detail_start = ""
        self.reasoning_detail_end = ""
        self.reasoning_finished = False
        self.reasoning_blocks: list[dict[str, object]] = []
        self.reasoning_current_block: dict[str, object] | None = None
        self.activity_row: int | None = None
        self.activity_title = ""
        self.command_details: dict[int, str] = {}
        self.command_row_ids: dict[str, int] = {}
        self.expanded_command_index: int | None = None
        self.marquee_active = False
        self.marquee_timer: str | None = None
        self.marquee_started_at = 0.0
        self.marquee_items: list[int] = []
        self._styles()
        self._build()
        if self.workspace:
            self.project_label.configure(text=self.workspace.name or str(self.workspace))
            self.title_label.configure(text=self.workspace.name or "项目会话")
        self.instances.append(self)
        self._activate_window(self)
        self.window.protocol("WM_DELETE_WINDOW", self.close_window)
        self.root.after(100, self.startup)

    @classmethod
    def _live_windows(cls) -> list["CodexGLMWindow"]:
        live = []
        for window in tuple(cls.instances):
            try:
                exists = bool(window.root.winfo_exists()) and bool(window.window.winfo_exists())
            except (tk.TclError, AttributeError):
                exists = False
            if exists and not window.closed:
                live.append(window)
            else:
                if window in cls.instances:
                    cls.instances.remove(window)
                if window in cls.activation_order:
                    cls.activation_order.remove(window)
        cls.activation_order[:] = [window for window in cls.activation_order if window in live]
        if cls.active_window not in live:
            cls.active_window = None
        try:
            if cls.application_root is not None and not cls.application_root.winfo_exists():
                cls.application_root = None
                cls.native_drop_target = None
        except tk.TclError:
            cls.application_root = None
            cls.native_drop_target = None
        return live

    @classmethod
    def _activate_window(cls, selected: "CodexGLMWindow") -> None:
        live = cls._live_windows()
        if selected not in live:
            return
        selected._render_history(cls._shared_history_snapshot())
        selected.root.grid()
        selected.root.tkraise()
        for window in live:
            if window is selected:
                continue
            try:
                window.root.grid_remove()
            except tk.TclError:
                pass
        if selected in cls.activation_order:
            cls.activation_order.remove(selected)
        cls.activation_order.append(selected)
        cls.active_window = selected

    def close_window(self) -> None:
        cls = type(self)
        host = self.window
        for task in tuple(cls._live_windows()):
            task._finish_processing_timer()
            task.closed = True
            thread_id = task.client.thread_id
            task.client.stop()
            if task.client.poll_timer is not None:
                try:
                    task.root.after_cancel(task.client.poll_timer)
                except tk.TclError:
                    pass
                task.client.poll_timer = None
            if thread_id:
                cls.running_thread_ids.discard(thread_id)
            try:
                task.root.destroy()
            except tk.TclError:
                pass
        cls.instances.clear()
        cls.activation_order.clear()
        cls.active_window = None
        cls.application_root = None
        cls.native_drop_target = None
        cls.running_spinner_timer = None
        try:
            host.destroy()
        except tk.TclError:
            pass

    @classmethod
    def refresh_running_indicators(cls) -> None:
        for window in tuple(cls.instances):
            try:
                window.refresh_running_titles()
                window.fit_history_titles()
            except tk.TclError:
                pass

    @classmethod
    def start_running_animation(cls) -> None:
        if cls.running_spinner_timer is not None or not cls.running_thread_ids:
            return
        live = next((window for window in cls.instances if window.root.winfo_exists()), None)
        if live is None:
            return
        try:
            cls.running_spinner_timer = live.root.after(160, cls._advance_running_animation)
        except tk.TclError:
            cls.running_spinner_timer = None

    @classmethod
    def _advance_running_animation(cls) -> None:
        cls.running_spinner_timer = None
        if not cls.running_thread_ids:
            return
        cls.running_spinner_index = (cls.running_spinner_index + 1) % len(cls.running_spinner_frames)
        cls.refresh_running_indicators()
        cls.start_running_animation()

    def refresh_running_titles(self) -> None:
        glyph = self.running_spinner_frames[self.running_spinner_index]
        width = max(30, self.history_list.winfo_width() - 36)
        for _, sessions in self.history_groups.values():
            for thread_id, title in sessions:
                label = (glyph + " " if thread_id in self.running_thread_ids else "") + title
                button = self.history_buttons[thread_id]
                label = self._fit_sidebar_title(label, width, self.history_font)
                color = "#3a3a3a" if thread_id == self.client.thread_id else "#242424"
                if button.cget("text") != label or button.cget("background") != color:
                    button.configure(text=label, background=color)

    @classmethod
    def _shared_history_snapshot(cls) -> list[dict[str, object]]:
        threads = {key: value for key, value in cls.shared_history.items()
                   if key not in cls.deleted_history_ids}
        for window in cls.instances:
            thread_id = window.client.thread_id or window.resume_thread_id
            if thread_id and thread_id not in cls.deleted_history_ids and thread_id not in threads:
                threads[thread_id] = {"id": thread_id,
                                      "cwd": str(window.workspace or "通用会话"),
                                      "preview": "正在进行的会话"}
        order = [window.client.thread_id or window.resume_thread_id for window in cls.instances]
        ids = list(dict.fromkeys([value for value in order if value] + cls.shared_history_order))
        return [threads[thread_id] for thread_id in ids
                if thread_id in threads and thread_id not in cls.deleted_history_ids]

    @classmethod
    def sync_history(cls, incoming: list[object]) -> None:
        incoming_ids = []
        for item in incoming:
            if not isinstance(item, dict):
                continue
            thread_id = text_value(item.get("id"))
            if not thread_id or thread_id in cls.deleted_history_ids:
                continue
            incoming_ids.append(thread_id)
            entry = dict(cls.shared_history.get(thread_id, {"id": thread_id}))
            for key in ("preview", "cwd"):
                if key in item:
                    entry[key] = item[key]
            cls.shared_history[thread_id] = entry
        cls.shared_history_order[:] = list(dict.fromkeys(incoming_ids + cls.shared_history_order))
        snapshot = cls._shared_history_snapshot()
        for window in tuple(cls.instances):
            window._render_history(snapshot)

    @classmethod
    def forget_history(cls, thread_ids: set[str]) -> None:
        cls.deleted_history_ids.update(thread_ids)
        for thread_id in thread_ids:
            cls.shared_history.pop(thread_id, None)
        cls.shared_history_order[:] = [value for value in cls.shared_history_order if value not in thread_ids]
        cls.sync_history([])

    def open_task_window(self, workspace: Path | None = None,
                         resume_thread_id: str | None = None) -> None:
        self._live_windows()
        if resume_thread_id:
            for window in self.instances:
                if window.client.thread_id == resume_thread_id:
                    self._activate_window(window)
                    return
        if len(self.running_thread_ids) >= 3:
            messagebox.showinfo("并行任务已满", "已有 3 个任务正在运行，请等待一个任务完成或先停止一个任务。", parent=self.root)
            return
        CodexGLMWindow(self.window, initial_workspace=workspace, resume_thread_id=resume_thread_id)

    def _styles(self) -> None:
        style = ttk.Style()
        style.theme_use("clam")
        style.configure("Panel.TFrame", background="#171717")
        style.configure("Main.TFrame", background="#111111")
        style.configure("TButton", padding=(10, 7), background="#2b2d30", foreground="#ededed", bordercolor="#3b3d40", lightcolor="#2b2d30", darkcolor="#2b2d30")
        style.map("TButton", background=[("active", "#3a3d41"), ("pressed", "#242629")], foreground=[("disabled", "#777777")])
        style.configure("Primary.TButton", padding=(12, 8), background="#2f76c7", foreground="white", bordercolor="#2f76c7", lightcolor="#2f76c7", darkcolor="#2f76c7")
        style.map("Primary.TButton", background=[("active", "#3d86d5"), ("pressed", "#2868af")])
        style.configure("Dark.TCombobox", padding=(8, 6), foreground="#e8e8e8", fieldbackground="#292b2f", background="#292b2f", bordercolor="#3b3d40", lightcolor="#292b2f", darkcolor="#292b2f", arrowcolor="#bbbbbb")
        style.map("Dark.TCombobox", fieldbackground=[("readonly", "#292b2f")], foreground=[("readonly", "#e8e8e8")], selectbackground=[("readonly", "#292b2f")], selectforeground=[("readonly", "#e8e8e8")])
        style.configure("Dark.Vertical.TScrollbar", width=8, troughcolor="#1f2022", background="#55585d", bordercolor="#1f2022", lightcolor="#55585d", darkcolor="#55585d")

    def _build(self) -> None:
        self.root.grid_columnconfigure(0, weight=1)
        self.root.grid_rowconfigure(0, weight=1)
        self.panes = tk.PanedWindow(self.root, orient="horizontal", background="#202124",
                                    borderwidth=0, relief="flat", sashwidth=7,
                                    sashrelief="raised", sashpad=1, showhandle=True,
                                    handlesize=8, handlepad=4, sashcursor="sb_h_double_arrow",
                                    opaqueresize=True)
        self.panes.grid(row=0, column=0, sticky="nsew")
        sidebar = ttk.Frame(self.root, style="Panel.TFrame", padding=18, width=240)
        sidebar.grid_propagate(False)
        sidebar.grid_columnconfigure(0, weight=1)
        sidebar.grid_rowconfigure(8, weight=1)
        ttk.Label(sidebar, text="筑手", foreground="#f2f2f2", background="#171717", font=("Segoe UI", 18, "bold")).grid(row=0, column=0, sticky="w", pady=(0, 25))
        ttk.Label(sidebar, text="当前项目", foreground="#929292", background="#171717").grid(row=1, column=0, sticky="w")
        self.project_label = ttk.Label(sidebar, text="未选择项目", foreground="#d0d0d0", background="#171717", wraplength=215)
        self.project_label.grid(row=2, column=0, sticky="w", pady=(4, 8))
        ttk.Button(sidebar, text="选择项目文件夹…", command=self.choose_project).grid(row=3, column=0, sticky="ew", pady=(0, 6))
        ttk.Button(sidebar, text="＋ 新建任务", command=self.new_task).grid(row=4, column=0, sticky="ew", pady=(6, 16))
        ttk.Label(sidebar, text="● App Server", foreground="#3fb950", background="#171717").grid(row=5, column=0, sticky="w")
        ttk.Label(sidebar, text="历史会话", foreground="#929292", background="#171717").grid(row=6, column=0, sticky="w", pady=(15, 5))
        history_frame = ttk.Frame(sidebar, style="Panel.TFrame")
        history_frame.grid(row=7, column=0, rowspan=2, sticky="nsew")
        history_frame.grid_rowconfigure(0, weight=1)
        history_frame.grid_columnconfigure(0, weight=1)
        self.history_list = tk.Canvas(history_frame, bg="#171717", bd=0, highlightthickness=0, yscrollincrement=16)
        self.history_list.grid(row=0, column=0, sticky="nsew")
        self.history_rows = tk.Frame(self.history_list, bg="#171717", bd=0)
        self.history_rows.grid_columnconfigure(0, weight=1)
        self.history_rows_id = self.history_list.create_window(0, 0, anchor="nw", window=self.history_rows)
        self.history_rows.bind("<Configure>", lambda _event: self.history_list.configure(
            scrollregion=self.history_list.bbox(self.history_rows_id)))
        self.history_rows.bind("<MouseWheel>", self._scroll_history)
        self.history_scrollbar = MacScrollbar(history_frame, self.history_list.yview, "#171717")
        self.history_scrollbar.grid(row=0, column=1, sticky="ns")
        self.history_list.configure(yscrollcommand=self.history_scrollbar.set)
        self.history_list.bind("<MouseWheel>", self._scroll_history)
        self.history_list.bind("<Configure>", self.fit_history_titles)

        center = ttk.Frame(self.root, style="Main.TFrame")
        center.grid_rowconfigure(2, weight=1)
        center.grid_columnconfigure(0, weight=1)
        header = ttk.Frame(center, style="Main.TFrame", padding=(25, 18))
        header.grid(row=0, column=0, sticky="ew")
        header.grid_columnconfigure(0, weight=1)
        self.title_label = ttk.Label(header, text="通用会话", width=1, foreground="#f2f2f2", background="#111111", font=("Segoe UI", 16, "bold"))
        self.title_label.grid(row=0, column=0, sticky="ew")
        self.header_model_label = ttk.Label(header, text=f"模型：{MODEL_LABELS.get(self.selected_model, self.selected_model)}", foreground="#929292", background="#111111")
        self.header_model_label.grid(row=1, column=0, sticky="w", pady=(3, 0))
        self.pending_questions_button = ttk.Button(header, text="待回答", width=12, command=self.reveal_pending_question)
        self.pending_questions_button.grid(row=0, column=1, rowspan=2, sticky="e", padx=(6, 8))
        self.pending_questions_button.grid_remove()
        ttk.Button(header, text="设置 API", command=self.edit_token).grid(row=0, column=2, rowspan=2, sticky="e")
        self.marquee = tk.Canvas(center, height=3, bg="#111111", highlightthickness=0, bd=0)
        self.marquee.grid(row=1, column=0, sticky="ew")
        for color in ("#171717", "#292a2c", "#5a5c60", "#292a2c", "#171717"):
            self.marquee_items.append(self.marquee.create_rectangle(0, 0, 0, 3, fill=color, outline="", state="hidden"))
        chat_frame = tk.Frame(center, bg="#111111", bd=0, highlightthickness=0)
        chat_frame.grid(row=2, column=0, sticky="nsew")
        chat_frame.grid_rowconfigure(0, weight=1)
        chat_frame.grid_columnconfigure(0, weight=1)
        self.chat = tk.Text(chat_frame, width=1, wrap="word", bg="#111111", fg="#e8e8e8", insertbackground="#e8e8e8", relief="flat", borderwidth=0, padx=25, pady=20, font=("Segoe UI", 12), state="disabled")
        self.chat.grid(row=0, column=0, sticky="nsew")
        self.chat_scrollbar = MacScrollbar(chat_frame, self.chat.yview, "#111111")
        self.chat_scrollbar.grid(row=0, column=1, sticky="ns", pady=4)
        self.chat.configure(yscrollcommand=self.chat_scrollbar.set)
        self.chat.tag_configure("user", foreground="#8fc4ff", font=("Segoe UI", 11, "bold"), spacing1=14)
        self.chat.tag_configure("agent", foreground="#63e576", font=("Segoe UI", 11, "bold"), spacing1=14)
        self.chat.tag_configure("event", foreground="#8f8f8f", font=("Segoe UI", 10), lmargin1=14, spacing1=7, spacing3=7)
        self.chat.tag_configure("duration", foreground="#999999", font=("Segoe UI", 10), spacing1=7, spacing3=4)
        self.chat.tag_configure("duration_separator", foreground="#383838", font=("Segoe UI", 4), spacing3=5)
        self.chat.tag_configure("reasoning", foreground="#a9a9a9", background="#262626", lmargin1=10, lmargin2=10, spacing1=6, spacing3=6)
        self.chat.tag_configure("reasoning_detail", foreground="#a9a9a9", background="#202020", lmargin1=22, lmargin2=22, spacing1=4, spacing3=6)
        self.chat.bind("<Button-1>", self._chat_reasoning_clicked, add="+")
        self.chat.bind("<Motion>", self._chat_reasoning_motion, add="+")
        self.chat.insert("end", "和筑手一起完成任务\n", "agent")
        self.chat.insert("end", "选择项目后，Agent 可以读取文件、修改代码、运行命令并显示整个工作过程。\n\n", "event")
        self.chat.configure(state="disabled")
        self.pending_bar = ttk.Frame(center, style="Panel.TFrame", padding=(14, 8))
        self.pending_bar.grid(row=3, column=0, sticky="ew", padx=25, pady=(6, 0))
        self.pending_bar.grid_columnconfigure(0, weight=1)
        self.pending_label = ttk.Label(self.pending_bar, text="", width=1, foreground="#e4e4e4", background="#171717")
        self.pending_label.grid(row=0, column=0, sticky="ew")
        self.pending_canvas = tk.Canvas(self.pending_bar, bg="#171717", height=36, highlightthickness=0, bd=0)
        self.pending_canvas.grid(row=1, column=0, columnspan=3, sticky="ew", pady=(6, 0))
        self.pending_rows = tk.Frame(self.pending_canvas, bg="#171717")
        self.pending_rows_window = self.pending_canvas.create_window((0, 0), window=self.pending_rows, anchor="nw")
        self.pending_canvas.bind("<Configure>", lambda event: self.pending_canvas.itemconfigure(self.pending_rows_window, width=event.width))
        self.pending_rows.bind("<Configure>", lambda _event: self.pending_canvas.configure(scrollregion=self.pending_canvas.bbox("all")))
        self.pending_scrollbar = MacScrollbar(self.pending_bar, self.pending_canvas.yview, "#171717")
        self.pending_scrollbar.configure(height=36)
        self.pending_scrollbar.grid(row=1, column=3, sticky="ns", pady=(6, 0))
        self.pending_canvas.configure(yscrollcommand=self.pending_scrollbar.set)
        self.pending_canvas.bind("<MouseWheel>", self._scroll_pending_queue)
        self.pending_action = ttk.Button(self.pending_bar, text="调整方向", command=self.apply_pending_direction)
        self.pending_action.grid(row=0, column=1, padx=(8, 4))
        ttk.Button(self.pending_bar, text="清空", command=self.clear_pending_direction, width=5).grid(row=0, column=2)
        self.pending_bar.grid_remove()

        composer = ttk.Frame(center, style="Main.TFrame", padding=(25, 12, 25, 18))
        composer.grid(row=4, column=0, sticky="ew")
        composer.grid_columnconfigure(0, weight=1)
        self.composer_shell = tk.Frame(composer, bg="#202124", highlightthickness=1, highlightbackground="#383a3e", highlightcolor="#4b91df", bd=0)
        self.composer_shell.grid(row=0, column=0, sticky="ew")
        self.processing_hint = tk.Label(composer, text=COMPOSER_HINT, bg="#111111", fg="#888888", anchor="w", font=("Segoe UI", 9))
        self.processing_hint.grid(row=1, column=0, sticky="ew", pady=(6, 0))
        self.composer_shell.grid_columnconfigure(0, weight=1)
        self.attachment_bar = tk.Canvas(self.composer_shell, height=82, bg="#202124", bd=0, highlightthickness=0)
        self.attachment_bar.grid(row=0, column=0, columnspan=2, sticky="ew", padx=11, pady=(9, 0))
        self.attachment_cards = tk.Frame(self.attachment_bar, bg="#202124")
        self.attachment_cards_window = self.attachment_bar.create_window((0, 0), window=self.attachment_cards, anchor="nw")
        self.attachment_bar.bind("<Configure>", self._resize_attachment_canvas)
        self.attachment_bar.bind("<Shift-MouseWheel>", self._scroll_attachment_cards)
        self.attachment_bar.grid_remove()
        self.input = tk.Text(self.composer_shell, width=1, height=3, wrap="word", bg="#202124", fg="#eeeeee", insertbackground="#eeeeee", selectbackground="#315f8f", relief="flat", bd=0, highlightthickness=0, font=("Segoe UI", 12), padx=13, pady=11, undo=True, maxundo=100)
        self.input.grid(row=1, column=0, sticky="ew")
        self.input_scrollbar = ttk.Scrollbar(self.composer_shell, orient="vertical", command=self.input.yview, style="Dark.Vertical.TScrollbar")
        self.input.configure(yscrollcommand=self.input_scrollbar.set)
        self.input.bind("<Return>", self.on_return)
        self.input.bind("<<Paste>>", self.paste_clipboard)
        self.input.bind("<FocusIn>", lambda _event: self.composer_shell.configure(highlightbackground="#4b91df"))
        self.input.bind("<FocusOut>", lambda _event: self.composer_shell.configure(highlightbackground="#383a3e"))
        tk.Frame(self.composer_shell, bg="#303236", height=1).grid(row=2, column=0, columnspan=2, sticky="ew", padx=10)
        controls = tk.Frame(self.composer_shell, bg="#202124")
        controls.grid(row=3, column=0, columnspan=2, sticky="ew", padx=10, pady=(7, 9))
        controls.grid_columnconfigure(2, weight=1)
        self.add_button = tk.Button(controls, text="+", command=self.show_add_menu, width=3, bg="#2c2e31", fg="#eeeeee", activebackground="#414449", activeforeground="#ffffff", relief="flat", bd=0, font=("Segoe UI", 13), cursor="hand2")
        self.add_button.grid(row=0, column=0, sticky="w")
        self.permission_var = tk.StringVar(value=EXECUTION_MODES[self.execution_mode])
        self.permission_combo = ttk.Combobox(controls, textvariable=self.permission_var, values=list(EXECUTION_MODES.values()), state="readonly", width=8, style="Dark.TCombobox")
        self.permission_combo.grid(row=0, column=1, sticky="w", padx=(7, 0))
        self.permission_combo.bind("<<ComboboxSelected>>", self.permission_changed)
        self.model_var = tk.StringVar(value=MODEL_LABELS.get(self.selected_model, self.selected_model))
        self.model_combo = ttk.Combobox(controls, textvariable=self.model_var, values=[label for _, label in MODEL_OPTIONS], state="readonly", width=16, style="Dark.TCombobox")
        self.model_combo.grid(row=0, column=3, sticky="e", padx=(8, 0))
        self.model_combo.bind("<<ComboboxSelected>>", self.model_changed)
        self.reasoning_var = tk.StringVar(value=REASONING_LABELS[self.selected_reasoning_effort])
        self.reasoning_combo = ttk.Combobox(controls, textvariable=self.reasoning_var, values=[label for _, label in REASONING_OPTIONS], state="readonly", width=5, style="Dark.TCombobox")
        self.reasoning_combo.grid(row=0, column=4, sticky="e", padx=(7, 0))
        self.reasoning_combo.bind("<<ComboboxSelected>>", self.reasoning_changed)
        self.reasoning_combo.configure(takefocus=True)
        self.reasoning_combo.bind("<Enter>", lambda _event: self.reasoning_combo.configure(cursor="hand2"))
        self.send_button = ttk.Button(controls, text="发送", command=self.send_message, style="Primary.TButton", width=4)
        self.send_button.grid(row=0, column=5, sticky="e", padx=(8, 0))
        self.stop_button = ttk.Button(controls, text="■", command=self.stop_turn, width=4)
        self.stop_button.grid(row=0, column=5, sticky="e", padx=(8, 0))
        self.stop_button.grid_remove()
        self.stop_button.configure(state="disabled")
        self._register_attachment_drop()
        if type(self).native_drop_target is None:
            type(self).native_drop_target = NativeWindowsFileDrop(
                self.window,
                type(self)._route_native_drop,
            )
        self.native_drop_enabled = type(self).native_drop_target.enabled
        inspector = ttk.Frame(self.root, style="Panel.TFrame", padding=16, width=300)
        inspector.grid_propagate(False)
        inspector.grid_rowconfigure(1, weight=1)
        inspector.grid_columnconfigure(0, weight=1)
        ttk.Label(inspector, text="本轮工作", foreground="#f2f2f2", background="#171717", font=("Segoe UI", 14, "bold")).grid(row=0, column=0, sticky="w")
        events_frame = tk.Frame(inspector, bg="#202020", bd=0, highlightthickness=0)
        events_frame.grid(row=1, column=0, sticky="nsew", pady=(12, 0))
        events_frame.grid_rowconfigure(0, weight=1)
        events_frame.grid_columnconfigure(0, weight=1)
        self.events = tk.Listbox(events_frame, bg="#202020", fg="#d0d0d0", relief="flat", borderwidth=0, highlightthickness=0, font=("Segoe UI", 10), activestyle="none")
        self.events.grid(row=0, column=0, sticky="nsew")
        self.events_scrollbar = MacScrollbar(events_frame, self.events.yview, "#202020")
        self.events_scrollbar.grid(row=0, column=1, sticky="ns", pady=4)
        self.events.configure(yscrollcommand=self.events_scrollbar.set)
        self.events.bind("<ButtonRelease-1>", self.event_clicked)
        self.events.bind("<Motion>", self._events_motion)
        self.command_detail_frame = tk.Frame(inspector, bg="#202020", height=190)
        self.command_detail_frame.grid(row=2, column=0, sticky="nsew", pady=(8, 0))
        self.command_detail_frame.grid_propagate(False)
        self.command_detail_frame.grid_rowconfigure(1, weight=1)
        self.command_detail_frame.grid_columnconfigure(0, weight=1)
        detail_header = tk.Frame(self.command_detail_frame, bg="#202020")
        detail_header.grid(row=0, column=0, columnspan=2, sticky="ew", padx=8, pady=(5, 2))
        tk.Label(detail_header, text="命令详情", bg="#202020", fg="#d0d0d0", anchor="w").pack(side="left", fill="x", expand=True)
        tk.Button(detail_header, text="×", command=self.close_command_detail, bg="#292b2f", fg="#d5d5d5", activebackground="#44474c", activeforeground="#ffffff", relief="flat", bd=0, width=3).pack(side="right")
        self.command_detail_text = tk.Text(self.command_detail_frame, wrap="word", bg="#171717", fg="#d0d0d0", relief="flat", borderwidth=0, highlightthickness=0, font=("Consolas", 9), padx=8, pady=6, state="disabled")
        self.command_detail_text.grid(row=1, column=0, sticky="nsew", padx=(6, 0), pady=(0, 6))
        self.command_detail_scrollbar = MacScrollbar(self.command_detail_frame, self.command_detail_text.yview, "#171717")
        self.command_detail_scrollbar.grid(row=1, column=1, sticky="ns", padx=(0, 5), pady=(0, 6))
        self.command_detail_text.configure(yscrollcommand=self.command_detail_scrollbar.set)
        self.command_detail_frame.grid_remove()
        self.status = ttk.Label(inspector, text="● 未连接", foreground="#e3a72f", background="#171717", wraplength=300)
        self.status.grid(row=3, column=0, sticky="sw", pady=(12, 0))
        self.panes.add(sidebar, minsize=190, stretch="never")
        self.panes.add(center, minsize=460, stretch="always")
        self.panes.add(inspector, minsize=220, stretch="never")
        self.root.after_idle(self._set_initial_pane_sizes)

    def _set_initial_pane_sizes(self) -> None:
        try:
            width = self.panes.winfo_width()
            if width > 1:
                self.panes.sash_place(0, 250, 0)
                self.panes.sash_place(1, width - 320, 0)
        except tk.TclError:
            pass

    @classmethod
    def _route_native_drop(cls, paths: list[str]) -> None:
        active = cls.active_window
        if active is not None and not active.closed:
            active.add_attachments(paths)

    def _chat_reasoning_clicked(self, event: tk.Event):
        """Toggle a reasoning card when any point on one of its lines is clicked."""
        try:
            index = self.chat.index(f"@{event.x},{event.y}")
        except tk.TclError:
            return None
        return self._toggle_reasoning_at_index(index, event)

    def _chat_reasoning_motion(self, event: tk.Event) -> None:
        try:
            self.chat.configure(cursor="hand2" if self._reasoning_block_at(event) is not None else "")
        except tk.TclError:
            pass

    def _reasoning_block_at(self, event: tk.Event) -> dict[str, object] | None:
        try:
            index = self.chat.index(f"@{event.x},{event.y}")
        except tk.TclError:
            return None
        for block in reversed(self.reasoning_blocks):
            if self.chat.compare(index, ">=", block["start"]) and self.chat.compare(index, "<", block["end"]):
                return block
        return None

    def _toggle_reasoning_at_index(self, index: str, event: tk.Event | None = None):
        for block in reversed(self.reasoning_blocks):
            if self.chat.compare(index, ">=", block["start"]) and self.chat.compare(index, "<", block["end"]):
                return self.toggle_reasoning_block(block, event)
        return None

    def startup(self) -> None:
        if self.closed:
            return
        try:
            saved_mode = self.execution_settings_path.read_text(encoding="utf-8").strip()
            if saved_mode in EXECUTION_MODES:
                self.execution_mode = saved_mode
                self.permission_var.set(EXECUTION_MODES[saved_mode])
        except OSError:
            pass
        try:
            saved_effort = self.reasoning_settings_path.read_text(encoding="utf-8").strip()
            if saved_effort in REASONING_LABELS:
                self.selected_reasoning_effort = saved_effort
                self.reasoning_var.set(REASONING_LABELS[saved_effort])
        except OSError:
            pass
        try:
            saved_model = self.model_settings_path.read_text(encoding="utf-8").strip()
            if saved_model and not any(c.isspace() for c in saved_model):
                self.selected_model = saved_model
                self.model_var.set(MODEL_LABELS.get(saved_model, saved_model))
                self.model_combo.configure(values=list(MODEL_LABELS.values()) + ([saved_model] if saved_model not in MODEL_LABELS else []))
                self.header_model_label.configure(text=f"模型：{MODEL_LABELS.get(saved_model, saved_model)}")
        except OSError:
            pass
        try:
            saved_origin = normalize_api_origin(self.api_origin_settings_path.read_text(encoding="utf-8"))
            if saved_origin:
                self.api_origin = saved_origin
        except OSError:
            pass
        self.token = self.store.read()
        if not self.token:
            self.edit_token(first=True)
        else:
            self.start_server(resume_id=self.resume_thread_id)

    def edit_token(self, first: bool = False) -> None:
        if self.client.retrying:
            return
        dialog = tk.Toplevel(self.window)
        dialog.title("设置模型 API")
        dialog.transient(self.window)
        dialog.grab_set()
        dialog.resizable(False, False)
        form = ttk.Frame(dialog, padding=15)
        form.pack(fill="both", expand=True)
        ttk.Label(form, text="API 站点（用于对话和图片接口）").grid(row=0, column=0, sticky="w")
        origin_value = tk.StringVar(value=self.api_origin)
        origin_entry = ttk.Entry(form, textvariable=origin_value, width=54)
        origin_entry.grid(row=1, column=0, sticky="ew", pady=(4, 12))
        ttk.Label(form, text="API Key（只保存在 Windows 凭据保护存储中）").grid(row=2, column=0, sticky="w")
        value = tk.StringVar(value=self.token or "")
        entry = ttk.Entry(form, textvariable=value, width=54, show="•")
        entry.grid(row=3, column=0, sticky="ew", pady=(4, 0))
        ttk.Label(form, text="模型名称（填写站点支持的模型 ID）").grid(row=4, column=0, sticky="w", pady=(12, 0))
        model_value = tk.StringVar(value=self.selected_model)
        model_entry = ttk.Combobox(form, textvariable=model_value, values=[model for model, _ in MODEL_OPTIONS], width=51)
        model_entry.grid(row=5, column=0, sticky="ew", pady=(4, 12))
        origin_entry.focus_set()
        buttons = ttk.Frame(dialog, padding=(15, 0, 15, 15))
        buttons.pack(fill="x")
        def save() -> None:
            token = value.get().strip()
            if not token:
                messagebox.showwarning("API Key 为空", "请输入有效的 API Key", parent=dialog)
                return
            origin = normalize_api_origin(origin_value.get())
            if not origin:
                messagebox.showwarning("API 站点无效", "请输入类似 https://toapis.cn 的 http 或 https 地址。", parent=dialog)
                return
            model = model_value.get().strip()
            if not model or any(c.isspace() or c in chr(34) + chr(92) or ord(c) < 32 for c in model):
                messagebox.showwarning("模型名称无效", "请输入模型 ID，例如 gpt-6.1-sol，不能包含空格或换行。", parent=dialog)
                return
            if self.busy:
                messagebox.showwarning("任务正在运行", "请等待当前任务结束或停止后，再保存 API 配置。", parent=dialog)
                return
            if not self.store.save(token):
                messagebox.showerror("保存失败", "无法保存到 Windows 凭据保护存储。", parent=dialog)
                return
            try:
                self.api_origin_settings_path.write_text(origin, encoding="utf-8")
                self.model_settings_path.write_text(model, encoding="utf-8")
            except OSError as exc:
                messagebox.showerror("保存失败", f"无法保存 API 站点：{exc}", parent=dialog)
                return
            self.token = token
            self.api_origin = origin
            self.selected_model = model
            self.model_var.set(MODEL_LABELS.get(model, model))
            self.model_combo.configure(values=list(MODEL_LABELS.values()) + ([model] if model not in MODEL_LABELS else []))
            self.header_model_label.configure(text=f"模型：{MODEL_LABELS.get(model, model)}")
            dialog.destroy()
            self.start_server()
        ttk.Button(buttons, text="保存", command=save, style="Primary.TButton").pack(side="right")
        if not first:
            ttk.Button(buttons, text="取消", command=dialog.destroy).pack(side="right", padx=(0, 8))
        dialog.protocol("WM_DELETE_WINDOW", dialog.destroy if not first else self.close_window)

    def start_server(self, resume_id: str | None = None) -> None:
        if not self.token:
            return
        workspace = self.workspace or Path(app_data_dir() / GENERAL_WORKSPACE)
        workspace.mkdir(parents=True, exist_ok=True)
        self.client.start(workspace, self.token, resume_id=resume_id)

    def model_changed(self, _event: tk.Event | None = None) -> None:
        self.selected_model = MODEL_BY_LABEL.get(self.model_var.get(), self.model_var.get())
        self.header_model_label.configure(text=f"模型：{MODEL_LABELS.get(self.selected_model, self.selected_model)}")
        try:
            self.model_settings_path.write_text(self.selected_model, encoding="utf-8")
        except OSError:
            pass
        self.inline_event("已切换模型", MODEL_LABELS.get(self.selected_model, self.selected_model))

    def reasoning_changed(self, _event: tk.Event | None = None) -> None:
        self.selected_reasoning_effort = REASONING_BY_LABEL.get(self.reasoning_var.get(), DEFAULT_REASONING_EFFORT)
        try:
            self.reasoning_settings_path.write_text(self.selected_reasoning_effort, encoding="utf-8")
        except OSError:
            pass
        self.inline_event("推理程度已切换", REASONING_LABELS[self.selected_reasoning_effort] + " · 下一轮生效")

    def permission_changed(self, _event: tk.Event | None = None) -> None:
        next_mode = "full" if self.permission_var.get() == EXECUTION_MODES["full"] else "ask"
        if self.busy:
            self.permission_var.set(EXECUTION_MODES[self.execution_mode])
            return
        if next_mode == "full" and self.execution_mode != "full":
            if not messagebox.askyesno("开启完全访问？", "Agent 可直接执行命令、联网和读写当前账户可访问的文件（包括项目之外），不再逐次确认。系统管理员权限仍受 Windows 限制。", parent=self.root):
                self.permission_var.set(EXECUTION_MODES[self.execution_mode])
                return
        self.execution_mode = next_mode
        try:
            self.execution_settings_path.write_text(next_mode, encoding="utf-8")
        except OSError:
            pass
        self.inline_event("执行权限：" + EXECUTION_MODES[next_mode], "下一轮生效")

    def paste_clipboard(self, _event: tk.Event | None = None) -> str | None:
        try:
            from PIL import Image, ImageGrab

            content = ImageGrab.grabclipboard()
            if isinstance(content, Image.Image):
                directory = app_data_dir() / "Attachments"
                directory.mkdir(parents=True, exist_ok=True)
                path = directory / f"clipboard-{uuid.uuid4().hex}.png"
                content.save(path, "PNG")
                if not path.is_file() or path.stat().st_size <= 0:
                    raise RuntimeError("截图已粘贴，但保存后的 PNG 文件为空。请重新截图后再粘贴。")
                self.add_attachments([path])
            elif isinstance(content, list) and content:
                self.add_attachments(content)
            else:
                return None
            return "break"
        except Exception as exc:
            self.inline_event("无法粘贴图片", str(exc), True)
            return None

    def show_add_menu(self) -> None:
        menu = tk.Menu(self.root, tearoff=False, bg="#262626", fg="#eeeeee", activebackground="#3b3b3b", activeforeground="#ffffff")
        menu.add_command(label="添加图片", command=self.add_images)
        menu.add_command(label="添加视频", command=self.add_videos)
        menu.add_command(label="添加文件", command=self.add_files)
        menu.add_command(label="添加文件夹", command=self.add_folder)
        if self.attachments:
            menu.add_separator()
            menu.add_command(label="清空附件", command=self.clear_attachments)
        x = self.add_button.winfo_rootx()
        y = self.add_button.winfo_rooty() - menu.winfo_reqheight() - 6
        menu.tk_popup(x, max(0, y))

    def add_images(self) -> None:
        paths = filedialog.askopenfilenames(title="选择图片", filetypes=[("图片", "*.png *.jpg *.jpeg *.webp *.gif *.bmp"), ("所有文件", "*.*")])
        self.add_attachments(paths)

    def add_videos(self) -> None:
        paths = filedialog.askopenfilenames(title="选择视频", filetypes=[("视频", "*.mp4 *.mov *.avi *.mkv *.webm *.wmv"), ("所有文件", "*.*")])
        self.add_attachments(paths)

    def add_files(self) -> None:
        paths = filedialog.askopenfilenames(title="选择文件", filetypes=[("所有文件", "*.*")])
        self.add_attachments(paths)

    def add_folder(self) -> None:
        path = filedialog.askdirectory(title="选择文件夹")
        if path:
            self.add_attachments([path])

    def add_attachments(self, paths: object) -> None:
        if not isinstance(paths, (tuple, list)):
            return
        for value in paths:
            if not isinstance(value, (str, os.PathLike)) or not value:
                continue
            path = Path(value).resolve()
            if path not in self.attachments:
                self.attachments.append(path)
        self.update_attachment_label()

    def remove_attachment(self, path: Path) -> None:
        self.attachments = [item for item in self.attachments if item != path]
        self.update_attachment_label()

    def _register_attachment_drop(self) -> None:
        if DND_FILES is None:
            return
        # Register the root as well as the composer descendants. Windows may
        # report the native drop target as an intermediate ttk/container HWND;
        # registering only the Text widget leaves Explorer showing REFUSE_DROP
        # while the pointer crosses the surrounding padding and controls.
        widgets = (self.root, self.composer_shell, self.input, self.attachment_bar, self.attachment_cards)
        registered = 0
        for widget in widgets:
            register = getattr(widget, "drop_target_register", None)
            bind = getattr(widget, "dnd_bind", None)
            if not callable(register) or not callable(bind):
                continue
            try:
                register(DND_FILES)
                bind("<<DropEnter>>", self._drop_enter)
                bind("<<DropPosition>>", self._drop_position)
                bind("<<DropLeave>>", self._drop_leave)
                bind("<<Drop>>", self._drop_files)
                registered += 1
            except tk.TclError:
                # Source tests use a plain tk.Tk root without loading tkdnd.
                continue
        self.drop_enabled = registered > 0

    def _drop_enter(self, _event: object) -> str:
        self.composer_shell.configure(highlightbackground="#4b91df")
        return "copy"

    def _drop_position(self, _event: object) -> str:
        return "copy"

    def _drop_leave(self, _event: object) -> str:
        self.composer_shell.configure(highlightbackground="#383a3e")
        return "copy"

    def _drop_files(self, event: object) -> str:
        self._drop_leave(event)
        data = getattr(event, "data", "")
        try:
            paths = list(self.root.tk.splitlist(data))
        except (tk.TclError, TypeError):
            paths = []
        self.add_attachments(paths)
        self.input.focus_set()
        return "copy"

    def _resize_attachment_canvas(self, _event: object | None = None) -> None:
        self.attachment_bar.configure(scrollregion=self.attachment_bar.bbox("all") or (0, 0, 1, 1))

    def _scroll_attachment_cards(self, event: tk.Event) -> str:
        direction = -1 if event.delta > 0 else 1
        self.attachment_bar.xview_scroll(direction, "units")
        return "break"

    def update_attachment_label(self) -> None:
        for child in self.attachment_cards.winfo_children():
            child.destroy()
        self.attachment_photos.clear()
        if not self.attachments:
            self.attachment_bar.grid_remove()
            return
        self.attachment_bar.grid()
        from PIL import Image, ImageTk
        image_suffixes = {".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp"}
        for column, path in enumerate(self.attachments):
            card = tk.Frame(self.attachment_cards, width=150, height=74, bg="#161719", highlightthickness=1, highlightbackground="#35373b")
            card.grid(row=0, column=column, padx=(0, 8), sticky="nw")
            card.grid_propagate(False)
            preview = tk.Label(card, text="", bg="#161719", fg="#b8c7da", font=("Segoe UI", 15, "bold"), anchor="center")
            preview.place(x=7, y=5, width=136, height=42)
            loaded = False
            try:
                if path.suffix.lower() in image_suffixes:
                    with Image.open(path) as original:
                        thumbnail = original.copy()
                        thumbnail.thumbnail((136, 42))
                        photo = ImageTk.PhotoImage(thumbnail, master=self.root)
                    self.attachment_photos.append(photo)
                    preview.configure(image=photo)
                    loaded = True
            except (OSError, ValueError, Image.DecompressionBombError):
                pass
            if not loaded:
                marker = "文件夹" if path.is_dir() else (path.suffix[1:5].upper() or "文件")
                preview.configure(text=marker)
            name = tk.Label(card, text=path.name or str(path), bg="#161719", fg="#eeeeee", font=("Segoe UI", 9), anchor="w")
            name.place(x=8, y=51, width=116, height=17)
            name.bind("<Enter>", lambda _event, label=name, value=str(path): label.configure(text=value))
            name.bind("<Leave>", lambda _event, label=name, value=path.name or str(path): label.configure(text=value))
            remove = tk.Button(card, text="×", command=lambda value=path: self.remove_attachment(value), bg="#292b2f", fg="#d5d5d5", activebackground="#44474c", activeforeground="#ffffff", relief="flat", bd=0, font=("Segoe UI", 10), cursor="hand2")
            remove.place(x=124, y=50, width=20, height=19)
        self.attachment_cards.update_idletasks()
        self.attachment_bar.configure(scrollregion=self.attachment_bar.bbox("all"))
        self.attachment_bar.xview_moveto(0)

    def clear_attachments(self) -> None:
        self.attachments.clear()
        self.update_attachment_label()

    def choose_project(self) -> None:
        if self.client.retrying or self.deleting_history_ids:
            return
        selected = filedialog.askdirectory(title="选择 Agent 工作区")
        if not selected:
            return
        self.workspace = Path(selected).resolve()
        self.project_label.configure(text=self.workspace.name or str(self.workspace))
        self.title_label.configure(text=self.workspace.name or "项目会话")
        self.new_task(keep_workspace=True)

    def new_task(self, keep_workspace: bool = False) -> None:
        if self.busy or self.pending_direction_queue or self.client.retrying or self.deleting_history_ids:
            self.open_task_window(self.workspace if keep_workspace else None)
            return
        self.client.stop()
        if not keep_workspace:
            self.workspace = None
            self.project_label.configure(text="未选择项目")
            self.title_label.configure(text="通用会话")
        self.clear_chat()
        self.start_server()

    def clear_chat(self) -> None:
        self.client.clear_user_questions()
        self._set_retry_widget()
        self.chat.mark_unset("retry_start", "retry_slot")
        self._cancel_processing_timer()
        self.stop_marquee()
        for button in self.image_buttons:
            button.destroy()
        self.image_buttons.clear()
        self.chat.configure(state="normal")
        self.chat.delete("1.0", "end")
        self.chat.configure(state="disabled")
        self.events.delete(0, "end")
        self.command_details.clear()
        self.command_row_ids.clear()
        self.close_command_detail()
        self.reasoning_chunks = []
        self.reasoning_expanded = False
        self.reasoning_header_start = ""
        self.reasoning_detail_start = ""
        self.reasoning_detail_end = ""
        self.reasoning_finished = False
        self.reasoning_blocks = []
        self.reasoning_current_block = None
        self.activity_row = None
        self.activity_title = ""
        self.current_assistant = False
        self.busy = False
        self.permission_combo.configure(state="readonly")
        self.send_button.configure(text="发送", state="normal")
        self.send_button.grid()
        self.stop_button.configure(state="disabled")
        self.stop_button.grid_remove()
        self.clear_pending_direction()
        self.clear_attachments()

    def on_return(self, event: tk.Event) -> str:
        if event.state & 0x0001:
            return ""
        self.send_message()
        return "break"

    def send_message(self) -> None:
        if self.client.retrying or self._history_is_deleting(self.client.thread_id):
            return
        if not self.client.can_send_turn:
            self.inline_event("会话尚未准备好", "请等待 App Server 连接完成", True)
            return
        content = self.input.get("1.0", "end").strip()
        if not content and not self.attachments:
            return
        unavailable = [
            path for path in self.attachments
            if not path.exists()
            or not os.access(path, os.R_OK)
            or (path.is_file() and path.stat().st_size <= 0)
        ]
        if unavailable:
            self.inline_event("附件无法读取", "；".join(str(path) for path in unavailable) + "。请重新选择文件。", True)
            return
        display = content or "请查看附件。"
        if self.attachments:
            display += "\n\n附件：" + "、".join(path.name or str(path) for path in self.attachments)
        inputs = self.build_inputs(content)
        self.input.delete("1.0", "end")
        if self.busy or self.pending_direction_queue:
            self.queue_pending_direction(inputs, display)
            if not self.busy:
                self.apply_pending_direction()
        else:
            if self.busy:
                self.turn_completed("failed")
            self.append_chat("你", display, "user")
            self.clear_attachments()
            self.busy = True
            self.permission_combo.configure(state="disabled")
            self.send_button.grid_remove()
            self.stop_button.grid()
            self.stop_button.configure(state="normal")
            self.client.send_turn(inputs)

    def queue_pending_direction(self, inputs: list[dict[str, object]], display: str) -> None:
        self.pending_direction_queue.append({"id": uuid.uuid4().hex, "inputs": inputs, "display": display})
        self._refresh_pending_direction()
        self.clear_attachments()

    @property
    def pending_direction_inputs(self) -> list[dict[str, object]] | None:
        """Compatibility view used by the packaged self-test and older helpers."""
        return self.pending_direction_queue[0]["inputs"] if self.pending_direction_queue else None

    def _scroll_pending_queue(self, event):
        if event.delta:
            self.pending_canvas.yview_scroll(-1 if event.delta > 0 else 1, "units")
        return "break"

    def _refresh_pending_direction(self) -> None:
        for child in self.pending_rows.winfo_children():
            child.destroy()
        if not self.pending_direction_queue:
            self.pending_bar.grid_remove()
            return
        state = "本轮结束后依次发送" if self.busy else "点击发送继续队列"
        self.pending_label.configure(text=f"待发送 {len(self.pending_direction_queue)} 条 · {state}")
        self.pending_action.configure(text="调整方向" if self.busy else "发送")
        for index, item in enumerate(self.pending_direction_queue, 1):
            row = tk.Frame(self.pending_rows, bg="#171717", height=36)
            row.pack(fill="x")
            row.pack_propagate(False)
            remove = tk.Button(row, text="×", width=3, relief="flat", bd=0, bg="#171717", fg="#aaaaaa",
                               activebackground="#303030", activeforeground="white",
                               command=lambda key=item["id"]: self.remove_pending_direction(key))
            remove.pack(side="right", padx=(5, 0))
            preview = single_line(str(item["display"]))
            label = tk.Label(row, text=f"{index}. {preview[:90]}" + ("…" if len(preview) > 90 else ""),
                             width=1, anchor="w", bg="#171717", fg="#e4e4e4")
            label.pack(side="left", fill="x", expand=True)
            for widget in (row, label, remove):
                widget.bind("<MouseWheel>", self._scroll_pending_queue)
        queue_height = 36 * min(3, len(self.pending_direction_queue))
        self.pending_canvas.configure(height=queue_height)
        self.pending_scrollbar.configure(height=queue_height)
        self.pending_bar.grid()

    def remove_pending_direction(self, key: str) -> None:
        self.pending_direction_queue[:] = [item for item in self.pending_direction_queue if item["id"] != key]
        self._refresh_pending_direction()

    def clear_pending_direction(self) -> None:
        self.pending_dispatch_token = None
        self.pending_direction_queue.clear()
        self._refresh_pending_direction()

    def _schedule_pending_direction(self) -> None:
        if not self.pending_direction_queue or self.pending_dispatch_token is not None:
            return
        token = self.pending_dispatch_token = uuid.uuid4().hex
        thread_id = self.client.thread_id
        self.root.after_idle(lambda: self._dispatch_pending_direction(token, thread_id))

    def _dispatch_pending_direction(self, token: str, thread_id: str | None) -> None:
        if token != self.pending_dispatch_token:
            return
        self.pending_dispatch_token = None
        # A manual send, stop, or task switch may have happened since completion.
        if self.closed or self.busy or self.client.thread_id != thread_id or not self.client.can_send_turn:
            return
        self.apply_pending_direction()

    def apply_pending_direction(self) -> None:
        if not self.pending_direction_queue:
            return
        if self._history_is_deleting(self.client.thread_id):
            return
        if (self.busy and not self.client.can_steer_turn) or (not self.busy and not self.client.can_send_turn):
            self.inline_event("暂时无法发送", "待处理问题已保留，请等待 Agent 准备好后再发送", True)
            return
        self.pending_dispatch_token = None
        queued = self.pending_direction_queue.pop(0)
        self.append_chat("你", queued["display"], "user")
        if self.busy:
            self.client.steer_turn(queued["inputs"])
        else:
            self.busy = True
            self.permission_combo.configure(state="disabled")
            self.send_button.grid_remove()
            self.stop_button.grid()
            self.stop_button.configure(state="normal")
            self.client.send_turn(queued["inputs"])
        self._refresh_pending_direction()

    def build_inputs(self, content: str) -> list[dict[str, object]]:
        inputs: list[dict[str, object]] = [{"type": "text", "text": content or "请查看我附加的文件。"}]
        image_extensions = {".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp"}
        audio_extensions = {".mp3", ".wav", ".m4a", ".aac", ".flac", ".ogg", ".opus"}
        for path in self.attachments:
            suffix = path.suffix.lower()
            if suffix in image_extensions:
                inputs.append({"type": "localImage", "path": str(path)})
            elif suffix in audio_extensions:
                inputs.append({"type": "localAudio", "path": str(path)})
            else:
                inputs.append({"type": "mention", "name": path.name or str(path), "path": str(path)})
        if self.attachments:
            lines: list[str] = []
            for index, path in enumerate(self.attachments, 1):
                if path.is_dir():
                    kind = "文件夹"
                elif path.suffix.lower() in image_extensions:
                    kind = "图片（同时作为视觉输入发送）"
                elif path.suffix.lower() in audio_extensions:
                    kind = "音频（同时作为音频输入发送）"
                else:
                    kind = f"{path.suffix[1:].upper() or '普通'} 文件"
                try:
                    size = f"，{path.stat().st_size} 字节" if path.is_file() else ""
                except OSError:
                    size = ""
                lines.append(f"{index}. {kind}：{path.name or path}{size}\n   绝对路径：{path}")
            inputs.append({"type": "text", "text": "[筑手附件上下文]\n桌面端已确认以下附件存在且可读，并已随本轮一起提交。不要回答‘没有收到附件’。非图片文件必须先使用文件或命令工具检查下面的绝对路径，再判断能否解析其内容：\n" + "\n".join(lines)})
        return inputs

    def stop_turn(self) -> None:
        self.pending_dispatch_token = None
        if self.paused:
            self.resume_requested = True
            self.inline_event("正在继续任务", "等待会话连接恢复")
            self._resume_paused_turn()
            return
        if not self.busy:
            return
        self.stop_button.configure(state="disabled")
        self.inline_event("任务已暂停", "点击开始后自动继续当前任务")
        self.client.interrupt_turn()

    def _resume_paused_turn(self) -> None:
        if not self.paused or not self.client.can_send_turn or self._history_is_deleting(self.client.thread_id):
            return
        self.resume_requested = False
        self.paused = False
        self.busy = True
        self.stop_button.configure(text="■", state="normal")
        self.stop_button.grid()
        self.send_button.grid_remove()
        self.permission_combo.configure(state="disabled")
        # Empty input continues from saved context without adding a user message.
        self.client.send_turn([])

    def append_chat(self, role: str, content: str, tag: str) -> None:
        if tag == "user":
            self._set_retry_widget()
            self.retry_prefix = (self.events.size(), len(self.image_buttons), len(self.reasoning_blocks))
            self.chat.mark_set("retry_start", "end-1c")
            self.chat.mark_gravity("retry_start", "left")
        self.chat.configure(state="normal")
        self.chat.insert("end", f"{role}\n", tag)
        self.chat.insert("end", content + "\n")
        if tag == "user":
            self.chat.mark_set("retry_slot", "end-1c")
            self.chat.mark_gravity("retry_slot", "left")
        self.chat.insert("end", "\n")
        self.chat.configure(state="disabled")
        self.chat.see("end")

    def _set_retry_widget(self, widget=None) -> None:
        if self.retry_widget is None and widget is None:
            return
        self.chat.configure(state="normal")
        if self.retry_widget is not None:
            self.chat.delete("retry_slot")
            self.retry_widget = None
        if widget is not None:
            self.chat.window_create("retry_slot", window=widget, pady=4)
            self.retry_widget = widget
        self.retry_editor = None
        self.chat.configure(state="disabled")

    def show_retry_button(self) -> None:
        if "retry_slot" not in self.chat.mark_names():
            return
        self._set_retry_widget(ttk.Button(self.chat, text="编辑并重发", command=self.edit_latest_message)
                               if self.client.can_retry else None)

    def edit_latest_message(self) -> None:
        if not self.client.can_retry or self.pending_direction_queue or self._history_is_deleting(self.client.thread_id):
            return
        frame = ttk.Frame(self.chat, style="Panel.TFrame", padding=8)
        editor = tk.Text(frame, width=26, height=4, wrap="word", undo=True, relief="flat",
                         bg="#262626", fg="#e8e8e8", insertbackground="#e8e8e8", font=("Segoe UI", 11))
        editor.insert("1.0", text_value(self.client.retry_inputs[0].get("text")) or "")
        editor.pack(fill="both", expand=True)
        controls = ttk.Frame(frame, style="Panel.TFrame")
        controls.pack(fill="x", pady=(6, 0))
        self.retry_send = ttk.Button(controls, text="发送", style="Primary.TButton", command=self.submit_retry)
        self.retry_send.pack(side="right")
        self.retry_cancel = ttk.Button(controls, text="取消", command=self.show_retry_button)
        self.retry_cancel.pack(side="right", padx=(0, 6))
        editor.bind("<Escape>", lambda _event: self.retry_cancel.invoke())
        self._set_retry_widget(frame)
        self.retry_editor = editor
        self.chat.see("retry_slot")
        editor.focus_set()

    def submit_retry(self) -> None:
        if (self.retry_editor is None or not self.client.can_retry or self.pending_direction_queue
                or self._history_is_deleting(self.client.thread_id)):
            return
        text = self.retry_editor.get("1.0", "end-1c").strip()
        if not text:
            self.window.bell()
            return
        # Keep attachment inputs and the attachment context from the original message.
        inputs = [{"type": "text", "text": text}, *self.client.retry_inputs[1:]]
        for part in inputs[1:]:
            if part.get("type") in {"localImage", "localAudio", "mention"}:
                path = Path(text_value(part.get("path")) or "")
                if not path.is_absolute() or not path.exists() or not os.access(path, os.R_OK):
                    self.retry_failed(f"附件无法读取：{path}")
                    return
        if self.client.retry_latest():
            self.retry_submission = inputs
            self.retry_editor.configure(state="disabled")
            self.retry_send.configure(state="disabled")
            self.retry_cancel.configure(state="disabled")
            self.send_button.configure(state="disabled")
            self.server_status("正在重新提交…", "orange")

    def retry_failed(self, detail: str) -> None:
        self.retry_submission = None
        self.send_button.configure(state="normal")
        if self.retry_editor is not None:
            self.retry_editor.configure(state="normal")
            self.retry_send.configure(state="normal" if self.client.can_retry else "disabled")
            self.retry_cancel.configure(state="normal")
        self.server_status("重新提交失败", "red")
        self.inline_event("重新提交失败", detail, True)
        if self.retry_editor is not None:
            self.chat.see("retry_slot")

    def retry_committed(self) -> None:
        inputs = self.retry_submission
        self.retry_submission = None
        if inputs is None:
            return
        self._set_retry_widget()
        self.chat.configure(state="normal")
        self.chat.delete("retry_start", "end")
        self.chat.configure(state="disabled")
        event_count, image_count, reasoning_count = self.retry_prefix
        self.events.delete(event_count, "end")
        del self.image_buttons[image_count:]
        for block in self.reasoning_blocks[reasoning_count:]:
            self.chat.mark_unset(block["start"], block["end"])
            self.chat.tag_delete(block["tag"])
        del self.reasoning_blocks[reasoning_count:]
        self.command_details = {index: value for index, value in self.command_details.items() if index < event_count}
        self.command_row_ids = {key: index for key, index in self.command_row_ids.items() if index < event_count}
        self.close_command_detail()
        self.activity_row = None
        self.activity_title = ""
        self.resume_requested = False
        attachments = [Path(str(part["path"])).name for part in inputs[1:] if part.get("path")]
        display = str(inputs[0]["text"]) + ("\n\n附件：" + "、".join(attachments) if attachments else "")
        self.append_chat("你", display, "user")
        self.permission_combo.configure(state="disabled")
        self.send_button.grid_remove()
        self.stop_button.configure(state="normal")
        self.stop_button.grid()
        self.client.send_turn(inputs)

    def inline_event(self, title: str, detail: str = "", error: bool = False) -> None:
        prefix = "×" if error else "✓"
        text = f"{prefix} {title}" + (f" · {detail}" if detail else "")
        self.events.insert("end", text)
        self.events.see("end")
        self.chat.configure(state="normal")
        content = self.chat.get("1.0", "end-1c")
        if content and not content.endswith("\n"):
            self.chat.insert("end", "\n\n")
        self.chat.insert("end", text + "\n", "event")
        self.chat.configure(state="disabled")
        self.chat.see("end")
        self.current_assistant = False
        self.activity_row = None
        self.activity_title = ""

    def activity_update(self, title: str, detail: str = "") -> None:
        lines = [single_line(line) for line in detail.splitlines() if line.strip()]
        summary = lines[-1] if lines else ""
        if len(summary) > 140:
            summary = "…" + summary[-139:]
        text = f"• {title}" + (f" · {summary}" if summary else "")
        if self.activity_row is None or self.activity_title != title or self.activity_row >= self.events.size():
            self.events.insert("end", text)
            self.activity_row = self.events.size() - 1
            self.activity_title = title
        else:
            self.events.delete(self.activity_row)
            self.events.insert(self.activity_row, text)
        self.events.see("end")

    def command_update(self, item_id: str, command: str, output: str, completed: bool) -> None:
        detail = "$ " + command
        if output:
            detail += "\n\n执行输出：\n" + output
        if completed:
            detail += "\n\n命令已结束"
        preview = single_line(command)
        if len(preview) > 120:
            preview = preview[:117] + "…"
        index = self.command_row_ids.get(item_id)
        disclosure = "▾" if self.expanded_command_index == index else "›"
        summary = f"{disclosure} • 执行命令 · {preview}" + (" · 已结束" if completed else "")
        if index is None or index >= self.events.size():
            self.events.insert("end", summary)
            index = self.events.size() - 1
            self.command_row_ids[item_id] = index
        else:
            self.events.delete(index)
            self.events.insert(index, summary)
        self.command_details[index] = detail
        self.events.see("end")
        if self.expanded_command_index == index:
            self.command_detail_text.configure(state="normal")
            self.command_detail_text.delete("1.0", "end")
            self.command_detail_text.insert("1.0", detail)
            self.command_detail_text.configure(state="disabled")
        self.activity_row = None
        self.activity_title = ""

    def _set_command_detail_text(self, detail: str) -> None:
        self.command_detail_text.configure(state="normal")
        self.command_detail_text.delete("1.0", "end")
        self.command_detail_text.insert("1.0", detail)
        self.command_detail_text.configure(state="disabled")

    def _set_command_row_expanded(self, index: int | None, expanded: bool) -> None:
        if index is None or not 0 <= index < self.events.size():
            return
        current = self.events.get(index)
        for marker in ("› ", "▾ "):
            if current.startswith(marker):
                current = current[len(marker):]
                break
        self.events.delete(index)
        self.events.insert(index, ("▾ " if expanded else "› ") + current)

    def close_command_detail(self) -> None:
        self._set_command_row_expanded(self.expanded_command_index, False)
        self.expanded_command_index = None
        self.command_detail_frame.grid_remove()

    def event_clicked(self, event: tk.Event) -> None:
        index = self.events.nearest(event.y)
        detail = self.command_details.get(index)
        if detail is None:
            self.close_command_detail()
        elif self.expanded_command_index == index:
            self.close_command_detail()
        else:
            self.close_command_detail()
            self.expanded_command_index = index
            self._set_command_detail_text(detail)
            self._set_command_row_expanded(index, True)
            self.command_detail_frame.grid()

    def _events_motion(self, event: tk.Event) -> None:
        try:
            index = self.events.nearest(event.y)
            self.events.configure(cursor="hand2" if index in self.command_details else "")
        except tk.TclError:
            pass

    def inline_event_threadsafe(self, title: str, detail: str = "") -> None:
        self.root.after(0, lambda: self.inline_event(title, detail))

    def turn_started(self) -> None:
        self._start_processing_timer()
        self.busy = True
        self.paused = False
        self.stop_button.configure(text="■")
        self._refresh_pending_direction()
        self.start_marquee()
        self.current_assistant = False
        self.reasoning_chunks = []
        self.reasoning_expanded = False
        self.reasoning_header_start = ""
        self.reasoning_detail_start = ""
        self.reasoning_detail_end = ""
        self.reasoning_finished = False
        self.reasoning_current_block = None
        self.activity_row = None
        self.activity_title = ""
        self.server_status("等待模型响应…", "orange")
        self.inline_event("Agent 开始工作", "等待模型返回首个事件")
        if self.client.thread_id:
            self.running_thread_ids.add(self.client.thread_id)
            self.refresh_running_indicators()
            self.start_running_animation()
            self.root.after(500, self.client.refresh_history)

    def turn_completed(self, status: str) -> None:
        self._finish_processing_timer(getattr(self.client, "completed_turn_duration", None))
        self.client.clear_user_questions()
        was_busy = self.busy
        status = (status or "").lower()
        if status != "completed":
            self.pending_dispatch_token = None
        self.stop_marquee()
        self.agent_message_done()
        self.busy = False
        if status in {"interrupted", "cancelled"}:
            self.paused = True
        self.permission_combo.configure(state="readonly")
        self.send_button.configure(text="发送", state="normal")
        self.send_button.grid()
        if self.paused:
            self.stop_button.configure(text="▶", state="normal")
            self.stop_button.grid()
        else:
            self.stop_button.configure(state="disabled")
            self.stop_button.grid_remove()
        self._refresh_pending_direction()
        self.server_status("已中断" if status in {"interrupted", "cancelled"} else ("任务失败" if status == "failed" else "已连接"), "orange" if status in {"interrupted", "cancelled", "failed"} else "green")
        self.inline_event("本轮完成", status, status == "failed")
        if self.client.thread_id:
            self.running_thread_ids.discard(self.client.thread_id)
            self.refresh_running_indicators()
        if was_busy and status == "completed":
            self._schedule_pending_direction()

    def turn_failed(self) -> None:
        self._finish_processing_timer()
        self.pending_dispatch_token = None
        if not self.busy:
            return
        self.stop_marquee()
        self.agent_message_done()
        self.busy = False
        self.permission_combo.configure(state="readonly")
        self.send_button.configure(text="发送", state="normal")
        self.send_button.grid()
        self.stop_button.configure(state="disabled")
        self.stop_button.grid_remove()
        self._refresh_pending_direction()
        if self.client.thread_id:
            self.running_thread_ids.discard(self.client.thread_id)
            self.refresh_running_indicators()

    def steer_failed(self) -> None:
        if self.busy:
            self.stop_button.configure(state="normal")

    def _start_processing_timer(self) -> None:
        if self.processing_started_at is not None:
            return
        self.processing_started_at = time.monotonic()
        self._update_processing_timer()

    def _update_processing_timer(self) -> None:
        self.processing_timer = None
        if self.closed or self.processing_started_at is None:
            return
        self.processing_hint.configure(text=processing_time_text(time.monotonic() - self.processing_started_at))
        self.processing_timer = self.root.after(1000, self._update_processing_timer)

    def _cancel_processing_timer(self) -> None:
        if self.processing_timer is not None:
            self.root.after_cancel(self.processing_timer)
        self.processing_timer = None
        self.processing_started_at = None
        self.processing_hint.configure(text=COMPOSER_HINT)

    def _finish_processing_timer(self, duration: float | None = None) -> None:
        if self.processing_started_at is None:
            return
        elapsed = duration if duration is not None else time.monotonic() - self.processing_started_at
        self._cancel_processing_timer()
        self._append_processing_time(elapsed)

    def _append_processing_time(self, duration: float) -> None:
        follow = self.chat.yview()[1] >= 0.98
        self.chat.configure(state="normal")
        self.chat.insert("end", processing_time_text(duration) + "\n", "duration")
        self.chat.insert("end", "─" * 70 + "\n", "duration_separator")
        self.chat.configure(state="disabled")
        if follow:
            self.chat.see("end")
        self.current_assistant = False

    def interrupt_failed(self) -> None:
        self.stop_button.configure(state="normal" if self.busy else "disabled")

    def turn_steered(self) -> None:
        self.inline_event("已调整方向", "新指令已发送给当前 Agent")

    def interrupt_requested(self) -> None:
        self.inline_event("任务已暂停", "点击开始后自动继续当前任务")

    def turn_server_started(self) -> None:
        if self.busy:
            self.send_button.grid_remove()
            self.stop_button.grid()
            self.stop_button.configure(state="normal")
        self.inline_event("Agent 已开始执行")

    def agent_delta(self, delta: str) -> None:
        if self.busy:
            self.server_status("执行中", "orange")
        self.finish_reasoning()
        if not self.current_assistant:
            self.chat.configure(state="normal")
            content = self.chat.get("1.0", "end-1c")
            if content and not content.endswith("\n"):
                self.chat.insert("end", "\n\n")
            self.chat.insert("end", "Agent\n", "agent")
            self.chat.configure(state="disabled")
            self.current_assistant = True
        self.chat.configure(state="normal")
        self.chat.insert("end", delta)
        self.chat.configure(state="disabled")
        self.chat.see("end")

    def reasoning_delta(self, delta: str) -> None:
        if self.busy:
            self.server_status("执行中", "orange")
        self.chat.configure(state="normal")
        block = self.reasoning_current_block
        if block is None or bool(block["finished"]):
            block = self._new_reasoning_block()
        block["chunks"].append(delta)
        if block["expanded"]:
            self.chat.insert(block["end"], delta, "reasoning_detail")
        self.chat.configure(state="disabled")
        self.chat.see("end")

    def _new_reasoning_block(self) -> dict[str, object]:
        index = len(self.reasoning_blocks)
        block: dict[str, object] = {
            "chunks": [], "expanded": False, "finished": False,
            "start": f"reasoning_block_{index}_start",
            "end": f"reasoning_block_{index}_end",
            "tag": f"reasoning_header_{index}",
        }
        self.reasoning_blocks.append(block)
        self.reasoning_current_block = block
        self.chat.mark_set(block["start"], "end-1c")
        self.chat.mark_gravity(block["start"], "left")
        self.chat.mark_set(block["end"], "end-1c")
        self.chat.mark_gravity(block["end"], "right")
        self._render_reasoning_block(block)
        return block

    def _render_reasoning_block(self, block: dict[str, object] | None = None) -> None:
        block = block or self.reasoning_current_block
        if block is None:
            return
        start_mark = block["start"]
        end_mark = block["end"]
        start = self.chat.index(start_mark)
        end = self.chat.index(end_mark)
        summary = single_line("".join(block["chunks"]))
        if len(summary) > 96:
            summary = summary[:96] + "…"
        label = ("思考摘要：" + summary) if block["finished"] and summary else ("思考过程" if block["finished"] else "正在思考…")
        header_text = ("▾ " if block["expanded"] else "▸ ") + label + "\n"
        detail_text = "".join(block["chunks"]) + "\n" if block["expanded"] else ""
        self.chat.delete(start, end)
        self.chat.insert(start, header_text, ("reasoning", block["tag"]))
        detail_start = self.chat.index(f"{start} + {len(header_text)} chars")
        if detail_text:
            self.chat.insert(detail_start, detail_text, "reasoning_detail")
        self.chat.mark_set(end_mark, self.chat.index(f"{start} + {len(header_text) + len(detail_text)} chars"))
        self.chat.mark_gravity(end_mark, "left" if block["finished"] else "right")
        if block is self.reasoning_current_block:
            self.reasoning_header_start = start_mark
            self.reasoning_detail_start = detail_start
            self.reasoning_detail_end = end_mark
            self.reasoning_expanded = bool(block["expanded"])

    def finish_reasoning(self) -> None:
        block = self.reasoning_current_block
        if block is None or block["finished"]:
            return
        block["finished"] = True
        self.reasoning_finished = True
        self.chat.configure(state="normal")
        self._render_reasoning_block(block)
        self.chat.configure(state="disabled")

    def toggle_reasoning(self, _event: tk.Event) -> str:
        if self.reasoning_current_block is None:
            return "break"
        self.toggle_reasoning_block(self.reasoning_current_block)
        return "break"

    def toggle_reasoning_block(self, block: dict[str, object], _event: tk.Event | None = None) -> str:
        if block not in self.reasoning_blocks:
            return "break"
        block["expanded"] = not block["expanded"]
        self.chat.configure(state="normal")
        self._render_reasoning_block(block)
        self.chat.configure(state="disabled")
        return "break"

    def agent_message_done(self) -> None:
        self.finish_reasoning()
        self.chat.configure(state="normal")
        self.chat.insert("end", "\n\n")
        self.chat.configure(state="disabled")
        self.current_assistant = False
        self.reasoning_current_block = None
        self.reasoning_header_start = ""
        self.reasoning_detail_start = ""
        self.reasoning_detail_end = ""
        self.reasoning_chunks = []
        self.reasoning_expanded = False
        self.reasoning_finished = False

    def update_history(self, threads: list[object]) -> None:
        type(self).sync_history(threads)

    @staticmethod
    def _history_path(cwd: str) -> str:
        return os.path.normcase(os.path.normpath(cwd))

    def _history_workspace(self, cwd: str | None) -> Path | None:
        if not cwd or cwd == "通用会话" or self._history_path(cwd) == self.general_history_path:
            return None
        return Path(os.path.normpath(cwd))

    def _render_history(self, threads: list[dict[str, object]]) -> None:
        groups: dict[str, tuple[Path | None, list[tuple[str, str]]]] = {}
        self.history = threads
        for item in threads:
            thread_id = text_value(item.get("id"))
            if not thread_id:
                continue
            path = self._history_workspace(text_value(item.get("cwd")))
            key = self._history_path(str(path)) if path else self.general_history_path
            if key not in groups:
                groups[key] = (path, [])
            title = single_line(text_value(item.get("preview")) or "未命名会话")
            groups[key][1].append((thread_id, title))

        if list(groups.items()) != list(self.history_groups.items()):
            self.history_groups = groups
            self._layout_history_rows()
        self.fit_history_titles()

    def _layout_history_rows(self) -> None:
        ids = {thread_id for _, sessions in self.history_groups.values() for thread_id, _ in sessions}
        for key in self.history_headers.keys() - self.history_groups.keys():
            self.history_headers.pop(key)[0].destroy()
        for thread_id in self.history_buttons.keys() - ids:
            self.history_buttons.pop(thread_id).destroy()

        row = 0
        for key, (_, sessions) in self.history_groups.items():
            if key not in self.history_headers:
                header = tk.Frame(self.history_rows, bg="#232323")
                header.grid_columnconfigure(0, weight=1)
                label = tk.Label(header, fg="#e4e4e4", bg="#232323", anchor="w", padx=8,
                                 font=self.history_group_font)
                label.grid(row=0, column=0, sticky="ew")
                menu = self._history_button(header, "⋯")
                menu.configure(command=lambda key=key, menu=menu: self._show_history_group_menu(key, menu))
                menu.grid(row=0, column=1)
                new = self._history_button(header, "＋", command=lambda key=key: self.new_history_task(key))
                new.grid(row=0, column=2)
                for widget in (header, label, menu, new):
                    widget.bind("<MouseWheel>", self._scroll_history)
                    widget.bind("<Button-3>", lambda event, key=key: self._show_history_group_menu(key, event.widget))
                self.history_headers[key] = header, label, menu, new
            self.history_headers[key][0].grid(row=row, column=0, sticky="ew", pady=(6, 3))
            row += 1
            for thread_id, _ in sessions:
                if thread_id not in self.history_buttons:
                    button = self._history_button(self.history_rows, "", command=lambda thread_id=thread_id: self.history_clicked(thread_id))
                    button.configure(anchor="w", padx=9, pady=5)
                    button.bind("<MouseWheel>", self._scroll_history)
                    button.bind("<Button-3>", lambda event, thread_id=thread_id: self.history_context(event, thread_id))
                    self.history_buttons[thread_id] = button
                self.history_buttons[thread_id].grid(row=row, column=0, sticky="ew", padx=(12, 2), pady=(0, 2))
                row += 1

    def _history_button(self, parent, text: str, command=None) -> tk.Button:
        return tk.Button(parent, text=text, command=command, relief="flat", borderwidth=0,
                         highlightthickness=0, cursor="hand2", bg="#242424", fg="#d6d6d6",
                         activebackground="#414141", activeforeground="#ffffff",
                         font=self.history_font, padx=6, pady=5)

    def _scroll_history(self, event: tk.Event) -> str:
        if event.delta:
            steps = max(1, abs(event.delta) // 120)
            self.history_list.yview_scroll((-3 if event.delta > 0 else 3) * steps, "units")
        return "break"

    @staticmethod
    def _fit_sidebar_title(title: str, width: int, font: tkfont.Font) -> str:
        if font.measure(title) <= width:
            return title
        low, high = 0, len(title)
        while low < high:
            middle = (low + high + 1) // 2
            if font.measure(title[:middle] + "…") <= width:
                low = middle
            else:
                high = middle - 1
        return title[:low] + "…"

    def fit_history_titles(self, _event=None) -> None:
        width = self.history_list.winfo_width()
        self.history_list.itemconfigure(self.history_rows_id, width=width)
        active_path = self._history_path(str(self.workspace)) if self.workspace else self.general_history_path
        for key, (path, _) in self.history_groups.items():
            header, label, menu, new = self.history_headers[key]
            title = single_line((path.name or str(path)) if path else "通用会话")
            available = max(20, width - menu.winfo_reqwidth() - new.winfo_reqwidth() - 18)
            label.configure(text=self._fit_sidebar_title(title, available, self.history_group_font))
            color = "#3b3b3b" if key == active_path else "#232323"
            for widget in (header, label, menu, new):
                widget.configure(background=color)
        self.refresh_running_titles()

    def history_clicked(self, selected_thread: str) -> None:
        if self._history_is_deleting(selected_thread):
            return
        existing_window = next(
            (window for window in self._live_windows() if window is not self and window.client.thread_id == selected_thread),
            None,
        )
        if existing_window is not None:
            self._activate_window(existing_window)
            return
        if selected_thread == self.client.thread_id:
            return
        if (self.busy or self.pending_direction_queue or selected_thread in self.running_thread_ids
                or self.client.retrying or self.deleting_history_ids):
            self.open_task_window(resume_thread_id=selected_thread)
            return
        self.client.resume(selected_thread)
        self.inline_event("正在恢复历史会话")

    def new_history_task(self, key: str) -> None:
        group = self.history_groups.get(key)
        if group is not None:
            self.open_task_window(workspace=group[0])

    def _show_history_group_menu(self, key: str, anchor: tk.Widget) -> None:
        group = self.history_groups.get(key)
        if group is None:
            return
        path = group[0]
        menu = tk.Menu(self.root, tearoff=False)
        if path:
            menu.add_command(label=str(path), state="disabled")
        menu.add_command(label="新建此文件夹的会话" if path else "新建通用会话",
                         command=lambda: self.new_history_task(key))
        menu.add_separator()
        menu.add_command(label="删除此组的全部历史会话", command=lambda: self.delete_history_group(key))
        self._popup_history_menu(menu, anchor.winfo_rootx(), anchor.winfo_rooty() + anchor.winfo_height())

    def history_context(self, event: tk.Event, thread_id: str) -> None:
        menu = tk.Menu(self.root, tearoff=False)
        menu.add_command(label="删除历史会话", command=lambda: self.confirm_history_delete([thread_id]))
        self._popup_history_menu(menu, event.x_root, event.y_root)

    def _popup_history_menu(self, menu: tk.Menu, x: int, y: int) -> None:
        if self.history_menu is not None:
            self.history_menu.destroy()
        self.history_menu = menu
        try:
            menu.tk_popup(x, y)
        finally:
            menu.grab_release()

    @classmethod
    def _history_is_deleting(cls, thread_id: str | None) -> bool:
        return any(thread_id in window.deleting_history_ids for window in cls.instances)

    def delete_history_group(self, key: str) -> None:
        group = self.history_groups.get(key)
        if group is not None:
            path, sessions = group
            name = str(path) if path else "通用会话"
            self.confirm_history_delete([thread_id for thread_id, _ in sessions], name)

    def confirm_history_delete(self, thread_ids: list[str], group_name: str | None = None) -> None:
        if not thread_ids or not self.client.can_send_turn:
            return
        if self.busy or self.pending_direction_queue:
            self.inline_event("当前任务仍在运行", "请等待本轮完成再删除历史。", True)
            return
        if any(window.deleting_history_ids for window in self._live_windows()):
            return
        targets = set(thread_ids)
        if self._has_active_history(targets):
            self.inline_event("会话仍在使用", "请等待会话完成再删除历史。", True)
            return
        if group_name is None:
            question, detail = "删除历史会话？", "删除后无法在此应用中恢复这段会话记录。"
        else:
            question = "删除此组的全部历史会话？"
            detail = f"{group_name}\n\n将永久删除 {len(thread_ids)} 段会话。项目文件会保留。"
        if not messagebox.askyesno(question, detail, parent=self.root):
            return
        if (self.busy or self.pending_direction_queue or self._has_active_history(targets) or not self.client.can_send_turn
                or any(window.deleting_history_ids for window in self._live_windows())):
            return
        self.deleting_history_ids = targets
        self.client.delete_history(thread_ids)
        self.inline_event("正在删除历史会话")

    def _has_active_history(self, targets: set[str]) -> bool:
        return not self.running_thread_ids.isdisjoint(targets) or any(
            window.client.thread_id in targets and (window.busy or window.client.retrying or window.pending_direction_queue)
            for window in self._live_windows()
        )

    def resume_thread(self, thread: dict[str, object]) -> None:
        self.clear_chat()
        cwd = text_value(thread.get("cwd"))
        self.workspace = self._history_workspace(cwd)
        if self.workspace:
            self.project_label.configure(text=self.workspace.name)
            self.title_label.configure(text=single_line(text_value(thread.get("preview")) or self.workspace.name))
        else:
            self.workspace = None
            self.project_label.configure(text="未选择项目")
            self.title_label.configure(text="通用会话")
        turns = thread.get("turns")
        if isinstance(turns, list):
            for turn in turns:
                if not isinstance(turn, dict):
                    continue
                items = turn.get("items")
                if not isinstance(items, list):
                    continue
                for item in items:
                    if not isinstance(item, dict):
                        continue
                    kind = text_value(item.get("type"))
                    if kind == "userMessage":
                        content = item.get("content")
                        value = next((text_value(part.get("text")) or "" for part in content if isinstance(part, dict) and text_value(part.get("text"))), "") if isinstance(content, list) else ""
                        if value:
                            self.append_chat("你", value, "user")
                    elif kind == "agentMessage" and text_value(item.get("text")):
                        self.append_chat("Agent", text_value(item.get("text")) or "", "agent")
                    elif kind == "dynamicToolCall" and item.get("tool") == "generate_image":
                        for part in item.get("contentItems") or []:
                            if not isinstance(part, dict):
                                continue
                            value = text_value(part.get("imageUrl")) if part.get("type") == "inputImage" else None
                            text = text_value(part.get("text")) or ""
                            marker = "图片已成功生成并保存到："
                            if not value and marker in text:
                                value = text.split(marker, 1)[1].strip()
                            path = local_image_path(value or "", Path(cwd or self.client.workspace))
                            if path:
                                self.image_ready(path)
                    elif kind == "imageView":
                        path = local_image_path(text_value(item.get("path")) or "", Path(cwd or self.client.workspace))
                        if path:
                            self.image_ready(path)
                duration = processing_duration(turn)
                if duration is not None:
                    self._append_processing_time(duration)
        self.inline_event("历史会话已恢复", text_value(thread.get("preview")) or "")
        self.busy = False
        self.send_button.configure(state="normal")
        if self.resume_requested:
            self.root.after_idle(self._resume_paused_turn)

        self.fit_history_titles()

    def history_deleted(self, results: dict[str, str | None]) -> None:
        self.deleting_history_ids.clear()
        deleted = {thread_id for thread_id, error in results.items() if error is None}
        errors = [error for error in results.values() if error]
        cls = type(self)
        cls.forget_history(deleted)
        for window in tuple(type(self)._live_windows()):
            if window.client.thread_id not in deleted and window.resume_thread_id not in deleted:
                continue
            window.resume_thread_id = None
            window.busy = False
            window.pending_direction_queue.clear()
            window.pending_dispatch_token = None
            window.new_task()
        cls.running_thread_ids.difference_update(deleted)
        cls.refresh_running_indicators()
        if errors:
            self.inline_event("部分会话删除失败" if deleted else "历史会话删除失败",
                              f"已删除 {len(deleted)} 段，失败 {len(errors)} 段。{errors[0]}", True)
        elif deleted:
            self.inline_event("历史会话已删除", f"已删除 {len(deleted)} 段")

    def image_ready(self, path: Path) -> None:
        path = archived_image_path(path)
        if not path.is_file():
            self.append_chat("图片", "图片文件已失效，无法恢复原图：" + path.name, "agent")
            return
        self.inline_event("查看图片", path.name)
        self.chat.configure(state="normal")
        button = tk.Button(self.chat, text="查看图片", bg="#333333", fg="#dddddd",
                           activebackground="#444444", activeforeground="#ffffff", relief="flat",
                           padx=12, pady=4, command=lambda: self.show_image(path))
        self.image_buttons.append(button)
        self.chat.window_create("end", window=button, padx=14, pady=4)
        self.chat.insert("end", "\n")
        self.chat.configure(state="disabled")
        self.chat.see("end")

    def show_image(self, path: Path) -> None:
        if self.image_preview and self.image_preview.window.winfo_exists():
            self.image_preview.close()
        self.image_preview = ImagePreview(self.window, path)

    def server_status(self, text: str, color: str) -> None:
        self.status.configure(text=f"● {text}", foreground="#3fb950" if color == "green" else "#e3a72f")

    def start_marquee(self) -> None:
        if self.marquee_active:
            return
        self.marquee_active = True
        self.marquee_started_at = time.monotonic()
        for item in self.marquee_items:
            self.marquee.itemconfigure(item, state="normal")
        self._animate_marquee()

    def stop_marquee(self) -> None:
        self.marquee_active = False
        if self.marquee_timer is not None:
            try:
                self.root.after_cancel(self.marquee_timer)
            except tk.TclError:
                pass
            self.marquee_timer = None
        try:
            for item in self.marquee_items:
                self.marquee.itemconfigure(item, state="hidden")
        except tk.TclError:
            pass

    def _animate_marquee(self) -> None:
        if not self.marquee_active:
            self.marquee_timer = None
            return
        try:
            width = max(1, self.marquee.winfo_width())
            highlight_width = max(72.0, width * 0.22)
            phase = ((time.monotonic() - self.marquee_started_at) % 1.35) / 1.35
            eased = 0.5 - 0.5 * math.cos(math.pi * phase)
            left = -highlight_width + (width + highlight_width) * eased
            segment_width = highlight_width / len(self.marquee_items)
            for index, item in enumerate(self.marquee_items):
                x1 = left + index * segment_width
                self.marquee.coords(item, x1, 0, x1 + segment_width + 1, 3)
            self.marquee_timer = self.root.after(16, self._animate_marquee)
        except tk.TclError:
            self.marquee_active = False
            self.marquee_timer = None

    def server_error(self, title: str, detail: str) -> None:
        self.server_status("错误", "orange")
        self.inline_event(title, detail, True)
        messagebox.showerror(title, detail, parent=self.root)

    def close_user_questions(self) -> None:
        for card in self.question_cards.values():
            try:
                card.finish()
            except tk.TclError:
                pass
        self.question_cards.clear()
        self.pending_questions_button.grid_remove()

    def update_pending_questions(self) -> None:
        count = len(self.question_cards)
        if count:
            self.pending_questions_button.configure(text=f"待回答 ({count})")
            self.pending_questions_button.grid()
            self.server_status("等待你的回答", "orange")
        else:
            self.pending_questions_button.grid_remove()
            if self.busy:
                self.server_status("执行中", "orange")

    def reveal_pending_question(self) -> None:
        card = next(iter(self.question_cards.values()), None)
        if card is not None:
            self.chat.see(str(card))

    def show_user_questions(self, request_id, params) -> None:
        questions = valid_user_questions(params)
        if questions is None:
            return
        key = str(request_id)
        if key in self.question_cards:
            return
        first_pending = not self.question_cards
        self.agent_message_done()
        def submit(answers, summary):
            if key not in self.question_cards or not self.client.answer_user_questions(request_id, answers):
                return False
            self.question_cards.pop(key)
            self.inline_event("你的回答", summary)
            self.update_pending_questions()
            self.reveal_pending_question()
            return True
        card = UserQuestionCard(self.chat, questions, submit)
        self.question_cards[key] = card
        self.chat.configure(state="normal")
        self.chat.insert("end", "\n")
        self.chat.window_create("end", window=card, padx=14, pady=8)
        self.chat.insert("end", "\n")
        self.chat.configure(state="disabled")
        self.update_pending_questions()
        if first_pending:
            self.reveal_pending_question()

    def server_request(self, request_id: object, method: str, params: dict[str, object]) -> None:
        if method == "local/userQuestions":
            self.show_user_questions(request_id, params)
            return
        if method == "local/userQuestionsResolved":
            card = self.question_cards.pop(str(request_id), None)
            if card is not None:
                card.finish()
                self.update_pending_questions()
                self.reveal_pending_question()
            return
        if method in {"item/commandExecution/requestApproval", "item/fileChange/requestApproval", "execCommandApproval", "applyPatchApproval"}:
            command = text_value(params.get("command")) or text_value(params.get("reason")) or "Agent 请求执行一项操作"
            if self.execution_mode == "full":
                self.client.response(request_id, {"decision": "approved"})
                self.inline_event("完全访问：执行操作", command)
                return
            allowed = messagebox.askyesno("允许 Agent 操作？", command, parent=self.root)
            decision = "approved" if allowed else "abort"
            self.client.response(request_id, {"decision": decision})
            self.inline_event("已批准操作" if allowed else "已拒绝操作", command, not allowed)
        elif method == "item/permissions/requestApproval":
            if self.execution_mode == "full":
                self.client.response(request_id, {"permissions": params.get("permissions") or {}, "scope": "turn"})
                return
            allowed = messagebox.askyesno("Agent 请求额外权限", text_value(params.get("reason")) or "允许访问工作区外资源或网络？", parent=self.root)
            self.client.response(request_id, {"permissions": params.get("permissions") if allowed else {}, "scope": "turn"})
        else:
            self.client.response(request_id, {"decision": "cancel"})


def main() -> None:
    root = TkinterDnD.Tk() if TkinterDnD is not None else tk.Tk()
    CodexGLMWindow(root)
    root.mainloop()


if __name__ == "__main__":
    main()
