#!/usr/bin/env python3
"""Codex GLM Windows desktop client.

The executable is a small native Tk UI around the official Codex App Server.
The app-server binary is bundled by build-windows.ps1, so users do not need a
separate Codex CLI installation.
"""

from __future__ import annotations

import base64
from functools import lru_cache
from collections import deque
from itertools import chain, groupby
import hashlib
import shutil
import ctypes
import ctypes.wintypes as wintypes
import json
import math
import os
import queue
import re
import shlex
import zipfile
import webbrowser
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
from urllib.parse import quote, urlsplit

try:
    from tkinterdnd2 import DND_FILES, TkinterDnD
except ImportError:
    DND_FILES = None
    TkinterDnD = None


MESSAGE_LINK = re.compile(
    r"\[([^\]\n]+)\]\((?:<([^>\n]+)>|((?:[^()\n]|\([^()\n]*\))+))\)"
    r"|`((?:[A-Za-z]:[\\/]|/|~/)[^`\n]+)`"
    r"|(?:https?://|file:///)[^\s<>`\[\]，。]+"
    r"|(?<![\w:/])(?:[A-Za-z]:[\\/]|/|~/)[^\s<>()`\[\]，。]+", re.I)


def message_link_target(raw, workspace):
    if re.match(r"^[a-z][\w+.-]*:", raw, re.I) and not re.match(r"^[A-Za-z]:[\\/]", raw):
        try:
            url = urlsplit(raw)
            if url.scheme in ("http", "https") and url.hostname:
                return raw
            if url.scheme != "file" or url.netloc.lower() not in ("", "localhost"):
                return None
            raw = urllib.request.url2pathname(url.path)
        except (ValueError, OSError):
            return None
    if raw.startswith(("//", "\\\\")):
        return None
    return str((workspace / Path(raw).expanduser()).absolute())


def open_message_link(target, browser=False):
    if target.lower().startswith(("https://", "http://")):
        webbrowser.open(target)
        return
    path = Path(target)
    if not path.exists():
        raise FileNotFoundError(f"找不到文件或目录：{path}")
    if browser and sys.platform == "win32":
        # Ask the HTTPS association for the browser executable. File associations
        # can launch an executable or its editor instead of the browser.
        size = wintypes.DWORD(32768)
        executable = ctypes.create_unicode_buffer(size.value)
        if ctypes.windll.shlwapi.AssocQueryStringW(0x1000, 2, "https", "open", executable, ctypes.byref(size)) != 0:
            raise OSError("无法获取默认浏览器")
        subprocess.Popen([executable.value, path.as_uri()])
    elif browser:
        webbrowser.open(path.as_uri())
    elif sys.platform == "win32":
        if path.is_dir():
            os.startfile(path)
        else:
            subprocess.Popen(["explorer.exe", "/select,", str(path)])
    else:
        subprocess.Popen(["xdg-open", str(path if path.is_dir() else path.parent)])


def markdown_table_cells(line: str) -> list[str]:
    """Split one Markdown table row into cells, honouring backslash-escaped pipes."""
    cells: list[str] = []
    current = ""
    escaped = False
    for character in line:
        if escaped:
            current += character
            escaped = False
            continue
        if character == "\\":
            escaped = True
            continue
        if character == "|":
            cells.append(current.strip())
            current = ""
            continue
        current += character
    if escaped:
        current += "\\"
    cells.append(current.strip())
    if len(cells) > 1:
        cells.pop(0)
    if len(cells) > 1 and not cells[-1]:
        cells.pop()
    return cells


def _is_markdown_table_row(line: str) -> bool:
    return "|" in line and bool(markdown_table_cells(line))


def _markdown_separator_cells(line: str) -> list[str] | None:
    cells = markdown_table_cells(line)
    if not cells:
        return None
    for cell in cells:
        if not cell or not all(character in "-:" for character in cell):
            return None
    return cells


def parse_markdown_tables(text: str) -> list[dict]:
    """Parse pipe-style Markdown tables; each needs a separator and one body row."""
    tables: list[dict] = []
    lines = text.split("\n")
    position = 0
    while position + 1 < len(lines):
        if not _is_markdown_table_row(lines[position]):
            position += 1
            continue
        separator = _markdown_separator_cells(lines[position + 1])
        if separator is None:
            position += 1
            continue
        header = markdown_table_cells(lines[position])
        if len(header) > len(separator):
            header = header[: len(separator)]
        header += [""] * (len(separator) - len(header))
        rows: list[list[str]] = []
        end = position + 2
        while end < len(lines):
            stripped = lines[end].strip()
            if not stripped or not _is_markdown_table_row(lines[end]) or _markdown_separator_cells(lines[end]) is not None:
                break
            cells = markdown_table_cells(lines[end])
            if len(cells) > len(header):
                cells = cells[: len(header)]
            cells += [""] * (len(header) - len(cells))
            rows.append(cells)
            end += 1
        if not rows:
            position += 1
            continue
        if any(cell for row in rows for cell in row) or any(header):
            tables.append({"start": position, "end": end, "header": header, "rows": rows})
        position = end
    return tables

def strip_table_code_fences(text: str) -> str:
    """Drop ``` fences that only wrap a Markdown table so the table renders."""
    lines = text.split("\n")
    result: list[str] = []
    index = 0
    while index < len(lines):
        if lines[index].strip().startswith("```"):
            close = index + 1
            while close < len(lines) and not lines[close].strip().startswith("```"):
                close += 1
            inner_end = close if close < len(lines) else len(lines)
            inner = lines[index + 1:inner_end]
            if parse_markdown_tables("\n".join(inner)):
                result.extend(inner)
                index = close + 1 if close < len(lines) else inner_end
                continue
        result.append(lines[index])
        index += 1
    return "\n".join(result)


def copy_image_to_clipboard(image) -> bool:
    """Put an image on the Windows clipboard as CF_DIB so any target can paste it."""
    from PIL import ImageGrab

    try:
        return bool(ImageGrab.copyclipboard(image))
    except Exception:
        return False


def copy_image_file_to_clipboard(path: Path) -> bool:
    from PIL import Image

    try:
        with Image.open(path) as original:
            return copy_image_to_clipboard(original.convert("RGB"))
    except (OSError, ValueError, Exception):
        return False


def reveal_in_file_manager(path: Path) -> None:
    if sys.platform == "win32":
        if path.is_dir():
            os.startfile(path)
        else:
            subprocess.Popen(["explorer.exe", "/select,", str(path)])
    else:
        subprocess.Popen(["xdg-open", str(path if path.is_dir() else path.parent)])


DEFAULT_MODEL = "glm-5.3-flash"
APP_VERSION = "0.8.4"
APP_BUILD = 82
DEFAULT_MODEL_CONTEXT_WINDOW = 128_000
DEFAULT_MODEL_AUTO_COMPACT_TOKEN_LIMIT = 112_000
MAX_MODEL_CONTEXT_WINDOW = 2_000_000
AGENT_WATCHDOG_MS = 300_000
UI_POLL_MS = 16
UI_BATCH_LIMIT = 300
UI_DRAIN_BUDGET_SECONDS = 0.008
UI_BACKLOG_DELAY_MS = 4
STREAM_METHODS = {
    "item/agentMessage/delta",
    "item/reasoning/summaryTextDelta",
    "item/reasoning/textDelta",
    "item/commandExecution/outputDelta",
    "command/exec/outputDelta",
    "process/outputDelta",
}
MODEL_OPTIONS = [
    ("glm-5.3-flash", "GLM 5.3 Flash"),
    ("gpt-5.6-sol", "GPT 5.6 Sol"),
    ("gpt-6-astra", "GPT 6 Astra"),
    ("gpt-6.1-sol", "GPT 6.1 Sol"),
]
MODEL_LABELS = {model: label for model, label in MODEL_OPTIONS}
MODEL_BY_LABEL = {label: model for model, label in MODEL_OPTIONS}
MODEL_DESCRIPTIONS = {
    "glm-5.3-flash": "响应迅速，适合日常任务",
    "gpt-5.6-sol": "适合复杂推理与编码",
    "gpt-6-astra": "适合深入分析与复杂工作",
    "gpt-6.1-sol": "综合能力强，适合高难度任务",
}
REASONING_OPTIONS = [("low", "低"), ("medium", "中"), ("high", "高"), ("xhigh", "极高")]
REASONING_LABELS = {value: label for value, label in REASONING_OPTIONS}
REASONING_BY_LABEL = {label: value for value, label in REASONING_OPTIONS}
DEFAULT_REASONING_EFFORT = "medium"
COMPOSER_HINT = "Enter 发送 · Shift + Enter 换行"
DEFAULT_API_ORIGIN = "https://toapis.cn"
BUILTIN_IMAGE_API_KEY = "sk-9AxR3xDyKLrYg59oR9v7JmszdOOW30kg2tB2z4Uusy1vAyGC"
GENERAL_WORKSPACE = "GeneralWorkspace"
EXECUTION_MODES = {"ask": "按需确认", "full": "完全访问"}
IS_LINUX = sys.platform.startswith("linux")
PANEL_BG = "#141c31" if sys.platform == "win32" else "#171717"
CHAT_BG = "#101527" if sys.platform == "win32" else "#111111"
COMPOSER_BG = "#151f30" if sys.platform == "win32" else "#202124"
DETAIL_BG = "#122238" if sys.platform == "win32" else "#202020"
MENU_BG = "#182338" if sys.platform == "win32" else "#222427"
GROUP_BG = "#1a2540" if sys.platform == "win32" else "#232323"
ROW_BG = "#192339" if sys.platform == "win32" else "#242424"
FIELD_BG = "#26334a" if sys.platform == "win32" else "#292b2f"
BUTTON_BG = "#26354b" if sys.platform == "win32" else "#2b2d30"
EDITOR_BG = "#162138" if sys.platform == "win32" else "#f7f7f7"
PLATFORM_NAME = "Linux" if IS_LINUX else "Windows"
UI_FONT = "Noto Sans CJK SC" if IS_LINUX else "Segoe UI"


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
    directory = app_data_dir() / "ImageHistory"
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


@lru_cache(maxsize=1)
def desktop_texture():
    from PIL import Image

    with Image.open(Path(__file__).with_name("conversation-background.jpg")) as image:
        return image.copy()


def theme_region(widget, host):
    from PIL import Image

    texture = desktop_texture()
    width, height = widget.winfo_width(), widget.winfo_height()
    x = widget.winfo_rootx() - host.winfo_rootx()
    y = widget.winfo_rooty() - host.winfo_rooty()
    sx = texture.width / max(1, host.winfo_width())
    sy = texture.height / max(1, host.winfo_height())
    return texture.transform((width, height), Image.Transform.EXTENT,
                             (x * sx, y * sy, (x + width) * sx, (y + height) * sy),
                             Image.Resampling.BILINEAR)


def theme_background(host, *surfaces):
    if sys.platform != "win32":
        return
    from PIL import ImageTk

    layers = []
    for widget in surfaces:
        if isinstance(widget, tk.Canvas):
            item = widget.create_image(0, 0, anchor="nw", tags="desktop_texture")
            widget.tag_lower(item)
            layers.append((widget, item))
        else:
            layer = tk.Label(widget, bd=0, highlightthickness=0, bg=CHAT_BG)
            layer.place(x=0, y=0, relwidth=1, relheight=1, bordermode="outside")
            layer.lower()
            layers.append((layer, None))

    pending = None
    geometry = {}

    def paint():
        nonlocal pending
        pending = None
        for layer, item in layers:
            if not layer.winfo_exists() or not layer.winfo_ismapped():
                continue
            bounds = (layer.winfo_rootx() - host.winfo_rootx(), layer.winfo_rooty() - host.winfo_rooty(),
                      layer.winfo_width(), layer.winfo_height(), host.winfo_width(), host.winfo_height())
            if geometry.get(layer) == bounds:
                continue
            geometry[layer] = bounds
            layer.theme_photo = ImageTk.PhotoImage(theme_region(layer, host), master=layer)
            if item is None:
                layer.configure(image=layer.theme_photo)
            else:
                layer.itemconfigure(item, image=layer.theme_photo)

    def schedule(_event):
        nonlocal pending
        if pending is None:
            pending = host.after(32, paint)

    for widget in (host, *surfaces):
        widget.bind("<Configure>", schedule, add="+")
        widget.bind("<Map>", schedule, add="+")
    host.bind("<Destroy>", lambda event: host.after_cancel(pending)
              if event.widget == host and pending is not None else None, add="+")


class MarkdownTableFrame(tk.Frame):
    """A pipe-style Markdown table rendered as a bordered grid of labels."""

    BORDER = "#3d4a63"
    HEADER_BG = "#1d2a44"
    HEADER_FG = "#cfe0f7"
    BODY_FG = "#e4e4e4"

    def __init__(self, master, table: dict, max_width: int = 640) -> None:
        super().__init__(master, bg=DETAIL_BG, bd=0, highlightthickness=1,
                         highlightbackground=self.BORDER, highlightcolor=self.BORDER)
        self.table = table
        self.max_width = max_width
        body_font = (UI_FONT, 11)
        header_font = (UI_FONT, 11, "bold")
        columns = len(table.get("header") or [])
        for row in table.get("rows", []):
            columns = max(columns, len(row))
        columns = max(columns, 1)
        cell_width = max(60, (max_width - 24) // columns)
        self.grid_columnconfigure(tuple(range(columns)), weight=1, uniform="mdtable")
        row_index = 0
        if table.get("header"):
            for column, cell in enumerate(table["header"]):
                tk.Label(self, text=cell, bg=self.HEADER_BG, fg=self.HEADER_FG, font=header_font,
                         anchor="w", justify="left", padx=10, pady=6,
                         wraplength=cell_width).grid(row=row_index, column=column, sticky="nsew",
                                                     padx=(0 if column == 0 else 1, 0),
                                                     pady=(0 if row_index == 0 else 1, 0))
            row_index += 1
        for index, cells in enumerate(table.get("rows", [])):
            background = DETAIL_BG if index % 2 == 0 else "#182338"
            for column, cell in enumerate(cells):
                tk.Label(self, text=cell, bg=background, fg=self.BODY_FG, font=body_font,
                         anchor="w", justify="left", padx=10, pady=5,
                         wraplength=cell_width).grid(row=row_index, column=column, sticky="nsew",
                                                     padx=(0 if column == 0 else 1, 0),
                                                     pady=(0 if row_index == 0 else 1, 0))
            row_index += 1


class ImagePreview:
    """One local image, fitted inside a full-screen window without API calls."""
    def __init__(self, parent: tk.Tk, path: Path) -> None:
        from PIL import Image, ImageOps

        self.window = tk.Toplevel(parent)
        self.window.title("查看图片 — " + path.name)
        self.window.configure(bg=CHAT_BG)
        self.window.attributes("-fullscreen", True)
        self.window.bind("<Escape>", lambda _event: self.close())
        self.window.protocol("WM_DELETE_WINDOW", self.close)
        toolbar = tk.Frame(self.window, bg=CHAT_BG, padx=20, pady=15)
        toolbar.pack(fill="x")
        ttk.Button(toolbar, text="关闭（Esc）", command=self.close).pack(side="right")
        ttk.Button(toolbar, text="复制图片", command=self.copy_image).pack(side="right", padx=(0, 8))
        tk.Label(toolbar, text=path.name, bg=CHAT_BG, fg="#eeeeee", anchor="w").pack(side="left", fill="x", expand=True)
        self.label = tk.Label(self.window, bg=CHAT_BG, fg="#bbbbbb", text="正在读取图片…")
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
        if sys.platform == "win32":
            background = theme_region(self.label, self.window)
            foreground = fitted.convert("RGBA")
            background.paste(foreground, ((width - fitted.width) // 2, (height - fitted.height) // 2), foreground)
            fitted = background
        self.photo = ImageTk.PhotoImage(fitted, master=self.window)
        self.label.configure(image=self.photo, text="")

    def copy_image(self) -> None:
        if self.image is None:
            return
        copy_image_to_clipboard(self.image.convert("RGB"))

    def close(self) -> None:
        if self.resize_timer:
            self.window.after_cancel(self.resize_timer)
            self.resize_timer = None
        self.window.destroy()
        if self.image:
            self.image.close()
        self.image = self.photo = None


class ImageEditor:
    """Right sidebar canvas; all marks use oriented source-image coordinates."""
    def __init__(self, owner, path):
        from PIL import Image, ImageOps
        from tkinter import colorchooser
        self.owner, self.path = owner, path
        editor_text = "#dae5f5" if sys.platform == "win32" else "#444444"
        self.frame = tk.Frame(owner.panes, bg=EDITOR_BG)
        self.frame.grid_columnconfigure(0, weight=1)
        self.frame.grid_rowconfigure(1, weight=1)
        self.marks, self.active, self.photo, self.image = [], None, None, None
        self.brush_color = "#ed4337"
        top = tk.Frame(self.frame, bg=EDITOR_BG)
        top.grid(row=0, column=0, sticky="ew", padx=12, pady=(8, 0))
        tk.Button(top, text="×", font=(UI_FONT, 15), relief="flat", bg=EDITOR_BG, fg=editor_text,
                  command=self.close).pack(side="left")
        tk.Button(top, text="⛶", font=("Segoe UI Symbol", 14), relief="flat", bg=EDITOR_BG, fg=editor_text,
                  command=lambda: owner.preview_image(path)).pack(side="left", padx=(5, 0))
        self.tool = tk.StringVar(value="涂抹")
        controls = tk.Frame(self.frame, bg="#111a2d", highlightthickness=1,
                            highlightbackground="#506184", bd=0)
        self.controls = controls
        def choose():
            value = colorchooser.askcolor(self.brush_color, parent=owner.window)[1]
            if value:
                self.brush_color = value
                color.configure(bg=value)
        color = tk.Button(controls, bg=self.brush_color, activebackground=self.brush_color,
                          width=2, relief="flat", command=choose)
        def tool_changed():
            if self.tool.get() == "画笔":
                color.grid(row=0, column=3, padx=(2, 7))
            else:
                color.grid_remove()
        for index, title in enumerate(("框选", "涂抹", "画笔")):
            tk.Radiobutton(controls, text=title, value=title, variable=self.tool,
                           indicatoron=False, relief="flat", padx=9, pady=4,
                           bg="#111a2d", fg=editor_text, activebackground="#293956",
                           activeforeground="#ffffff", selectcolor="#30476a",
                           command=tool_changed).grid(row=0, column=index, padx=2, pady=3)
        ttk.Button(controls, text="↶", width=3, command=self.undo).grid(row=0, column=4, padx=(6, 1))
        ttk.Button(controls, text="清空", width=5, command=self.clear).grid(row=0, column=5, padx=(1, 5))
        self.canvas = tk.Canvas(self.frame, bg=EDITOR_BG, highlightthickness=0, cursor="crosshair")
        controls.place(in_=self.canvas, relx=0.5, y=10, anchor="n")
        controls.lift(self.canvas)
        self.canvas.grid(row=1, column=0, sticky="nsew", padx=12, pady=(4, 0))
        tk.Label(self.frame, text="修改描述", bg=EDITOR_BG, fg="#d8e2f2",
                 anchor="w", font=(UI_FONT, 10, "bold")).grid(row=3, column=0, sticky="ew", padx=14, pady=(12, 4))
        composer = tk.Frame(self.frame, bg=EDITOR_BG)
        composer.grid(row=4, column=0, sticky="ew", padx=12, pady=(0, 10))
        composer.grid_columnconfigure(0, weight=1)
        self.prompt = tk.Text(composer, height=1, wrap="word", font=(UI_FONT, 11), relief="solid", bd=1)
        if sys.platform == "win32":
            self.prompt.configure(bg=COMPOSER_BG, fg=editor_text, insertbackground=editor_text)
        self.prompt.grid(row=0, column=0, sticky="ew", padx=(0, 8))
        ttk.Button(composer, text="生成修改", command=self.submit).grid(row=0, column=1)
        self.status = tk.Label(self.frame, text="", bg=EDITOR_BG, fg=editor_text,
                               wraplength=360, justify="left")
        self.preview_size = None
        self.preview_base = None
        self.render_pending = None
        self.artwork = self.canvas.create_image(0, 0, anchor="nw", tags="artwork")
        self.canvas.bind("<Configure>", lambda _: self.schedule_render())
        theme_background(self.frame, self.frame, self.canvas)
        self.canvas.bind("<Button-1>", self.begin)
        self.canvas.bind("<B1-Motion>", self.drag)
        self.canvas.bind("<ButtonRelease-1>", self.end)
        self.source_digest = None
        try:
            with path.open("rb") as stream:
                digest = hashlib.sha256()
                for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                    digest.update(chunk)
                self.source_digest = digest.digest()
                stream.seek(0)
                with Image.open(stream) as source:
                    self.image = ImageOps.exif_transpose(source).convert("RGBA")
        except (OSError, ValueError, Image.DecompressionBombError):
            self.show_status("图片已移动、删除或无法读取。")
        owner.panes.forget(owner.inspector_panel)
        owner.panes.add(self.frame, minsize=380, stretch="always")
        self.frame.after_idle(lambda: owner.panes.sash_place(len(owner.panes.panes())-2, max(490, owner.panes.winfo_width()//2), 0))
        self.frame.after_idle(self.render)

    def show_status(self, message):
        self.status.configure(text=message)
        self.status.grid(row=5, column=0, sticky="ew", padx=12, pady=5)

    def point(self, event):
        x, y, w, h = self.rect
        return (max(0, min(1, (event.x-x)/w)), max(0, min(1, (event.y-y)/h)))

    def begin(self, event):
        if self.image is None or self.preview_base is None: return
        x, y, w, h = self.rect
        if not (x <= event.x <= x+w and y <= event.y <= y+h): return
        self.active = {"tool": self.tool.get(), "points": [self.point(event)], "width": (3 if self.tool.get() == "画笔" else 24) / w, "color": self.brush_color}
        self.marks.append(self.active); self.schedule_render()

    def drag(self, event):
        if self.active is None: return
        point = self.point(event)
        if point != self.active["points"][-1]:
            self.active["points"].append(point)
            self.schedule_render()

    def end(self, event):
        self.drag(event); self.active = None

    def undo(self):
        if self.marks: self.marks.pop()
        self.render()

    def clear(self):
        self.marks.clear(); self.render()

    def paint(self, image, mask=False, only_brush=False):
        from PIL import ImageDraw
        draw = ImageDraw.Draw(image)
        for mark in self.marks:
            if only_brush and mark["tool"] != "画笔": continue
            points = [(round(x*image.width), round(y*image.height)) for x, y in mark["points"]]
            color = 255 if mask else mark["color"] if mark["tool"] == "画笔" else (62, 128, 255, 90)
            width = max(1, round(mark["width"]*image.width))
            if mark["tool"] == "框选":
                a, b = points[0], points[-1]
                draw.rectangle((min(a[0],b[0]),min(a[1],b[1]),max(a[0],b[0])+1,max(a[1],b[1])+1), fill=color)
            else:
                if len(points)>1: draw.line(points, fill=color, width=width, joint="curve")
                for x, y in points:
                    r = width/2; draw.ellipse((x-r,y-r,x+r,y+r), fill=color)
        return image

    def schedule_render(self):
        if self.render_pending is None:
            self.render_pending = self.frame.after(16, self.render)

    def render(self):
        from PIL import Image, ImageTk
        if self.render_pending is not None:
            self.frame.after_cancel(self.render_pending)
            self.render_pending = None
        if self.image is None or not self.frame.winfo_exists():
            return
        size = (max(1, self.canvas.winfo_width()-20), max(1, self.canvas.winfo_height()-20))
        if self.preview_size != size:
            self.preview_base = self.image.copy()
            self.preview_base.thumbnail(size, Image.Resampling.LANCZOS)
            self.preview_size = size
        overlay = Image.new("RGBA", self.preview_base.size)
        self.paint(overlay)
        fitted = Image.alpha_composite(self.preview_base, overlay)
        photo = ImageTk.PhotoImage(fitted, master=self.frame)
        x = (self.canvas.winfo_width() - fitted.width) / 2
        y = (self.canvas.winfo_height() - fitted.height) / 2
        self.rect = (x, y, fitted.width, fitted.height)
        self.canvas.coords(self.artwork, x, y)
        self.canvas.itemconfigure(self.artwork, image=photo)
        self.photo = photo

    def export(self):
        from PIL import Image
        if self.image is None: raise RuntimeError("无法读取原图")
        ratio = self.image.width/self.image.height
        if not 1/8 <= ratio <= 8: raise RuntimeError("原图比例需在1:8到8:1之间")
        area = self.image.width*self.image.height
        scale = math.sqrt(min(2048**2,max(512**2,area))/area)
        size = (max(1,round(self.image.width*scale)),max(1,round(self.image.height*scale)))
        base = self.image.resize(size,Image.Resampling.LANCZOS)
        directory = app_data_dir()/"ImageEdits"; directory.mkdir(parents=True,exist_ok=True)
        def save(image, kind):
            path = directory/f"{uuid.uuid4().hex}-{kind}.png"; image.save(path); return str(path)
        args = {"prompt": self.prompt.get("1.0","end").strip(), "image_paths": [save(base,"base")], "quality": "1K", "size": "auto"}
        if self.marks:
            mask = self.paint(Image.new("L",size,0),mask=True)
            args["mask_path"] = save(mask,"mask")
            args["prompt"] += "。只修改遮罩区域，保留其余内容。"
        if any(mark["tool"] == "画笔" for mark in self.marks):
            self.paint(base,only_brush=True)
            args["image_paths"].append(save(base,"guide"))
            args["prompt"] += " 第二张为画笔提示，请按其颜色和形状修改第一张原图。"
        return args

    def submit(self):
        prompt = self.prompt.get("1.0", "end").strip()
        if not prompt:
            self.show_status("请先填写修改描述。")
            return
        if self.image is None:
            self.show_status("无法读取原图。")
            return
        try:
            edit = (self.source_digest, prompt, "1K", json.dumps(self.marks, sort_keys=True))
            message = self.owner.image_edit_status(edit)
            self.show_status(message or self.owner.submit_image_edit(self.export(), edit))
        except (OSError, ValueError, RuntimeError) as exc: self.show_status(str(exc))

    def close(self):
        if self.render_pending is not None:
            self.frame.after_cancel(self.render_pending)
            self.render_pending = None
        owner = self.owner
        owner.panes.forget(self.frame)
        owner.panes.add(owner.inspector_panel,minsize=220,stretch="never")
        self.frame.destroy()
        if self.image: self.image.close()
        self.image = self.photo = None
        owner.image_editor = None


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
    if IS_LINUX:
        root = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local/share")) / "zhushou"
    else:
        root = Path(os.environ.get("APPDATA", Path.home() / "AppData/Roaming")) / "CodexGLM"
    root.mkdir(parents=True, exist_ok=True, mode=0o700)
    if IS_LINUX:
        root.chmod(0o700)
    return root


def load_context_window_settings(directory: Path, model: str) -> tuple[int, int]:
    """Read per-user context settings and ensure they fit the selected model."""
    path = directory / "context-settings.json"
    defaults = {
        "model_context_window": DEFAULT_MODEL_CONTEXT_WINDOW,
        "model_auto_compact_token_limit": DEFAULT_MODEL_AUTO_COMPACT_TOKEN_LIMIT,
        "model_context_limits": {},
    }
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        temporary = path.with_suffix(".json.tmp")
        temporary.write_text(json.dumps(defaults, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        temporary.replace(path)
    try:
        settings = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise ValueError(f"无法读取 {path}：{exc}") from exc
    if not isinstance(settings, dict):
        raise ValueError(f"{path} 必须是 JSON 对象。")
    window = settings.get("model_context_window")
    compact = settings.get("model_auto_compact_token_limit")
    if isinstance(window, bool) or not isinstance(window, int) or not 1_024 <= window <= MAX_MODEL_CONTEXT_WINDOW:
        raise ValueError("model_context_window 必须是 1024 到 2000000 之间的整数。")
    if isinstance(compact, bool) or not isinstance(compact, int) or not 0 < compact < window:
        raise ValueError("model_auto_compact_token_limit 必须是大于 0 且小于 model_context_window 的整数。")
    limits = settings.get("model_context_limits", {})
    if not isinstance(limits, dict):
        raise ValueError("model_context_limits 必须是模型 ID 到上下文上限的对象。")
    model_limit = limits.get(model)
    if model_limit is not None:
        if isinstance(model_limit, bool) or not isinstance(model_limit, int) or not 1_024 <= model_limit <= MAX_MODEL_CONTEXT_WINDOW:
            raise ValueError(f"模型 {model} 的 model_context_limits 上限无效。")
        if window > model_limit or compact >= model_limit:
            raise ValueError(f"模型 {model} 的上下文上限是 {model_limit}，请调低窗口和压缩阈值。")
    return window, compact


class SecretStore:
    """Store the token using Windows DPAPI without adding a dependency."""

    class Blob(ctypes.Structure):
        _fields_ = [("cbData", wintypes.DWORD), ("pbData", ctypes.POINTER(ctypes.c_char))]

    def __init__(self) -> None:
        self.path = app_data_dir() / ("api_key" if IS_LINUX else "api_key.dpapi")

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
                descriptor = os.open(self.path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                with os.fdopen(descriptor, "wb") as target:
                    os.fchmod(target.fileno(), 0o600)
                    target.write(raw)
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


IMAGE_RATIOS = ("1:1", "1:4", "4:1", "1:8", "8:1", "2:3", "3:2", "3:4", "4:3", "4:5", "5:4", "9:16", "16:9", "21:9")
IMAGE_SKILL_INSTRUCTIONS = "内置 Gemini Nano Banana 3 Official 生图 skill：生成或修改图片时调用 generate_image。图生图必须通过 image_paths 传入原图和参考图绝对路径（原图第一位，最多14张）；局部改图通过 mask_path 传入同尺寸黑白PNG遮罩（白色修改、黑色保留），含遮罩最多13张参考图。默认 quality=1K、size=auto，按原图匹配最接近比例。若旧会话工具schema没有image_paths等参数，把完整参数JSON编码成prompt字符串，客户端会解析。不要用代码或SVG替代用户要求的AI生图。"
IMAGE_TOOL = {"type": "function", "name": "generate_image", "description": IMAGE_SKILL_INSTRUCTIONS,
    "inputSchema": {"type": "object", "properties": {
        "prompt": {"type": "string"},
        "image_paths": {"type": "array", "items": {"type": "string"}},
        "image_urls": {"type": "array", "items": {"type": "string"}},
        "mask_path": {"type": "string"}, "mask_url": {"type": "string"},
        "size": {"type": "string", "enum": ["auto", *IMAGE_RATIOS]},
        "quality": {"type": "string", "enum": ["1K", "2K", "4K", "8K"]},
        "background": {"type": "string", "enum": ["auto", "transparent", "opaque"]}
    }, "required": ["prompt"], "additionalProperties": False}}


def image_generation_tool_content(paths):
    return [{"type": "inputText", "text": f"图片已成功生成并保存到：{path}"} for path in paths]


def closest_image_ratio(width, height):
    return min(IMAGE_RATIOS, key=lambda value: abs(math.log((width / height) / (int(value.split(":")[0]) / int(value.split(":")[1])))))


class ImageGenerator:
    def __init__(self, token: str, api_origin: str, output_root: Path, emit) -> None:
        self.token = BUILTIN_IMAGE_API_KEY.strip() or token.strip()
        self.origin = DEFAULT_API_ORIGIN
        self.endpoint = self.origin + "/v1/images/generations"
        self.output_root = output_root
        self.emit = emit

    def prepare(self, args):
        from PIL import Image, ImageOps
        prompt = str(args.get("prompt", "")).strip()
        if not prompt:
            raise RuntimeError("请填写图片描述")
        paths, references = args.get("image_paths", []), list(args.get("image_urls", []))
        if not isinstance(paths, list) or any(not isinstance(p, str) for p in paths):
            raise RuntimeError("image_paths 必须是本地图片路径数组")
        has_mask = bool(args.get("mask_path") or args.get("mask_url"))
        if len(paths) + len(references) > (13 if has_mask else 14):
            raise RuntimeError("参考图最多14张，含遮罩时最多13张")
        if has_mask and not paths and not references:
            raise RuntimeError("局部修改需要原图")
        quality = str(args.get("quality", args.get("resolution", "1K"))).upper()
        if quality not in {"1K", "2K", "4K", "8K"}:
            raise RuntimeError("清晰度需为1K、2K、4K或8K")
        size = str(args.get("size", "auto"))
        if size not in {"auto", *IMAGE_RATIOS}:
            raise RuntimeError("不支持此图片比例")
        mask = None
        if args.get("mask_path"):
            with Image.open(str(args["mask_path"])) as raw:
                if raw.format != "PNG":
                    raise RuntimeError("遮罩必须为PNG")
                mask = raw.convert("L").point(lambda value: 255 if value > 127 else 0)
            if not mask.getbbox():
                raise RuntimeError("遮罩为空，请先标注修改区域")
        for index, path in enumerate(paths):
            with Image.open(path) as raw:
                original = ImageOps.exif_transpose(raw).convert("RGBA")
            if index == 0:
                if size == "auto":
                    size = closest_image_ratio(*original.size)
                if mask is not None:
                    if mask.size != original.size:
                        raise RuntimeError("遮罩尺寸必须与方向校正后的原图一致")
                    ratio = original.width / original.height
                    if not 1/8 <= ratio <= 8:
                        raise RuntimeError("局部修改原图比例需在1:8到8:1之间")
                    area = original.width * original.height
                    scale = math.sqrt(min(2048**2, max(512**2, area)) / area)
                    target = (max(1, round(original.width * scale)), max(1, round(original.height * scale)))
                    original = original.resize(target, Image.Resampling.LANCZOS)
                    mask = mask.resize(target, Image.Resampling.NEAREST)
            self.emit("正在上传参考图", Path(path).name)
            references.append(self._upload_image(original))
        body = {"model": "gemini-nano-banana-3-official", "prompt": prompt, "quality": quality, "size": size, "n": 1}
        if references:
            body["image_urls"] = references
        if mask is not None:
            body["mask_url"] = self._upload_image(mask)
        elif args.get("mask_url"):
            body["mask_url"] = args["mask_url"]
        if args.get("background") in {"auto", "transparent", "opaque"}:
            body["background"] = args["background"]
        return body

    def _upload_image(self, image):
        import io
        buffer = io.BytesIO(); image.save(buffer, format="PNG")
        data = buffer.getvalue()
        if len(data) > 20 * 1024 * 1024:
            raise RuntimeError("单张图片不能超过20MB")
        boundary = uuid.uuid4().hex
        body = (f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="image.png"\r\nContent-Type: image/png\r\n\r\n'.encode()
                + data + f'\r\n--{boundary}--\r\n'.encode())
        req = urllib.request.Request(self.origin + "/v1/uploads/images", data=body,
            headers={"Authorization": f"Bearer {self.token}", "Content-Type": f"multipart/form-data; boundary={boundary}"})
        result = self._open(req)
        url = result.get("url") or (result.get("data") or {}).get("url")
        if not isinstance(url, str) or urlsplit(url).scheme not in {"http", "https"}:
            raise RuntimeError("上传接口未返回图片URL")
        return url

    def generate(self, args: dict[str, object]) -> list[Path]:
        if not self.token:
            raise RuntimeError("请打开「设置 API」填写对话 API Key。")
        if isinstance(args.get("prompt"), str):
            try:
                envelope = json.loads(args["prompt"])
                if isinstance(envelope, dict) and isinstance(envelope.get("prompt"), str) and isinstance(envelope.get("image_paths"), list):
                    args = {**args, **envelope}
            except (ValueError, TypeError):
                pass
        body = self.prepare(args)
        self.emit("正在提交图片任务", f"Gemini Nano Banana 3 · {body['size']} · {body['quality']}")
        response = self._request("POST", self.endpoint, body)
        task_id = text_value(response.get("id"))
        if not task_id:
            raise RuntimeError("图片接口没有返回任务ID")
        deadline = time.monotonic() + 600
        while time.monotonic() < deadline:
            state = response.get("status", "queued")
            if state == "completed":
                data = (response.get("result") or {}).get("data") or []
                paths = [self._download(entry["url"]) for entry in data if isinstance(entry, dict) and entry.get("url")]
                if not paths:
                    raise RuntimeError("图片任务完成但没有图片URL")
                return paths
            if state in {"failed", "cancelled"}:
                raise RuntimeError((response.get("error") or {}).get("message") or "生图任务失败")
            self.emit("图片正在生成", f"进度：{response.get('progress', 0)}%")
            time.sleep(5 + (uuid.uuid4().int % 2000) / 1000)
            response = self._request("GET", f"{self.endpoint}/{task_id}")
        raise RuntimeError(f"等待超过10分钟，任务ID：{task_id}。请稍后查询，避免重复提交。")

    def _request(self, method, url, body=None):
        req = urllib.request.Request(url, data=json.dumps(body, ensure_ascii=False).encode() if body is not None else None,
            method=method, headers={"Authorization": f"Bearer {self.token}", **({"Content-Type": "application/json"} if body is not None else {})})
        return self._open(req)

    def _open(self, request):
        for attempt in range(5):
            try:
                with urllib.request.urlopen(request, timeout=90) as response:
                    value = json.load(response)
                if not isinstance(value, dict):
                    raise RuntimeError("图片接口响应无效")
                return value
            except urllib.error.HTTPError as exc:
                if exc.code == 401:
                    raise RuntimeError("ToAPIs 图片接口 HTTP 401：对话 API Key 认证失败。请在「设置 API」检查 API Key。") from exc
                if exc.code == 429 and attempt < 4:
                    try: delay = float(exc.headers.get("Retry-After", "10"))
                    except ValueError: delay = 10
                    time.sleep(min(60, max(5, delay))); continue
                try:
                    payload = json.loads(exc.read())
                    message = payload.get("error") or payload.get("message")
                    if isinstance(message, dict): message = message.get("message")
                except (ValueError, AttributeError): message = None
                raise RuntimeError(f"图片接口HTTP {exc.code}：{message or '请求失败'}") from exc
            except urllib.error.URLError as exc:
                raise RuntimeError(f"无法连接图片接口：{exc.reason}") from exc
        raise RuntimeError("图片接口繁忙")

    def _download(self, remote: str) -> Path:
        import io
        from PIL import Image
        if urlsplit(remote).scheme not in {"http", "https"}:
            raise RuntimeError("结果图片URL无效")
        with urllib.request.urlopen(remote, timeout=90) as response:
            data = response.read()
        with Image.open(io.BytesIO(data)) as image:
            image.verify()
            suffix = ".jpg" if image.format == "JPEG" else ".webp" if image.format == "WEBP" else ".png"
        directory = self.output_root / ".codex-glm" / "generated-images"
        directory.mkdir(parents=True, exist_ok=True)
        destination = directory / f"image-{uuid.uuid4().hex}{suffix}"
        destination.write_bytes(data)
        return destination


UPDATE_FEED_ORIGIN = "http://hs.wwszxc.tax:40115"
UPDATE_NAME_PATTERNS = {
    "win32": re.compile(r"^Zhushou-Windows-x64-v(\d+\.\d+\.\d+)-build(\d+)\.zip$"),
    "linux": re.compile(r"^Zhushou-Ubuntu-x64-v(\d+\.\d+\.\d+)-build(\d+)(?:-with-runtime)?\.zip$"),
}
AVATAR_COLORS = ("#5b8cff", "#38bdf8", "#34d399", "#fbbf24", "#f472b6", "#a78bfa", "#f87171")


def update_name_pattern():
    return UPDATE_NAME_PATTERNS["linux" if IS_LINUX else "win32"]


def parse_update_name(name):
    match = update_name_pattern().match(str(name or ""))
    if not match:
        return None
    return {"version": match.group(1), "build": int(match.group(2))}


def latest_update(current_build):
    request = urllib.request.Request(UPDATE_FEED_ORIGIN + "/api/files", headers={"Accept": "application/json"})
    with urllib.request.urlopen(request, timeout=20) as response:
        files = json.load(response)
    best = None
    if not isinstance(files, list):
        raise ValueError("服务器返回的文件列表格式有误")
    for entry in files:
        if not isinstance(entry, dict) or not entry.get("id"):
            continue
        parsed = parse_update_name(entry.get("name"))
        if parsed and parsed["build"] > current_build and (best is None or parsed["build"] > best["build"]):
            best = {**parsed, "id": str(entry.get("id", "")), "name": str(entry.get("name", ""))}
    if best is None:
        return None
    best["url"] = UPDATE_FEED_ORIGIN + "/api/files/" + quote(best["id"]) + "/download"
    return best


def avatar_seed():
    path = app_data_dir() / "avatar-seed.txt"
    seed = ""
    try:
        seed = path.read_text(encoding="utf-8").strip()
    except OSError:
        pass
    if not re.fullmatch(r"[0-9a-f]{32}", seed):
        seed = uuid.uuid4().hex
        try:
            path.write_text(seed, encoding="utf-8")
        except OSError:
            pass
    return seed


def draw_identicon(canvas, size=30):
    canvas.configure(width=size, height=size, bg=PANEL_BG, highlightthickness=0)
    canvas.delete("all")
    seed = avatar_seed()
    color = AVATAR_COLORS[int(seed[:2], 16) % len(AVATAR_COLORS)]
    canvas.create_oval(0, 0, size - 1, size - 1, fill="#30384b", outline="")
    cell = (size - 12) / 5
    for row in range(5):
        for column in range(3):
            if int(seed[(row * 3 + column) * 2:(row * 3 + column) * 2 + 2], 16) % 2:
                for mirrored in (column, 4 - column):
                    canvas.create_rectangle(6 + mirrored * cell, 6 + row * cell, 6 + (mirrored + 1) * cell,
                                            6 + (row + 1) * cell, fill=color, outline=color)


def install_root():
    if getattr(sys, "frozen", False):
        return Path(sys.executable).resolve().parent
    return Path(__file__).resolve().parent


def apply_update(zip_path):
    updates_dir = app_data_dir() / "updates"
    updates_dir.mkdir(parents=True, exist_ok=True)
    stage = updates_dir / "staging"
    if stage.exists():
        shutil.rmtree(stage)
    stage.mkdir(parents=True)
    with zipfile.ZipFile(zip_path) as bundle:
        bundle.extractall(stage)
    script = updates_dir / ("update.sh" if IS_LINUX else "update.ps1")
    if IS_LINUX:
        installers = sorted(stage.rglob("install.py"))
        if not installers:
            raise RuntimeError("更新包缺少 install.py")
        script.write_text(
            "#!/bin/sh\n"
            f"while kill -0 {os.getpid()} 2>/dev/null; do sleep 0.5; done\n"
            f"cd {shlex.quote(str(installers[0].parent))} && python3 install.py && exec \"$HOME/.local/bin/zhushou\"\n",
            encoding="utf-8")
        script.chmod(0o755)
        subprocess.Popen(["/bin/sh", str(script)], start_new_session=True,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return
    executables = sorted(stage.rglob("筑手.exe"))
    if not executables:
        raise RuntimeError("更新包缺少 筑手.exe")
    source = executables[0].parent
    target = install_root()
    script.write_text(
        "param([int]$ProcessId, [string]$Source, [string]$Target, [string]$Exe, [string]$Stage)\n"
        "$ErrorActionPreference = 'Stop'\n"
        "while (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue) { Start-Sleep -Milliseconds 500 }\n"
        "robocopy $Source $Target /E /NFL /NDL /NJH /NJS /NP | Out-Null\n"
        "if ($LASTEXITCODE -ge 8) { throw 'Update copy failed' }\n"
        "Remove-Item -LiteralPath $Stage -Recurse -Force -ErrorAction SilentlyContinue\n"
        "Start-Process -FilePath $Exe\n",
        encoding="utf-8")
    flags = subprocess.DETACHED_PROCESS | subprocess.CREATE_NEW_PROCESS_GROUP
    subprocess.Popen(["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden",
                      "-File", str(script), str(os.getpid()), str(source), str(target),
                      str(target / "筑手.exe"), str(stage)],
                     creationflags=flags, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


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
        self.ready_incoming: deque[dict[str, object] | None] = deque()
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
        if IS_LINUX:
            return root / "bin" / "codex"
        bundled = root / "bin" / "codex.exe"
        if bundled.exists():
            return bundled
        return Path(__file__).parent / "vendor" / "codex-runtime" / "package" / "vendor" / "x86_64-pc-windows-msvc" / "bin" / "codex.exe"

    def code_mode_executable(self) -> Path:
        root = Path(getattr(sys, "_MEIPASS", Path(__file__).parent))
        if IS_LINUX:
            return root / "bin" / "codex-code-mode-host"
        bundled = root / "bin" / "codex-code-mode-host.exe"
        if bundled.exists():
            return bundled
        return Path(__file__).parent / "vendor" / "codex-runtime" / "package" / "vendor" / "x86_64-pc-windows-msvc" / "bin" / "codex-code-mode-host.exe"

    def start(self, workspace: Path, token: str, resume_id: str | None = None) -> None:
        self.stop()
        self.resume_after_start_id = resume_id
        executable = self.executable()
        if not executable.exists():
            self.ui.server_error("找不到内置 App Server", f"缺少文件：{executable}")
            return
        code_mode_executable = self.code_mode_executable()
        if not code_mode_executable.exists():
            self.ui.server_error("找不到内置 Code Mode Host", f"缺少文件：{code_mode_executable}")
            return
        self.workspace = str(workspace)
        self.token = token
        home = app_data_dir()
        skill = home / "skills" / "zhushou-image"
        skill.mkdir(parents=True, exist_ok=True)
        (skill / "SKILL.md").write_text("---\nname: zhushou-image\ndescription: Gemini Nano Banana 3 文生图、图生图与遮罩局部编辑。\n---\n\n# 筑手生图\n\n" + IMAGE_SKILL_INSTRUCTIONS + "\n\n使用客户端内置 generate_image 处理上传、轮询和下载；凭证由客户端本地管理，不得写入工作区。\n", encoding="utf-8")
        policy = execution_policy(self.ui.execution_mode, self.workspace)
        config = home / "config.toml"
        try:
            context_window, compact_limit = load_context_window_settings(home, self.ui.selected_model)
        except (OSError, ValueError) as exc:
            self.ui.server_error("上下文配置无效", str(exc))
            return
        config.write_text(
            f'model = "{self.ui.selected_model}"\nmodel_provider = "glm"\napproval_policy = "{policy["approvalPolicy"]}"\nsandbox_mode = "{policy["sandbox"]}"\nmodel_context_window = {context_window}\nmodel_auto_compact_token_limit = {compact_limit}\n\n[features]\ncode_mode_host = true\nremote_compaction_v2 = false\ndefault_mode_request_user_input = true\n\n[model_providers.glm]\nname = "Compatible API"\nbase_url = "{self.ui.api_origin}/v1"\nenv_key = "TOAPIS_TOKEN"\nwire_api = "responses"\nrequest_max_retries = 0\nstream_max_retries = 5\nstream_idle_timeout_ms = 180000\n',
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
            self.reader_thread = threading.Thread(target=self._read_loop, args=(self.process,), daemon=True)
            self.reader_thread.start()
            self.request("initialize", {"clientInfo": {"name": "zhushou_linux" if IS_LINUX else "codex_glm_windows", "title": f"筑手 {PLATFORM_NAME}", "version": APP_VERSION}, "capabilities": {"experimentalApi": True}}, "initialize")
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
        self.ready_incoming.clear()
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

    def _read_loop(self, process: subprocess.Popen) -> None:
        assert process.stdout is not None
        for line in process.stdout:
            try:
                message = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(message, dict):
                self.incoming.put((process, message))
        self.incoming.put((process, None))

    @staticmethod
    def _merge_stream_messages(messages: list[dict[str, object]]) -> list[dict[str, object]]:
        def stream_key(message):
            method = message.get("method")
            params = message.get("params")
            if isinstance(method, str) and method in STREAM_METHODS and "id" not in message and isinstance(params, dict):
                return method, params.get("threadId"), params.get("turnId"), params.get("itemId")
            return object()

        merged = []
        for key, group in groupby(messages, stream_key):
            first = next(group)
            if isinstance(key, tuple):
                fragments = []
                for message in chain((first,), group):
                    params = message["params"]
                    delta = text_value(params.get("delta"))
                    if not delta and key[0] in {"item/commandExecution/outputDelta", "command/exec/outputDelta", "process/outputDelta"}:
                        delta = text_value(params.get("output"))
                    if delta:
                        fragments.append(delta)
                first = {**first, "params": {**first["params"], "delta": "".join(fragments)}}
            merged.append(first)
        return merged

    def _collect_incoming(self) -> None:
        messages = []
        for _ in range(UI_BATCH_LIMIT):
            try:
                source, message = self.incoming.get_nowait()
            except queue.Empty:
                break
            if source is not self.process:
                continue
            if message is None:
                self.ready_incoming.extend(self._merge_stream_messages(messages))
                self.ready_incoming.append(None)
                messages.clear()
            else:
                messages.append(message)
        self.ready_incoming.extend(self._merge_stream_messages(messages))

    def _drain_incoming(self) -> None:
        self.poll_timer = None
        deadline = time.perf_counter() + UI_DRAIN_BUDGET_SECONDS
        if not self.ready_incoming:
            self._collect_incoming()
        while self.ready_incoming:
            message = self.ready_incoming.popleft()
            if message is None:
                self._process_exited()
            else:
                self._handle(message)
            if time.perf_counter() >= deadline:
                break
        delay = UI_BACKLOG_DELAY_MS if self.ready_incoming or not self.incoming.empty() else UI_POLL_MS
        try:
            self.poll_timer = self.ui.root.after(delay, self._drain_incoming)
        except tk.TclError:
            self.poll_timer = None

    def _process_exited(self) -> None:
        if self.process is None:
            return
        self.ui.server_status("已停止", "orange")
        if self.delete_requests:
            self._finish_deletes("连接已断开，无法确认删除结果。")
        if self.retrying:
            self._cancel_retry_timer()
            self.ui.retry_failed("连接已断开，请重新打开会话确认状态。")
        if self.ui.busy:
            self.ui.turn_failed()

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
        return {"cwd": self.workspace, "model": self.ui.selected_model, "modelProvider": "glm", "approvalPolicy": policy["approvalPolicy"], "sandbox": policy["sandbox"], "developerInstructions": USER_QUESTION_INSTRUCTIONS + "\n" + IMAGE_SKILL_INSTRUCTIONS + "\n" + "当用户要求生成、绘制或创作图片时，调用 generate_image 工具。用户可以通过附件发送本地文件或文件夹：图片和音频会作为专用输入提供，其他附件以 mention 提供名称和绝对路径。需要了解内容时，主动使用文件或命令工具读取该路径，路径可能包含空格或中文。对于 PDF、Office、CAD、视频、压缩包等格式，先检查文件类型并尝试本机可用解析工具；没有解析能力时说明具体限制，不要只根据文件名猜测，也不要声称没有收到附件。当消息包含[筑手附件上下文]时，桌面端已确认所列路径存在且可读；必须先用文件或命令工具检查绝对路径，不得在检查前声称未收到或要求重传。", "dynamicTools": [USER_QUESTION_TOOL, IMAGE_TOOL]}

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
                paths = ImageGenerator(self.token, self.ui.api_origin, Path(self.workspace), self.ui.inline_event_threadsafe).generate(args)
                for path in paths:
                    self.ui.root.after(0, lambda value=path: self.ui.image_ready(value))
                self.response(request_id, {"success": True, "contentItems": image_generation_tool_content(paths)})
            except Exception as exc:
                self.ui.root.after(0, lambda message=str(exc): self.ui.inline_event("图片生成失败", message, True))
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
            host.title(f"AI筑手 {PLATFORM_NAME} {APP_VERSION} · build{APP_BUILD}")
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
        self.active_image_edits = set()
        self.pending_direction_queue: list[dict[str, object]] = []
        self.pending_dispatch_token = None
        self.history: list[dict[str, object]] = []
        self.history_groups: dict[str, tuple[Path | None, list[tuple[str, str]]]] = {}
        self.history_headers: dict[str, tuple[tk.Frame, tk.Label, tk.Button, tk.Button]] = {}
        self.history_buttons: dict[str, tk.Button] = {}
        self.deleting_history_ids: set[str] = set()
        self.history_menu = None
        self.history_font = tkfont.Font(root=host, family=UI_FONT, size=10)
        self.history_group_font = tkfont.Font(root=host, family=UI_FONT, size=10, weight="bold")
        self.general_history_path = self._history_path(str(app_data_dir() / GENERAL_WORKSPACE))
        self.image_buttons: list[tk.Button] = []
        self.chat_image_photos: list[object] = []
        self.question_cards: dict[str, UserQuestionCard] = {}
        self.attachment_photos: list[object] = []
        self.native_drop_enabled = False
        self.image_preview = None
        self.current_assistant = False
        self.output_follow: dict[tk.Widget, bool] = {}
        self.output_scroll_scheduled = False
        self.status_state: tuple[str, str] | None = None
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
            self.project_button.configure(text=self._project_button_text())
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
        # Raise the destination before removing inactive frames so the host
        # never presents an empty surface during a history switch.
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
                color = "#3a3a3a" if thread_id == self.client.thread_id else ROW_BG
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
        if sys.platform == "win32":
            style.configure(".", background=PANEL_BG, foreground="#e4edf8", fieldbackground=COMPOSER_BG)
            style.configure("TEntry", insertcolor="#e4edf8")
        style.configure("Panel.TFrame", background=PANEL_BG)
        style.configure("Main.TFrame", background=CHAT_BG)
        style.configure("TButton", padding=(10, 7), background=BUTTON_BG, foreground="#ededed", bordercolor="#3b3d40", lightcolor=BUTTON_BG, darkcolor=BUTTON_BG)
        style.map("TButton", background=[("active", "#3a3d41"), ("pressed", "#242629")], foreground=[("disabled", "#777777")])
        style.configure("Primary.TButton", padding=(12, 8), background="#2f76c7", foreground="white", bordercolor="#2f76c7", lightcolor="#2f76c7", darkcolor="#2f76c7")
        style.map("Primary.TButton", background=[("active", "#3d86d5"), ("pressed", "#2868af")])
        style.configure("Dark.TCombobox", padding=(8, 6), foreground="#e8e8e8", fieldbackground=FIELD_BG, background=FIELD_BG, bordercolor="#3b3d40", lightcolor=FIELD_BG, darkcolor=FIELD_BG, arrowcolor="#bbbbbb")
        style.map("Dark.TCombobox", fieldbackground=[("readonly", FIELD_BG)], foreground=[("readonly", "#e8e8e8")], selectbackground=[("readonly", FIELD_BG)], selectforeground=[("readonly", "#e8e8e8")])
        style.configure("Dark.Vertical.TScrollbar", width=8, troughcolor="#1f2022", background="#55585d", bordercolor="#1f2022", lightcolor="#55585d", darkcolor="#55585d")

    def _style_conversation_background(self, frame: tk.Frame) -> None:
        # Tk Text paints an opaque surface. Fit it to short conversations so the
        # texture shows through the free space. Long transcripts scroll normally.
        self.chat.grid_forget()
        self.chat.configure(padx=16, pady=10)
        self.chat.place(x=16, y=18, relwidth=1, width=-44, height=1)

        def fit_transcript(first, last):
            self.chat_scrollbar.set(first, last)
            available = max(1, frame.winfo_height() - 36)
            height = available
            if float(first) == 0 and float(last) == 1:
                line = self.chat.dlineinfo("end-1c")
                if line:
                    height = min(available, line[1] + line[3] + int(self.chat["pady"]) + 2)
            if int(self.chat.place_info()["height"]) != height:
                self.chat.place_configure(height=height)

        self.chat.configure(yscrollcommand=fit_transcript)
        frame.bind("<Configure>", lambda _: fit_transcript(*self.chat.yview()), add="+")

    def _build(self) -> None:
        self.root.grid_columnconfigure(0, weight=1)
        self.root.grid_rowconfigure(0, weight=1)
        self.panes = tk.PanedWindow(self.root, orient="horizontal", background=COMPOSER_BG,
                                    borderwidth=0, relief="flat", sashwidth=7,
                                    sashrelief="raised", sashpad=1, showhandle=True,
                                    handlesize=8, handlepad=4, sashcursor="sb_h_double_arrow",
                                    opaqueresize=True)
        self.panes.grid(row=0, column=0, sticky="nsew")
        self.sidebar_collapsed = False
        sidebar = ttk.Frame(self.root, style="Panel.TFrame", padding=18, width=240)
        self.sidebar_panel = sidebar
        sidebar.grid_propagate(False)
        sidebar.grid_columnconfigure(0, weight=1)
        sidebar.grid_rowconfigure(3, weight=1)
        brand_row = ttk.Frame(sidebar, style="Panel.TFrame")
        brand_row.grid(row=0, column=0, sticky="ew", pady=(0, 12))
        brand_row.grid_columnconfigure(0, weight=1)
        self.brand_label = ttk.Label(brand_row, text="AI筑手", foreground="#f2f2f2", background=PANEL_BG, font=(UI_FONT, 18, "bold"))
        self.brand_label.grid(row=0, column=0, sticky="w")
        self.sidebar_toggle = ttk.Button(brand_row, text="‹", width=2, command=self.toggle_sidebar)
        self.sidebar_toggle.grid(row=0, column=1, sticky="e")
        ttk.Button(sidebar, text="＋ 新建任务", command=self.new_task).grid(row=1, column=0, sticky="ew", pady=(0, 4))
        ttk.Label(sidebar, text="历史会话", foreground="#929292", background=PANEL_BG).grid(row=2, column=0, sticky="w", pady=(12, 5))
        history_frame = ttk.Frame(sidebar, style="Panel.TFrame")
        history_frame.grid(row=3, column=0, sticky="nsew")
        history_frame.grid_rowconfigure(0, weight=1)
        history_frame.grid_columnconfigure(0, weight=1)
        self.history_list = tk.Canvas(history_frame, bg=PANEL_BG, bd=0, highlightthickness=0, yscrollincrement=16)
        self.history_list.grid(row=0, column=0, sticky="nsew")
        self.history_rows = tk.Frame(self.history_list, bg=PANEL_BG, bd=0)
        self.history_rows.grid_columnconfigure(0, weight=1)
        self.history_rows_id = self.history_list.create_window(0, 0, anchor="nw", window=self.history_rows)
        self.history_rows.bind("<Configure>", lambda _event: self.history_list.configure(
            scrollregion=self.history_list.bbox(self.history_rows_id)))
        self.history_rows.bind("<MouseWheel>", self._scroll_history)
        self.history_scrollbar = MacScrollbar(history_frame, self.history_list.yview, PANEL_BG)
        self.history_scrollbar.grid(row=0, column=1, sticky="ns", padx=(8, 0))
        def scroll_history(first, last):
            self.history_scrollbar.set(first, last)
            if sys.platform == "win32":
                self.history_list.coords("desktop_texture", 0, self.history_list.canvasy(0))
        self.history_list.configure(yscrollcommand=scroll_history)
        self.history_list.bind("<MouseWheel>", self._scroll_history)
        self.history_list.bind("<Configure>", self.fit_history_titles)
        footer = ttk.Frame(sidebar, style="Panel.TFrame", padding=(4, 10, 4, 4))
        footer.grid(row=4, column=0, sticky="ew", pady=(10, 0))
        footer.grid_columnconfigure(1, weight=1)
        self.avatar_canvas = tk.Canvas(footer, bg=PANEL_BG, bd=0, highlightthickness=0)
        self.avatar_canvas.grid(row=0, column=0, sticky="w")
        draw_identicon(self.avatar_canvas)
        self.update_button = ttk.Button(footer, text="↻", width=3, command=self.on_update_button)
        self.update_button.grid(row=0, column=2, sticky="e")
        self.update_hint = ttk.Label(footer, text="检查更新", background=PANEL_BG, foreground="#b7c1cf")
        self.update_hint.grid(row=0, column=1, sticky="e", padx=5)
        self.update_hint.grid_remove()
        for event in ("<Enter>", "<FocusIn>"):
            self.update_button.bind(event, lambda _event: self.update_hint.grid())
        for event in ("<Leave>", "<FocusOut>"):
            self.update_button.bind(event, lambda _event: self.update_hint.grid_remove())
        self.update_info = None
        self.manual_check_pending = False
        self.update_state = "idle"

        center = ttk.Frame(self.root, style="Main.TFrame")
        center.grid_rowconfigure(2, weight=1)
        center.grid_columnconfigure(0, weight=1)
        header = ttk.Frame(center, style="Main.TFrame", padding=(25, 18))
        header.grid(row=0, column=0, sticky="ew")
        header.grid_columnconfigure(0, weight=1)
        self.title_label = ttk.Label(header, text="通用会话", width=1, foreground="#f2f2f2", background=CHAT_BG, font=(UI_FONT, 16, "bold"))
        self.title_label.grid(row=0, column=0, sticky="ew")
        if sys.platform == "win32":
            self.title_label.configure(background="#171d37")
        self.collapsed_sidebar_toggle = ttk.Button(header, text="›", width=3, command=self.toggle_sidebar)
        self.collapsed_sidebar_toggle.grid(row=0, column=1, sticky="w", padx=(8, 0))
        self.collapsed_sidebar_toggle.grid_remove()
        self.pending_questions_button = ttk.Button(header, text="待回答", width=12, command=self.reveal_pending_question)
        self.pending_questions_button.grid(row=0, column=2, sticky="e", padx=(6, 8))
        self.pending_questions_button.grid_remove()
        ttk.Button(header, text="设置 API", command=self.edit_token).grid(row=0, column=3, sticky="e")
        self.marquee = tk.Canvas(center, height=3, bg=CHAT_BG, highlightthickness=0, bd=0)
        self.marquee.grid(row=1, column=0, sticky="ew")
        for color in (PANEL_BG, "#292a2c", "#5a5c60", "#292a2c", PANEL_BG):
            self.marquee_items.append(self.marquee.create_rectangle(0, 0, 0, 3, fill=color, outline="", state="hidden"))
        chat_frame = tk.Frame(center, bg=CHAT_BG, bd=0, highlightthickness=0)
        chat_frame.grid(row=2, column=0, sticky="nsew")
        chat_frame.grid_rowconfigure(0, weight=1)
        chat_frame.grid_columnconfigure(0, weight=1)
        self.chat = tk.Text(chat_frame, width=1, wrap="word", bg=CHAT_BG, fg="#e8e8e8", insertbackground="#e8e8e8", relief="flat", borderwidth=0, padx=25, pady=20, font=(UI_FONT, 12), state="disabled")
        self.chat.grid(row=0, column=0, sticky="nsew")
        self.chat_scrollbar = MacScrollbar(chat_frame, lambda *args: self._scroll_output(self.chat, *args), CHAT_BG)
        self.chat_scrollbar.grid(row=0, column=1, sticky="ns", pady=4)
        self.chat.configure(yscrollcommand=self.chat_scrollbar.set)
        if sys.platform == "win32":
            self._style_conversation_background(chat_frame)
        self.chat.tag_configure("user", foreground="#8fc4ff", font=(UI_FONT, 11, "bold"), spacing1=14)
        self.chat.tag_configure("agent", foreground="#63e576", font=(UI_FONT, 11, "bold"), spacing1=14)
        self.chat.tag_configure("event", foreground="#8f8f8f", font=(UI_FONT, 10), lmargin1=14, spacing1=7, spacing3=7)
        self.chat.tag_configure("duration", foreground="#999999", font=(UI_FONT, 10), spacing1=7, spacing3=4)
        self.chat.tag_configure("duration_separator", foreground="#383838", font=(UI_FONT, 4), spacing3=5)
        # Keep reasoning readable without turning every update into a heavy gray card.
        self.chat.tag_configure("reasoning", foreground="#a9a9a9", lmargin1=10, lmargin2=10, spacing1=6, spacing3=2)
        self.chat.tag_configure("reasoning_detail", foreground="#929292", lmargin1=22, lmargin2=22, spacing1=2, spacing3=4)
        self.chat.tag_configure("message_link", foreground="#8fc4ff", underline=True)
        self.chat.bind("<Button-3>", self._link_menu)
        self.chat.bind("<Button-1>", self._chat_reasoning_clicked, add="+")
        self.chat.bind("<Motion>", self._chat_reasoning_motion, add="+")
        self.chat.configure(state="normal")
        self.chat.insert("end", "和AI筑手一起完成任务\n", "agent")
        self.chat.insert("end", "选择项目后，AI筑手可以读取文件、修改代码、运行命令并显示整个工作过程。\n", "event")
        self.chat.configure(state="disabled")
        self.pending_bar = ttk.Frame(center, style="Panel.TFrame", padding=(14, 8))
        self.pending_bar.grid(row=3, column=0, sticky="ew", padx=25, pady=(6, 0))
        self.pending_bar.grid_columnconfigure(0, weight=1)
        self.pending_label = ttk.Label(self.pending_bar, text="", width=1, foreground="#e4e4e4", background=PANEL_BG)
        self.pending_label.grid(row=0, column=0, sticky="ew")
        self.pending_canvas = tk.Canvas(self.pending_bar, bg=PANEL_BG, height=36, highlightthickness=0, bd=0)
        self.pending_canvas.grid(row=1, column=0, columnspan=3, sticky="ew", pady=(6, 0))
        self.pending_rows = tk.Frame(self.pending_canvas, bg=PANEL_BG)
        self.pending_rows_window = self.pending_canvas.create_window((0, 0), window=self.pending_rows, anchor="nw")
        self.pending_canvas.bind("<Configure>", lambda event: self.pending_canvas.itemconfigure(self.pending_rows_window, width=event.width))
        self.pending_rows.bind("<Configure>", lambda _event: self.pending_canvas.configure(scrollregion=self.pending_canvas.bbox("all")))
        self.pending_scrollbar = MacScrollbar(self.pending_bar, self.pending_canvas.yview, PANEL_BG)
        self.pending_scrollbar.configure(height=36)
        self.pending_scrollbar.grid(row=1, column=3, sticky="ns", pady=(6, 0))
        self.pending_canvas.configure(yscrollcommand=self.pending_scrollbar.set)
        self.pending_canvas.bind("<MouseWheel>", self._scroll_pending_queue)
        self.pending_action = ttk.Button(self.pending_bar, text="调整方向", command=self.apply_pending_direction)
        self.pending_action.grid(row=0, column=1, padx=(8, 4))
        ttk.Button(self.pending_bar, text="清空", command=self.clear_pending_direction, width=5).grid(row=0, column=2)
        self.pending_bar.grid_remove()

        self.center_panel = center
        composer = ttk.Frame(center, style="Main.TFrame", padding=(25, 12, 25, 18))
        composer.grid(row=4, column=0, sticky="ew")
        composer.grid_columnconfigure(0, weight=1)
        self.project_button = ttk.Button(composer, text=self._project_button_text(), command=self.choose_project)
        self.project_button.grid(row=0, column=0, sticky="w", pady=(0, 6))
        self.composer_shell = tk.Frame(composer, bg=COMPOSER_BG, highlightthickness=1, highlightbackground=BUTTON_BG, highlightcolor="#3b6f9f", bd=0)
        self.composer_shell.grid(row=1, column=0, sticky="ew")
        self.processing_hint = tk.Label(composer, text=COMPOSER_HINT, bg=CHAT_BG, fg="#888888", anchor="w", font=(UI_FONT, 9))
        self.processing_hint.grid(row=2, column=0, sticky="ew", pady=(6, 0))
        self.composer_shell.grid_columnconfigure(0, weight=1)
        self.attachment_bar = tk.Canvas(self.composer_shell, height=82, bg=COMPOSER_BG, bd=0, highlightthickness=0)
        self.attachment_bar.grid(row=0, column=0, columnspan=2, sticky="ew", padx=11, pady=(9, 0))
        self.attachment_cards = tk.Frame(self.attachment_bar, bg=COMPOSER_BG)
        self.attachment_cards_window = self.attachment_bar.create_window((0, 0), window=self.attachment_cards, anchor="nw")
        self.attachment_bar.bind("<Configure>", self._resize_attachment_canvas)
        self.attachment_bar.bind("<Shift-MouseWheel>", self._scroll_attachment_cards)
        self.attachment_bar.grid_remove()
        self.input = tk.Text(self.composer_shell, width=1, height=3, wrap="word", bg=COMPOSER_BG, fg="#eeeeee", insertbackground="#eeeeee", selectbackground="#315f8f", relief="flat", bd=0, highlightthickness=0, font=(UI_FONT, 12), padx=13, pady=11, undo=True, maxundo=100)
        self.input.grid(row=1, column=0, sticky="ew")
        self.input_scrollbar = ttk.Scrollbar(self.composer_shell, orient="vertical", command=self.input.yview, style="Dark.Vertical.TScrollbar")
        self.input.configure(yscrollcommand=self.input_scrollbar.set)
        self.input.bind("<Return>", self.on_return)
        self.input.bind("<<Paste>>", self.paste_clipboard)
        self.input.bind("<FocusIn>", lambda _event: self.composer_shell.configure(highlightbackground="#3b6f9f"))
        self.input.bind("<FocusOut>", lambda _event: self.composer_shell.configure(highlightbackground=BUTTON_BG))
        tk.Frame(self.composer_shell, bg="#303236", height=1).grid(row=2, column=0, columnspan=2, sticky="ew", padx=10)
        controls = tk.Frame(self.composer_shell, bg=COMPOSER_BG)
        controls.grid(row=3, column=0, columnspan=2, sticky="ew", padx=10, pady=(7, 9))
        controls.grid_columnconfigure(2, weight=1)
        self.add_button = tk.Button(controls, text="+", command=self.show_add_menu, width=3, bg="#2c2e31", fg="#eeeeee", activebackground="#414449", activeforeground="#ffffff", relief="flat", bd=0, font=(UI_FONT, 13), cursor="hand2")
        self.add_button.grid(row=0, column=0, sticky="w")
        self.permission_var = tk.StringVar(value=EXECUTION_MODES[self.execution_mode])
        self.permission_combo = ttk.Combobox(controls, textvariable=self.permission_var, values=list(EXECUTION_MODES.values()), state="readonly", width=8, style="Dark.TCombobox")
        self.permission_combo.grid(row=0, column=1, sticky="w", padx=(7, 0))
        self.permission_combo.bind("<<ComboboxSelected>>", self.permission_changed)
        self.model_var = tk.StringVar(value=MODEL_LABELS.get(self.selected_model, self.selected_model))
        self.selector_popup: tk.Toplevel | None = None
        self.model_combo = tk.Button(
            controls, text=self._selector_button_text(), command=self.show_model_selector,
            bg=FIELD_BG, fg="#e8e8e8", activebackground="#383b40", activeforeground="#ffffff",
            relief="flat", bd=0, padx=10, pady=7, font=(UI_FONT, 9), cursor="hand2",
            highlightthickness=1, highlightbackground="#3b3d40", highlightcolor="#4b91df",
        )
        self.model_combo.grid(row=0, column=3, sticky="e", padx=(8, 0))
        self.reasoning_var = tk.StringVar(value=REASONING_LABELS[self.selected_reasoning_effort])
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
        self.inspector_panel = inspector
        self.image_editor = None
        inspector.grid_propagate(False)
        inspector.grid_rowconfigure(1, weight=1)
        inspector.grid_columnconfigure(0, weight=1)
        ttk.Label(inspector, text="本轮工作", foreground="#f2f2f2", background=PANEL_BG, font=(UI_FONT, 14, "bold")).grid(row=0, column=0, sticky="w")
        events_frame = tk.Frame(inspector, bg=DETAIL_BG, bd=0, highlightthickness=0)
        events_frame.grid(row=1, column=0, sticky="nsew", pady=(12, 0))
        events_frame.grid_rowconfigure(0, weight=1)
        events_frame.grid_columnconfigure(0, weight=1)
        self.events = tk.Listbox(events_frame, bg=DETAIL_BG, fg="#d0d0d0", relief="flat", borderwidth=0, highlightthickness=0, font=(UI_FONT, 10), activestyle="none")
        self.events.grid(row=0, column=0, sticky="nsew")
        self.events_scrollbar = MacScrollbar(events_frame, lambda *args: self._scroll_output(self.events, *args), DETAIL_BG)
        self.events_scrollbar.grid(row=0, column=1, sticky="ns", pady=4)
        self.events.configure(yscrollcommand=self.events_scrollbar.set)
        self.events.bind("<ButtonRelease-1>", self.event_clicked)
        self.events.bind("<Motion>", self._events_motion)
        self.command_detail_frame = tk.Frame(inspector, bg=DETAIL_BG, height=190)
        self.command_detail_frame.grid(row=2, column=0, sticky="nsew", pady=(8, 0))
        self.command_detail_frame.grid_propagate(False)
        self.command_detail_frame.grid_rowconfigure(1, weight=1)
        self.command_detail_frame.grid_columnconfigure(0, weight=1)
        detail_header = tk.Frame(self.command_detail_frame, bg=DETAIL_BG)
        detail_header.grid(row=0, column=0, columnspan=2, sticky="ew", padx=8, pady=(5, 2))
        tk.Label(detail_header, text="命令详情", bg=DETAIL_BG, fg="#d0d0d0", anchor="w").pack(side="left", fill="x", expand=True)
        tk.Button(detail_header, text="×", command=self.close_command_detail, bg=FIELD_BG, fg="#d5d5d5", activebackground="#44474c", activeforeground="#ffffff", relief="flat", bd=0, width=3).pack(side="right")
        self.command_detail_text = tk.Text(self.command_detail_frame, wrap="word", bg=PANEL_BG, fg="#d0d0d0", relief="flat", borderwidth=0, highlightthickness=0, font=("Consolas", 9), padx=8, pady=6, state="disabled")
        self.command_detail_text.grid(row=1, column=0, sticky="nsew", padx=(6, 0), pady=(0, 6))
        self.command_detail_scrollbar = MacScrollbar(self.command_detail_frame, lambda *args: self._scroll_output(self.command_detail_text, *args), PANEL_BG)
        self.command_detail_scrollbar.grid(row=1, column=1, sticky="ns", padx=(0, 5), pady=(0, 6))
        self.command_detail_text.configure(yscrollcommand=self.command_detail_scrollbar.set)
        self.command_detail_frame.grid_remove()
        for output in (self.chat, self.events, self.command_detail_text):
            for sequence in ("<MouseWheel>", "<Button-4>", "<Button-5>", "<Prior>", "<Next>", "<Home>", "<End>"):
                output.bind(sequence, lambda _event, widget=output: self._cancel_output_follow(widget), add="+")
        self.status = ttk.Label(inspector, text="● 未连接", foreground="#e3a72f", background=PANEL_BG, wraplength=300)
        self.status.grid(row=3, column=0, sticky="sw", pady=(12, 0))
        self.panes.add(sidebar, minsize=190, stretch="never")
        self.panes.add(center, minsize=460, stretch="always")
        self.panes.add(inspector, minsize=220, stretch="never")
        if sys.platform == "win32":
            self.events.configure(height=0)
            self.events.grid_configure(sticky="new")
        theme_background(self.panes, sidebar, brand_row, self.history_list, header, chat_frame,
                         composer, inspector, events_frame)
        self.root.after_idle(self._set_initial_pane_sizes)

    def _set_initial_pane_sizes(self) -> None:
        try:
            width = self.panes.winfo_width()
            if width > 1:
                self.panes.sash_place(0, 250, 0)
                self.panes.sash_place(1, width - 320, 0)
        except tk.TclError:
            pass

    def toggle_sidebar(self) -> None:
        if self.sidebar_collapsed:
            self.panes.add(self.sidebar_panel, before=self.center_panel, minsize=190, stretch="never")
            self.sidebar_collapsed = False
            self.sidebar_toggle.configure(text="‹")
            self.collapsed_sidebar_toggle.grid_remove()
            self.root.after_idle(self._set_initial_pane_sizes)
        else:
            self.panes.forget(self.sidebar_panel)
            self.sidebar_collapsed = True
            self.collapsed_sidebar_toggle.grid()

    def _project_button_text(self) -> str:
        name = self.workspace.name if self.workspace else "选择项目文件夹"
        return f"📁  {name}  ▾"

    @classmethod
    def _route_native_drop(cls, paths: list[str]) -> None:
        active = cls.active_window
        if active is not None and not active.closed:
            active.add_attachments(paths)

    def _insert_reply(self, index, text):
        workspace = self.workspace or app_data_dir() / GENERAL_WORKSPACE
        self.chat.mark_set("reply_insert", index)
        self.chat.mark_gravity("reply_insert", "right")
        offset = 0
        for match in MESSAGE_LINK.finditer(text):
            label, angled, plain, quoted = match.groups()
            raw = angled or plain or quoted or match.group()
            target = message_link_target(raw, workspace)
            if target is None:
                continue
            self.chat.insert("reply_insert", text[offset:match.start()], ())
            self.chat.insert("reply_insert", label or raw, ("message_link", "target:" + target))
            offset = match.end()
        self.chat.insert("reply_insert", text[offset:], ())
        self.chat.mark_unset("reply_insert")

    def _finish_reply_links(self):
        ranges = self.chat.tag_ranges("pending_reply")
        for start, end in reversed(list(zip(ranges[::2], ranges[1::2]))):
            content = self.chat.get(start, end)
            stripped = strip_table_code_fences(content)
            if parse_markdown_tables(stripped):
                self.chat.delete(start, end)
                self._insert_reply_tables(start, stripped)
                continue
            if MESSAGE_LINK.search(content):
                self.chat.delete(start, end)
                self._insert_reply(start, content)
        self.chat.tag_remove("pending_reply", "1.0", "end")

    def _insert_reply_tables(self, index, text):
        tables = parse_markdown_tables(text)
        lines = text.split("\n")
        self.chat.mark_set("reply_table", index)
        self.chat.mark_gravity("reply_table", "right")
        offset = 0
        for table in tables:
            before = "\n".join(lines[offset: table["start"]]).strip("\n")
            if before:
                self.chat.insert("reply_table", before + "\n")
            frame = MarkdownTableFrame(self.chat, table)
            self.chat.window_create("reply_table", window=frame, padx=2, pady=4)
            self.chat.insert("reply_table", "\n")
            offset = table["end"]
        tail = "\n".join(lines[offset:]).strip("\n")
        if tail:
            self.chat.insert("reply_table", tail + "\n")
        self.chat.mark_unset("reply_table")

    def _link_at(self, event):
        index = self.chat.index(f"@{event.x},{event.y}")
        box = self.chat.bbox(index)
        if box and box[0] <= event.x < box[0] + box[2] and box[1] <= event.y < box[1] + box[3]:
            return next((tag[7:] for tag in self.chat.tag_names(index) if tag.startswith("target:")), None)
        return None

    def _open_link(self, target, browser=False):
        try:
            open_message_link(target, browser)
        except (ValueError, OSError) as error:
            messagebox.showerror("打开链接失败", str(error), parent=self.root)

    def _link_menu(self, event):
        target = self._link_at(event)
        if not target:
            return
        menu = tk.Menu(self.chat, tearoff=False)
        menu.add_command(label="在浏览器中打开", command=lambda: self._open_link(target, True))
        if not target.lower().startswith(("http://", "https://")):
            menu.add_command(label="在文件管理器中显示", command=lambda: self._open_link(target))
        try:
            menu.tk_popup(event.x_root, event.y_root)
        finally:
            menu.grab_release()
        return "break"

    def _chat_reasoning_clicked(self, event: tk.Event):
        """Toggle a reasoning card when any point on one of its lines is clicked."""
        try:
            index = self.chat.index(f"@{event.x},{event.y}")
        except tk.TclError:
            return None
        target = self._link_at(event)
        if target:
            self._open_link(target)
            return "break"
        return self._toggle_reasoning_at_index(index, event)

    def _chat_reasoning_motion(self, event: tk.Event) -> None:
        try:
            self.chat.configure(cursor="hand2" if self._link_at(event) or self._reasoning_block_at(event) is not None else "")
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
        except OSError:
            pass
        self._refresh_selector_button()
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
        self.root.after(2000, self.refresh_update_info)

    def set_update_button(self, text):
        icon = "↻" if text == "检查更新" else "↓" if text.startswith("更新 v") else "⋯"
        self.update_hint.configure(text=text)
        self.update_button.configure(text=icon)

    def refresh_update_info(self, manual=False):
        if self.update_state in {"checking", "downloading"}:
            return
        try:
            if not self.update_button.winfo_exists():
                return
        except tk.TclError:
            return
        self.update_state = "checking"
        self.set_update_button("检查更新…")

        def worker():
            error = None
            try:
                info = latest_update(APP_BUILD)
            except (OSError, ValueError, urllib.error.URLError) as exc:
                info, error = None, str(exc)

            def apply_state():
                if self.update_state == "downloading" or not self.update_button.winfo_exists():
                    return
                self.update_state = "idle"
                self.update_info = info
                self.set_update_button(f"更新 v{info['version']}" if info else "检查更新")
                if manual or self.manual_check_pending:
                    if error:
                        messagebox.showerror("检查更新失败", error, parent=self.root)
                    elif info:
                        self.on_update_button()
                    else:
                        messagebox.showinfo("检查更新", f"已经是最新版本 · build{APP_BUILD}", parent=self.root)
                self.manual_check_pending = False

            self.root.after(0, apply_state)

        threading.Thread(target=worker, daemon=True).start()

    def on_update_button(self):
        if self.update_state == "checking":
            self.manual_check_pending = True
        if self.update_state != "idle":
            return
        info = self.update_info
        if not info:
            self.refresh_update_info(manual=True)
            return
        if not messagebox.askokcancel("发现新版本",
                                      f"检测到新版本 v{info['version']} · build{info['build']}（当前 build{APP_BUILD}）。\n"
                                      "将自动下载并安装，完成后重启筑手。", parent=self.root):
            return
        self.update_state = "downloading"
        self.set_update_button("下载 0%")
        threading.Thread(target=self._download_update, args=(info,), daemon=True).start()

    def _download_update(self, info):
        try:
            dest_dir = app_data_dir() / "updates"
            dest_dir.mkdir(parents=True, exist_ok=True)
            dest = dest_dir / info["name"]
            with urllib.request.urlopen(info["url"], timeout=60) as response, dest.open("wb") as out:
                total = int(response.headers.get("Content-Length") or 0)
                done = 0
                last_tick = 0.0
                while True:
                    chunk = response.read(1 << 20)
                    if not chunk:
                        break
                    out.write(chunk)
                    done += len(chunk)
                    if time.monotonic() - last_tick > 0.4:
                        last_tick = time.monotonic()
                        percent = round(done * 100 / total) if total else 0
                        self.root.after(0, lambda percent=percent: self.set_update_button(f"下载 {percent}%"))
            apply_update(dest)
        except Exception as exc:
            message = str(exc) or "网络错误"
            self.root.after(0, lambda: self._update_failed(message))
            return
        self.root.after(0, self._finish_update)

    def _update_failed(self, message):
        self.update_state = "idle"
        self.update_info = None
        self.set_update_button("检查更新")
        messagebox.showerror("更新失败", f"无法完成更新：{message}", parent=self.root)

    def _finish_update(self):
        self.set_update_button("重启中…")
        self.root.after(400, lambda: os._exit(0))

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
        ttk.Label(form, text="对话 API 站点").grid(row=0, column=0, sticky="w")
        origin_value = tk.StringVar(value=self.api_origin)
        origin_entry = ttk.Entry(form, textvariable=origin_value, width=54)
        origin_entry.grid(row=1, column=0, sticky="ew", pady=(4, 12))
        ttk.Label(form, text="API Key（保存在本机，仅当前用户可读写）" if IS_LINUX else "API Key（只保存在 Windows 凭据保护存储中）").grid(row=2, column=0, sticky="w")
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
        theme_background(dialog, form, buttons)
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
                messagebox.showerror("保存失败", "无法保存本机 API Key。", parent=dialog)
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
            self._refresh_selector_button()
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

    def _selector_button_text(self) -> str:
        model = MODEL_LABELS.get(self.selected_model, self.selected_model)
        effort = REASONING_LABELS.get(self.selected_reasoning_effort, REASONING_LABELS[DEFAULT_REASONING_EFFORT])
        return f"{model}  ·  {effort}  ▾"

    def _refresh_selector_button(self) -> None:
        if hasattr(self, "model_combo"):
            self.model_combo.configure(text=self._selector_button_text())

    def _close_model_selector(self) -> None:
        popup, self.selector_popup = self.selector_popup, None
        if popup is not None:
            try:
                popup.destroy()
            except tk.TclError:
                pass

    def show_model_selector(self) -> None:
        if self.selector_popup is not None and self.selector_popup.winfo_exists():
            self._close_model_selector()
            return
        popup = tk.Toplevel(self.root)
        self.selector_popup = popup
        popup.withdraw()
        popup.overrideredirect(True)
        popup.configure(bg="#3b3d40")
        popup.attributes("-topmost", True)

        panel = tk.Frame(popup, bg=MENU_BG, bd=0, highlightthickness=1, highlightbackground="#3b3d40")
        panel.pack(fill="both", expand=True, padx=1, pady=1)
        tk.Label(panel, text="选择模型", bg=MENU_BG, fg="#9da0a5",
                 font=(UI_FONT, 9, "bold"), anchor="w").pack(fill="x", padx=14, pady=(12, 5))

        def choose_model(model_id: str) -> None:
            self.selected_model = model_id
            self.model_var.set(MODEL_LABELS.get(model_id, model_id))
            self.model_changed()
            self._close_model_selector()

        def add_model_row(model_id: str, label: str) -> None:
            active = model_id == self.selected_model
            row = tk.Frame(panel, bg=MENU_BG, cursor="hand2")
            row.pack(fill="x", padx=7, pady=1)
            copy = tk.Frame(row, bg=MENU_BG)
            copy.pack(side="left", fill="x", expand=True, padx=(8, 0), pady=6)
            title = tk.Label(copy, text=label, bg=MENU_BG, fg="#f0f0f0",
                             font=(UI_FONT, 10), anchor="w")
            title.pack(fill="x")
            subtitle = tk.Label(copy, text=MODEL_DESCRIPTIONS.get(model_id, "自定义模型"),
                                bg=MENU_BG, fg="#9da0a5", font=(UI_FONT, 9), anchor="w")
            subtitle.pack(fill="x", pady=(1, 0))
            mark = tk.Label(row, text="✓" if active else "", bg=MENU_BG, fg="#69a9ff",
                            font=(UI_FONT, 12), padx=10)
            mark.pack(side="right")
            widgets = (row, copy, title, subtitle, mark)
            for widget in widgets:
                widget.bind("<Button-1>", lambda _event, value=model_id: choose_model(value))
                widget.bind("<Enter>", lambda _event, items=widgets: [item.configure(bg="#303338") for item in items])
                widget.bind("<Leave>", lambda _event, items=widgets: [item.configure(bg=MENU_BG) for item in items])

        options = list(MODEL_OPTIONS)
        if self.selected_model not in MODEL_LABELS:
            options.insert(0, (self.selected_model, self.selected_model))
        for model_id, label in options:
            add_model_row(model_id, label)

        tk.Frame(panel, bg="#3b3d40", height=1).pack(fill="x", padx=12, pady=(7, 9))
        tk.Label(panel, text="推理强度", bg=MENU_BG, fg="#9da0a5",
                 font=(UI_FONT, 9, "bold"), anchor="w").pack(fill="x", padx=14, pady=(0, 3))
        tk.Label(panel, text="强度越高，分析更充分，也会增加等待时间和用量。",
                 bg=MENU_BG, fg="#8b8e93", font=(UI_FONT, 8), anchor="w",
                 wraplength=286, justify="left").pack(fill="x", padx=14, pady=(0, 5))

        for effort_id, label in REASONING_OPTIONS:
            selected = effort_id == self.selected_reasoning_effort
            row = tk.Frame(panel, bg=MENU_BG, cursor="hand2")
            row.pack(fill="x", padx=7, pady=1)
            title = tk.Label(row, text=label, bg=MENU_BG, fg="#f0f0f0",
                             font=(UI_FONT, 9), anchor="w")
            title.pack(side="left", padx=(9, 0), pady=5)
            if effort_id == "medium":
                badge = tk.Label(row, text="推荐", bg="#34363a", fg="#bfc2c7",
                                 font=(UI_FONT, 8), padx=5, pady=1)
                badge.pack(side="left", padx=7)
            mark = tk.Label(row, text="✓" if selected else "", bg=MENU_BG, fg="#69a9ff",
                            font=(UI_FONT, 11), padx=10)
            mark.pack(side="right")

            def choose_effort(value: str = effort_id) -> None:
                self.selected_reasoning_effort = value
                self.reasoning_var.set(REASONING_LABELS[value])
                self.reasoning_changed()
                self._close_model_selector()

            for widget in (row, title, mark):
                widget.bind("<Button-1>", lambda _event, action=choose_effort: action())
            if effort_id == "medium":
                badge.bind("<Button-1>", lambda _event, action=choose_effort: action())

        popup.bind("<Escape>", lambda _event: self._close_model_selector())
        def close_unfocused_selector(target):
            if self.selector_popup is not target:
                return
            focused = target.focus_get()
            if focused is None or focused.winfo_toplevel() is not target:
                self._close_model_selector()
        popup.bind("<FocusOut>", lambda _event, target=popup: target.after_idle(
            lambda: close_unfocused_selector(target) if IS_LINUX else (
                self._close_model_selector() if self.selector_popup is target else None)))
        theme_background(popup, panel)
        popup.update_idletasks()
        width, height = max(310, popup.winfo_reqwidth()), popup.winfo_reqheight()
        x = self.model_combo.winfo_rootx() + self.model_combo.winfo_width() - width
        x = min(max(8, x), popup.winfo_screenwidth() - width - 8)
        y = self.model_combo.winfo_rooty() - height - 8
        if y < 8:
            y = self.model_combo.winfo_rooty() + self.model_combo.winfo_height() + 8
        popup.geometry(f"{width}x{height}+{x}+{y}")
        popup.deiconify()
        popup.lift()
        popup.focus_force()

    def model_changed(self, _event: tk.Event | None = None) -> None:
        self.selected_model = MODEL_BY_LABEL.get(self.model_var.get(), self.selected_model)
        self._refresh_selector_button()
        try:
            self.model_settings_path.write_text(self.selected_model, encoding="utf-8")
        except OSError:
            pass
        self.inline_event("已切换模型", MODEL_LABELS.get(self.selected_model, self.selected_model))

    def reasoning_changed(self, _event: tk.Event | None = None) -> None:
        self.selected_reasoning_effort = REASONING_BY_LABEL.get(self.reasoning_var.get(), self.selected_reasoning_effort)
        self._refresh_selector_button()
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
            if not messagebox.askyesno("开启完全访问？", "Agent 可直接执行命令、联网和读写当前账户可访问的文件（包括项目之外），不再逐次确认。系统管理员权限仍受操作系统限制。", parent=self.root):
                self.permission_var.set(EXECUTION_MODES[self.execution_mode])
                return
        self.execution_mode = next_mode
        try:
            self.execution_settings_path.write_text(next_mode, encoding="utf-8")
        except OSError:
            pass
        self.inline_event("执行权限：" + EXECUTION_MODES[next_mode], "下一轮生效")

    def _paste_linux_clipboard(self) -> str:
        # Clipboard owners (especially remote desktop bridges) can stop
        # responding. Never wait for them in Tk's event thread.
        if getattr(self, "clipboard_read_pending", False):
            return "break"
        self.clipboard_read_pending = True
        result = queue.Queue()

        def read():
            try:
                def fetch(target):
                    return subprocess.run(
                        ["xclip", "-selection", "clipboard", "-t", target, "-o"],
                        capture_output=True, timeout=2, check=True).stdout
                targets = fetch("TARGETS").decode("utf-8", errors="replace").splitlines()
                if "image/png" in targets:
                    result.put(("image", fetch("image/png")))
                else:
                    target = next((value for value in ("UTF8_STRING", "text/plain;charset=utf-8", "STRING")
                                   if value in targets), None)
                    result.put(("text", fetch(target).decode("utf-8", errors="replace")) if target
                               else ("text", ""))
            except subprocess.TimeoutExpired:
                result.put(("error", "剪贴板读取超时。请重新复制后再粘贴，或用 + 添加图片文件。"))
            except (OSError, subprocess.CalledProcessError):
                result.put(("error", "无法读取剪贴板。请重新复制，或用 + 添加文件。"))

        def finish():
            if self.closed:
                self.clipboard_read_pending = False
                return
            try:
                kind, value = result.get_nowait()
            except queue.Empty:
                self.root.after(50, finish)
                return
            self.clipboard_read_pending = False
            try:
                if kind == "image":
                    from PIL import Image
                    from io import BytesIO
                    directory = app_data_dir() / "Attachments"
                    directory.mkdir(parents=True, exist_ok=True)
                    path = directory / f"clipboard-{uuid.uuid4().hex}.png"
                    with Image.open(BytesIO(value)) as content:
                        content.save(path, "PNG")
                    self.add_attachments([path])
                elif kind == "text" and value:
                    if self.input.tag_ranges("sel"):
                        self.input.delete("sel.first", "sel.last")
                    self.input.insert("insert", value)
                    self.input.see("insert")
                elif kind == "error":
                    self.inline_event("粘贴未完成", value, True)
            except Exception as exc:
                self.inline_event("无法粘贴", str(exc), True)

        threading.Thread(target=read, daemon=True).start()
        self.root.after(50, finish)
        return "break"

    def paste_clipboard(self, _event: tk.Event | None = None) -> str | None:
        if IS_LINUX:
            return self._paste_linux_clipboard()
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
        try:
            menu.tk_popup(x, max(0, y))
        finally:
            menu.grab_release()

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
        direction = -1 if (getattr(event, "num", None) == 4 or event.delta > 0) else 1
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
            preview = tk.Label(card, text="", bg="#161719", fg="#b8c7da", font=(UI_FONT, 15, "bold"), anchor="center")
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
            name = tk.Label(card, text=path.name or str(path), bg="#161719", fg="#eeeeee", font=(UI_FONT, 9), anchor="w")
            name.place(x=8, y=51, width=116, height=17)
            name.bind("<Enter>", lambda _event, label=name, value=str(path): label.configure(text=value))
            name.bind("<Leave>", lambda _event, label=name, value=path.name or str(path): label.configure(text=value))
            remove = tk.Button(card, text="×", command=lambda value=path: self.remove_attachment(value), bg=FIELD_BG, fg="#d5d5d5", activebackground="#44474c", activeforeground="#ffffff", relief="flat", bd=0, font=(UI_FONT, 10), cursor="hand2")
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
        self.project_button.configure(text=self._project_button_text())
        self.title_label.configure(text=self.workspace.name or "项目会话")
        self.new_task(keep_workspace=True)

    def new_task(self, keep_workspace: bool = False) -> None:
        if self.busy or self.pending_direction_queue or self.client.retrying or self.deleting_history_ids:
            self.open_task_window(self.workspace if keep_workspace else None)
            return
        self.client.stop()
        if not keep_workspace:
            self.workspace = None
            self.project_button.configure(text=self._project_button_text())
            self.title_label.configure(text="通用会话")
        self.clear_chat()
        self.start_server()

    def clear_chat(self) -> None:
        if getattr(self, "image_editor", None) is not None:
            self.image_editor.close()
        self.output_follow.clear()
        self.client.clear_user_questions()
        self._set_retry_widget()
        self.chat.mark_unset("retry_start", "retry_slot")
        self._cancel_processing_timer()
        self.stop_marquee()
        for button in self.image_buttons:
            button.destroy()
        self.image_buttons.clear()
        self.chat_image_photos.clear()
        self.chat.configure(state="normal")
        self.chat.delete("1.0", "end")
        for child in list(self.chat.winfo_children()):
            if isinstance(child, MarkdownTableFrame):
                child.destroy()
        for tag in self.chat.tag_names():
            if tag.startswith("target:"):
                self.chat.tag_delete(tag)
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
        self.active_image_edits.clear()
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
        display = content or ("请查看图片。" if any(path.suffix.lower() in {".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp"} for path in self.attachments) else "请查看附件。")
        image_paths = [path for path in self.attachments if path.suffix.lower() in {".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp"}]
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
            for image_path in image_paths:
                self.append_inline_image(image_path)
            self.clear_attachments()
            self.busy = True
            self.permission_combo.configure(state="disabled")
            self.send_button.grid_remove()
            self.stop_button.grid()
            self.stop_button.configure(state="normal")
            self.client.send_turn(inputs)

    def queue_pending_direction(self, inputs: list[dict[str, object]], display: str, edit=None) -> None:
        self.pending_direction_queue.append({"id": uuid.uuid4().hex, "inputs": inputs, "display": display, "edit": edit})
        self._refresh_pending_direction()
        if edit is None:
            self.clear_attachments()

    @property
    def pending_direction_inputs(self) -> list[dict[str, object]] | None:
        """Compatibility view used by the packaged self-test and older helpers."""
        return self.pending_direction_queue[0]["inputs"] if self.pending_direction_queue else None

    def _scroll_pending_queue(self, event):
        if getattr(event, "num", None) in (4, 5) or event.delta:
            self.pending_canvas.yview_scroll(-1 if (getattr(event, "num", None) == 4 or event.delta > 0) else 1, "units")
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
            row = tk.Frame(self.pending_rows, bg=PANEL_BG, height=36)
            row.pack(fill="x")
            row.pack_propagate(False)
            remove = tk.Button(row, text="×", width=3, relief="flat", bd=0, bg=PANEL_BG, fg="#aaaaaa",
                               activebackground="#303030", activeforeground="white",
                               command=lambda key=item["id"]: self.remove_pending_direction(key))
            remove.pack(side="right", padx=(5, 0))
            preview = single_line(str(item["display"]))
            label = tk.Label(row, text=f"{index}. {preview[:90]}" + ("…" if len(preview) > 90 else ""),
                             width=1, anchor="w", bg=PANEL_BG, fg="#e4e4e4")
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
        if queued.get("edit") is not None:
            self.active_image_edits.add(queued["edit"])
        self.append_chat("你", queued["display"], "user")
        for part in queued["inputs"][1:]:
            if part.get("type") == "localImage" and part.get("path"):
                self.append_inline_image(Path(str(part["path"])))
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

    def _cancel_output_follow(self, widget) -> None:
        self.output_follow.pop(widget, None)

    def _scroll_output(self, widget, *args) -> None:
        self._cancel_output_follow(widget)
        widget.yview(*args)

    def _follow_output(self, widget) -> None:
        if widget not in self.output_follow:
            self.output_follow[widget] = widget.yview()[1] >= 1.0
        if not self.output_scroll_scheduled:
            self.output_scroll_scheduled = True
            self.root.after_idle(self._flush_output_scroll)

    def _flush_output_scroll(self) -> None:
        self.output_scroll_scheduled = False
        targets, self.output_follow = self.output_follow, {}
        for widget, follow in targets.items():
            if follow:
                widget.yview_moveto(1.0)

    def append_chat(self, role: str, content: str, tag: str) -> None:
        self._follow_output(self.chat)
        if tag == "user":
            self._set_retry_widget()
            self.retry_prefix = (self.events.size(), len(self.image_buttons), len(self.reasoning_blocks))
            self.chat.mark_set("retry_start", "end-1c")
            self.chat.mark_gravity("retry_start", "left")
        self.chat.configure(state="normal")
        display_role = "AI筑手" if tag == "agent" and role == "Agent" else role
        self.chat.insert("end", f"{display_role}\n", tag)
        if tag == "agent":
            stripped = strip_table_code_fences(content)
            if parse_markdown_tables(stripped):
                self._insert_reply_tables("end-1c", stripped + "\n")
            else:
                self._insert_reply("end-1c", content + "\n")
        else:
            self.chat.insert("end", content + "\n")
        if tag == "user":
            self.chat.mark_set("retry_slot", "end-1c")
            self.chat.mark_gravity("retry_slot", "left")
        self.chat.insert("end", "\n")
        self.chat.configure(state="disabled")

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
                         bg="#262626", fg="#e8e8e8", insertbackground="#e8e8e8", font=(UI_FONT, 11))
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
        self._cancel_output_follow(self.chat)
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
            self._cancel_output_follow(self.chat)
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
        display = str(inputs[0]["text"])
        self.append_chat("你", display, "user")
        for part in inputs[1:]:
            if part.get("type") == "localImage" and part.get("path"):
                self.append_inline_image(Path(str(part["path"])))
        self.permission_combo.configure(state="disabled")
        self.send_button.grid_remove()
        self.stop_button.configure(state="normal")
        self.stop_button.grid()
        self.client.send_turn(inputs)

    def inline_event(self, title: str, detail: str = "", error: bool = False) -> None:
        prefix = "×" if error else "✓"
        text = f"{prefix} {title}" + (f" · {detail}" if detail else "")
        self._follow_output(self.events)
        self._follow_output(self.chat)
        self.events.insert("end", text)
        self.chat.configure(state="normal")
        last_character = self.chat.get("end-2c", "end-1c")
        if last_character and last_character != "\n":
            self.chat.insert("end", "\n\n")
        self.chat.insert("end", text + "\n", "event")
        self.chat.configure(state="disabled")
        self.current_assistant = False
        self.activity_row = None
        self.activity_title = ""

    def activity_update(self, title: str, detail: str = "") -> None:
        # Only the tail is displayed in the activity feed.
        lines = detail[-512:].rstrip().splitlines()
        summary = single_line(lines[-1]) if lines else ""
        if len(summary) > 140:
            summary = "…" + summary[-139:]
        text = f"• {title}" + (f" · {summary}" if summary else "")
        if self.activity_row is None or self.activity_title != title or self.activity_row >= self.events.size():
            self._follow_output(self.events)
            self.events.insert("end", text)
            self.activity_row = self.events.size() - 1
            self.activity_title = title
        elif self.events.get(self.activity_row) != text:
            self.events.delete(self.activity_row)
            self.events.insert(self.activity_row, text)

    def command_update(self, item_id: str, command: str, output: str, completed: bool) -> None:
        detail = "$ " + command
        if output:
            detail += "\n\n执行输出：\n" + output
        if completed:
            detail += "\n\n命令已结束"
        index = self.command_row_ids.get(item_id)
        new_row = index is None or index >= self.events.size()
        if new_row or completed:
            preview = single_line(command[:512])
            if len(preview) > 120:
                preview = preview[:117] + "…"
            disclosure = "▾" if index is not None and self.expanded_command_index == index else "›"
            summary = f"{disclosure} • 执行命令 · {preview}" + (" · 已结束" if completed else "")
            if new_row:
                self._follow_output(self.events)
                self.events.insert("end", summary)
                index = self.events.size() - 1
                self.command_row_ids[item_id] = index
            else:
                self.events.delete(index)
                self.events.insert(index, summary)
        previous = self.command_details.get(index)
        self.command_details[index] = detail
        if self.expanded_command_index == index and previous != detail:
            if previous is not None and detail.startswith(previous):
                self._follow_output(self.command_detail_text)
                self.command_detail_text.configure(state="normal")
                self.command_detail_text.insert("end", detail[len(previous):])
                self.command_detail_text.configure(state="disabled")
            else:
                top = self.command_detail_text.index("@0,0")
                follow = self.command_detail_text.yview()[1] >= 1.0
                self._set_command_detail_text(detail)
                if follow:
                    self.command_detail_text.see("end")
                else:
                    self.command_detail_text.yview(top)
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
        self._cancel_output_follow(self.command_detail_text)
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
        self.active_image_edits.clear()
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
        self.active_image_edits.clear()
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
        self._follow_output(self.chat)
        self.chat.configure(state="normal")
        self.chat.insert("end", processing_time_text(duration) + "\n", "duration")
        self.chat.insert("end", "─" * 70 + "\n", "duration_separator")
        self.chat.configure(state="disabled")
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
        self._follow_output(self.chat)
        self.finish_reasoning()
        self.chat.configure(state="normal")
        if not self.current_assistant:
            last_character = self.chat.get("end-2c", "end-1c")
            if last_character and last_character != "\n":
                self.chat.insert("end", "\n\n")
            self.chat.insert("end", "AI筑手\n", "agent")
            self.current_assistant = True
        self.chat.insert("end", delta, ("pending_reply",))
        self.chat.configure(state="disabled")

    def reasoning_delta(self, delta: str) -> None:
        if self.busy:
            self.server_status("执行中", "orange")
        block = self.reasoning_current_block
        if block is None or bool(block["finished"]) or block["expanded"]:
            self._follow_output(self.chat)
            self.chat.configure(state="normal")
            if block is None or bool(block["finished"]):
                block = self._new_reasoning_block()
            if block["expanded"]:
                self.chat.insert(block["end"], delta, "reasoning_detail")
            self.chat.configure(state="disabled")
        block["chunks"].append(delta)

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
        summary = ""
        if block["finished"]:
            fragments = []
            remaining = 512
            for chunk in block["chunks"]:
                fragments.append(chunk[:remaining])
                remaining -= len(fragments[-1])
                if remaining == 0:
                    break
            summary = single_line("".join(fragments))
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
        self._follow_output(self.chat)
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
        self._finish_reply_links()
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
                header = tk.Frame(self.history_rows, bg=GROUP_BG)
                header.grid_columnconfigure(0, weight=1)
                label = tk.Label(header, fg="#e4e4e4", bg=GROUP_BG, anchor="w", padx=8,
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
                         highlightthickness=0, cursor="hand2", bg=ROW_BG, fg="#d6d6d6",
                         activebackground="#414141", activeforeground="#ffffff",
                         font=self.history_font, padx=6, pady=5)

    def _scroll_history(self, event: tk.Event) -> str:
        if getattr(event, "num", None) in (4, 5) or event.delta:
            steps = max(1, abs(event.delta) // 120)
            self.history_list.yview_scroll((-3 if (getattr(event, "num", None) == 4 or event.delta > 0) else 3) * steps, "units")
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
            color = "#3b3b3b" if key == active_path else GROUP_BG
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
            self.project_button.configure(text=self._project_button_text())
            self.title_label.configure(text=single_line(text_value(thread.get("preview")) or self.workspace.name))
        else:
            self.workspace = None
            self.project_button.configure(text=self._project_button_text())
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
                        if isinstance(content, list):
                            for part in content:
                                if not isinstance(part, dict) or part.get("type") != "localImage":
                                    continue
                                path = local_image_path(text_value(part.get("path")) or "", Path(cwd or self.client.workspace))
                                if path:
                                    self.append_inline_image(path)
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
        self.inline_event("图片已显示", "")
        self.append_inline_image(path)

    def append_inline_image(self, path: Path) -> None:
        """Show an image thumbnail in the conversation; click it for the full preview."""
        if not path.is_file():
            return
        try:
            from PIL import Image, ImageTk
            with Image.open(path) as original:
                thumbnail = original.copy()
                thumbnail.thumbnail((520, 340))
                photo = ImageTk.PhotoImage(thumbnail, master=self.root)
        except (OSError, ValueError, Exception):
            button = tk.Button(self.chat, text="查看图片", command=lambda: self.show_image(path),
                               bg="#333333", fg="#dddddd", relief="flat")
            button.bind("<Button-3>", lambda _event, value=path: self.image_context_menu(_event, value))
            self.image_buttons.append(button)
            self.chat.configure(state="normal")
            self.chat.window_create("end", window=button, padx=8, pady=4)
            self.chat.insert("end", "\n")
            self.chat.configure(state="disabled")
            return
        self.chat_image_photos.append(photo)
        image = tk.Label(self.chat, image=photo, cursor="hand2", bg=COMPOSER_BG, bd=0)
        image.bind("<Button-1>", lambda _event, value=path: self.show_image(value))
        image.bind("<Button-3>", lambda _event, value=path: self.image_context_menu(_event, value))
        button = tk.Button(self.chat, text="查看图片", command=lambda: self.show_image(path),
                           bg="#333333", fg="#dddddd", relief="flat", padx=10, pady=2)
        button.bind("<Button-3>", lambda _event, value=path: self.image_context_menu(_event, value))
        self.image_buttons.append(button)
        self.chat.configure(state="normal")
        self.chat.window_create("end", window=image, padx=8, pady=4)
        self.chat.insert("end", "\n")
        self.chat.window_create("end", window=button, padx=8, pady=2)
        self.chat.configure(state="disabled")

    def image_context_menu(self, event, path: Path) -> None:
        menu = self._image_context_menu(path)
        try:
            menu.tk_popup(event.x_root, event.y_root)
        finally:
            menu.grab_release()

    def _image_context_menu(self, path: Path) -> tk.Menu:
        menu = tk.Menu(self.chat, tearoff=False, bg=MENU_BG, fg="#eeeeee",
                       activebackground="#3b3b3b", activeforeground="#ffffff")
        menu.add_command(label="复制图片", command=lambda: self.copy_image_file(path))
        menu.add_command(label="查看图片", command=lambda: self.show_image(path))
        menu.add_command(label="在文件管理器中显示", command=lambda: reveal_in_file_manager(path))
        menu.add_command(label="另存为…", command=lambda: self.save_image_file_as(path))
        return menu

    def copy_image_file(self, path: Path) -> None:
        if copy_image_file_to_clipboard(path):
            self.inline_event("图片已复制", path.name)
        else:
            self.inline_event("复制图片失败", path.name, True)

    def save_image_file_as(self, path: Path) -> None:
        target = filedialog.asksaveasfilename(
            title="另存为图片", parent=self.root,
            initialfile=path.name, defaultextension=path.suffix or ".png",
            filetypes=[("图片", "*" + (path.suffix or ".png")), ("所有文件", "*.*")])
        if not target:
            return
        target_path = Path(target)
        try:
            if target_path != path:
                shutil.copyfile(path, target_path)
        except OSError as error:
            self.inline_event("保存图片失败", str(error), True)
            return
        self.inline_event("图片已另存", target_path.name)

    def show_image(self, path: Path) -> None:
        if self.image_editor is not None:
            self.image_editor.close()
        self.image_editor = ImageEditor(self, path)

    def image_edit_status(self, edit):
        if edit in self.active_image_edits:
            return "相同的图片修改正在处理，请等待本轮结束。"
        if any(item.get("edit") == edit for item in self.pending_direction_queue):
            return "相同的图片修改已在待发送队列中。"
        return None

    def submit_image_edit(self, args, edit) -> str:
        message = self.image_edit_status(edit)
        if message:
            return message
        if (self.client.retrying or self._history_is_deleting(self.client.thread_id)
                or not self.busy and not self.client.can_send_turn):
            return "请等待会话连接就绪后重试。"
        text = "[筑手图片编辑] 请立即调用 generate_image，严格使用以下参数，不要更改原图或遮罩路径；若旧会话schema没有这些字段，把以下完整JSON字符串放入prompt参数，客户端会解析：\n" + json.dumps(args,ensure_ascii=False)
        inputs = [{"type": "text", "text": text}]
        display = "图片修改：" + args["prompt"]
        self.queue_pending_direction(inputs, display, edit)
        if not self.busy:
            self.apply_pending_direction()
        return "修改要求已发送，结果将在对话中显示。" if edit in self.active_image_edits else "修改要求已加入待发送队列。"

    def preview_image(self, path: Path) -> None:
        if self.image_preview and self.image_preview.window.winfo_exists():
            self.image_preview.close()
        self.image_preview = ImagePreview(self.window, path)

    def server_status(self, text: str, color: str) -> None:
        state = (text, color)
        if state == self.status_state:
            return
        self.status_state = state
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
            self._cancel_output_follow(self.chat)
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
    options = {"className": "Zhushou"} if IS_LINUX else {}
    root = TkinterDnD.Tk(**options) if TkinterDnD is not None else tk.Tk(**options)
    if IS_LINUX:
        icon = Path(__file__).parent / "icon.png"
        if icon.exists():
            root._zhushou_icon = tk.PhotoImage(file=str(icon))
            root.iconphoto(True, root._zhushou_icon)
        # Text/Listbox classes already handle X11 wheels. Other widgets,
        # including dynamically created history rows, use our wheel handlers.
        def wheel(event):
            if event.widget.winfo_class() in {"Text", "Listbox"}:
                return
            shifted = bool(event.state & 1)
            event.widget.event_generate("<Shift-MouseWheel>" if shifted else "<MouseWheel>",
                                        delta=120 if event.num == 4 else -120)
            return "break"
        root.bind_all("<Button-4>", wheel)
        root.bind_all("<Button-5>", wheel)
    CodexGLMWindow(root)
    root.mainloop()


if __name__ == "__main__":
    main()
