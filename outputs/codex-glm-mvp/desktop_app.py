#!/usr/bin/env python3
"""Native desktop UI for the local GLM coding agent."""

from __future__ import annotations

import os
import threading
import tkinter as tk
from pathlib import Path
from tkinter import filedialog, messagebox, ttk
from tkinter.scrolledtext import ScrolledText

from app import API_URL, MODEL, run_agent


class CodePilotDesktop:
    def __init__(self, root: tk.Tk) -> None:
        self.root = root
        self.root.title("CodePilot · GLM Coding Agent")
        self.root.geometry("1360x860")
        self.root.minsize(980, 650)
        self.root.configure(bg="#0d1117")
        self.project: Path | None = None
        self.messages: list[dict[str, str]] = []
        self.running = False
        self.stream_started = False
        self.stream_segment_open = False
        self.pending_tools: dict[str, int] = {}

        self.project_var = tk.StringVar(value="尚未选择项目")
        self.status_var = tk.StringVar(value="本地 Agent 已就绪")
        self.auto_approve_var = tk.BooleanVar(value=False)
        self.model_var = tk.StringVar(value=f"模型：{MODEL}")

        self._configure_style()
        self._build_layout()

    def _configure_style(self) -> None:
        style = ttk.Style()
        try:
            style.theme_use("clam")
        except tk.TclError:
            pass
        style.configure("App.TFrame", background="#0d1117")
        style.configure("Panel.TFrame", background="#141a22")
        style.configure("Header.TLabel", background="#10151d", foreground="#e6edf3", font=("SF Pro Display", 15, "bold"))
        style.configure("Muted.TLabel", background="#141a22", foreground="#8b98a9", font=("SF Pro Text", 11))
        style.configure("Status.TLabel", background="#141a22", foreground="#8b98a9", font=("SF Pro Text", 11))
        style.configure("Primary.TButton", padding=(14, 8), background="#58a6ff", foreground="#07111e")
        style.map("Primary.TButton", background=[("active", "#79bbff"), ("disabled", "#35485d")])
        style.configure("Secondary.TButton", padding=(10, 7), background="#1b2330", foreground="#e6edf3")
        style.map("Secondary.TButton", background=[("active", "#293342")])
        style.configure("TCheckbutton", background="#10151d", foreground="#8b98a9")

    def _build_layout(self) -> None:
        self.root.grid_rowconfigure(0, weight=1)
        self.root.grid_columnconfigure(1, weight=1)
        self.root.grid_columnconfigure(2, weight=0)

        sidebar = ttk.Frame(self.root, style="Panel.TFrame", padding=18)
        sidebar.grid(row=0, column=0, sticky="nsew")
        sidebar.grid_rowconfigure(5, weight=1)

        brand = tk.Label(sidebar, text=">_  CodePilot", bg="#141a22", fg="#e6edf3", font=("SF Pro Display", 17, "bold"))
        brand.grid(row=0, column=0, sticky="w", pady=(0, 26))
        tk.Label(sidebar, text="当前项目", bg="#141a22", fg="#8b98a9", font=("SF Pro Text", 10, "bold")).grid(row=1, column=0, sticky="w")
        ttk.Button(sidebar, text="选择项目文件夹…", command=self.choose_project, style="Secondary.TButton").grid(row=2, column=0, sticky="ew", pady=(8, 10))
        tk.Label(sidebar, textvariable=self.project_var, bg="#141a22", fg="#8b98a9", justify="left", wraplength=215, anchor="w", font=("SF Pro Text", 10)).grid(row=3, column=0, sticky="ew")
        tk.Label(sidebar, text="●  本地 Agent", bg="#141a22", fg="#3fb950", font=("SF Pro Text", 11)).grid(row=4, column=0, sticky="sw", pady=(20, 0))
        tk.Label(sidebar, text="选择的文件夹是 Agent 的工作区。\n不会自动扫描工作区之外的文件。", bg="#141a22", fg="#667487", justify="left", font=("SF Pro Text", 10)).grid(row=6, column=0, sticky="sw", pady=(10, 0))

        center = ttk.Frame(self.root, style="App.TFrame")
        center.grid(row=0, column=1, sticky="nsew")
        center.grid_rowconfigure(1, weight=1)
        center.grid_columnconfigure(0, weight=1)

        header = tk.Frame(center, bg="#10151d", padx=22, pady=14)
        header.grid(row=0, column=0, sticky="ew")
        header.grid_columnconfigure(0, weight=1)
        tk.Label(header, textvariable=self.project_var, bg="#10151d", fg="#e6edf3", anchor="w", font=("SF Pro Display", 14, "bold")).grid(row=0, column=0, sticky="w")
        tk.Label(header, textvariable=self.model_var, bg="#10151d", fg="#8b98a9", anchor="w", font=("SF Pro Text", 10)).grid(row=1, column=0, sticky="w", pady=(2, 0))
        ttk.Checkbutton(header, text="允许自动修改文件并执行命令", variable=self.auto_approve_var).grid(row=0, column=1, rowspan=2, padx=(12, 0))
        ttk.Button(header, text="清空会话", command=self.clear_chat, style="Secondary.TButton").grid(row=0, column=2, rowspan=2, padx=(12, 0))

        self.chat = ScrolledText(center, wrap="word", undo=False, state="disabled", bg="#10151d", fg="#e6edf3", insertbackground="#e6edf3", relief="flat", borderwidth=0, padx=25, pady=24, font=("SF Pro Text", 12))
        self.chat.grid(row=1, column=0, sticky="nsew")
        self.chat.tag_configure("user_name", foreground="#79bbff", font=("SF Pro Text", 11, "bold"), spacing1=14)
        self.chat.tag_configure("assistant_name", foreground="#9be9a8", font=("SF Pro Text", 11, "bold"), spacing1=14)
        self.chat.tag_configure("system", foreground="#8b98a9", font=("SF Pro Text", 11, "italic"), spacing1=10)
        self.chat.tag_configure("progress", foreground="#8b98a9", font=("SF Pro Text", 10), lmargin1=18, lmargin2=18, spacing1=6, spacing3=6)
        self.chat.tag_configure("body", foreground="#e6edf3", lmargin1=0, lmargin2=0, spacing3=12)
        self.append_chat("system", "选择一个项目文件夹，然后描述你想完成的任务。Agent 会先读取项目，再按需修改代码并验证。")

        composer = tk.Frame(center, bg="#10151d", padx=22, pady=14)
        composer.grid(row=2, column=0, sticky="ew")
        composer.grid_columnconfigure(0, weight=1)
        self.input = tk.Text(composer, height=4, wrap="word", bg="#141a22", fg="#e6edf3", insertbackground="#e6edf3", relief="solid", bd=1, highlightthickness=1, highlightbackground="#293342", highlightcolor="#58a6ff", font=("SF Pro Text", 12), padx=10, pady=9)
        self.input.grid(row=0, column=0, sticky="ew")
        self.input.bind("<Return>", self._handle_return)
        self.send_button = ttk.Button(composer, text="发送", command=self.send_message, style="Primary.TButton")
        self.send_button.grid(row=0, column=1, sticky="s", padx=(10, 0), ipadx=7, ipady=7)
        tk.Label(composer, text="Enter 发送 · Shift + Enter 换行 · 修改和命令权限默认关闭", bg="#10151d", fg="#667487", anchor="w", font=("SF Pro Text", 9)).grid(row=1, column=0, columnspan=2, sticky="w", pady=(7, 0))

        inspector = ttk.Frame(self.root, style="Panel.TFrame", padding=16)
        inspector.grid(row=0, column=2, sticky="nsew")
        inspector.grid_rowconfigure(1, weight=1)
        inspector.grid_rowconfigure(3, weight=1)
        inspector.grid_columnconfigure(0, weight=1)
        tk.Label(inspector, text="本轮工作", bg="#141a22", fg="#e6edf3", anchor="w", font=("SF Pro Text", 12, "bold")).grid(row=0, column=0, sticky="ew")
        self.events = tk.Listbox(inspector, bg="#1b2330", fg="#c9d5e1", relief="flat", highlightthickness=0, activestyle="none", font=("SF Mono", 10))
        self.events.grid(row=1, column=0, sticky="nsew", pady=(8, 20))
        tk.Label(inspector, text="已修改文件", bg="#141a22", fg="#e6edf3", anchor="w", font=("SF Pro Text", 12, "bold")).grid(row=2, column=0, sticky="ew")
        self.changed = tk.Listbox(inspector, bg="#1b2330", fg="#9be9a8", relief="flat", highlightthickness=0, activestyle="none", font=("SF Mono", 10))
        self.changed.grid(row=3, column=0, sticky="nsew", pady=(8, 0))
        tk.Label(inspector, textvariable=self.status_var, bg="#141a22", fg="#8b98a9", anchor="w", justify="left", wraplength=260, font=("SF Pro Text", 10)).grid(row=4, column=0, sticky="sw", pady=(14, 0))

    def _handle_return(self, event: tk.Event) -> str:
        if event.state & 0x0001:
            return ""  # Shift+Enter inserts a newline.
        self.send_message()
        return "break"

    def append_chat(self, role: str, content: str) -> None:
        self.chat.configure(state="normal")
        if role == "user":
            self.chat.insert("end", "你\n", "user_name")
        elif role == "assistant":
            self.chat.insert("end", "GLM Agent\n", "assistant_name")
        else:
            self.chat.insert("end", "CodePilot\n", "system")
        self.chat.insert("end", content + "\n\n", "body")
        self.chat.configure(state="disabled")
        self.chat.see("end")

    def start_stream(self) -> None:
        self.chat.configure(state="normal")
        self.chat.insert("end", "GLM Agent\n", "assistant_name")
        self.chat.configure(state="disabled")
        self.stream_started = True
        self.stream_segment_open = True

    def append_stream_delta(self, content: str) -> None:
        if not self.stream_segment_open:
            self.start_stream()
        self.chat.configure(state="normal")
        self.chat.insert("end", content, "body")
        self.chat.configure(state="disabled")
        self.chat.see("end")

    def append_progress(self, content: str) -> None:
        self.chat.configure(state="normal")
        if self.stream_segment_open:
            self.chat.insert("end", "\n\n", "body")
            self.stream_segment_open = False
        self.chat.insert("end", f"› {content}\n", "progress")
        self.chat.configure(state="disabled")
        self.chat.see("end")

    def choose_project(self) -> None:
        initial = os.environ.get("PROJECT_ROOTS", os.getcwd()).split(os.pathsep)[0]
        selected = filedialog.askdirectory(title="选择要交给 Agent 处理的项目", initialdir=initial)
        if not selected:
            return
        self.project = Path(selected).expanduser().resolve()
        self.project_var.set(self.project.name or str(self.project))
        self.messages = []
        self.clear_chat(show_notice=False)
        self.append_chat("system", f"已选择项目：{self.project}\n你可以开始描述任务。")
        self.status_var.set("本地 Agent 已就绪")

    def clear_chat(self, show_notice: bool = True) -> None:
        self.messages = []
        self.chat.configure(state="normal")
        self.chat.delete("1.0", "end")
        self.chat.configure(state="disabled")
        self.events.delete(0, "end")
        self.changed.delete(0, "end")
        if show_notice:
            self.append_chat("system", "会话已清空。")

    def send_message(self) -> None:
        if self.running:
            return
        if self.project is None:
            messagebox.showinfo("先选择项目", "请先选择一个项目文件夹。")
            return
        content = self.input.get("1.0", "end").strip()
        if not content:
            return
        self.input.delete("1.0", "end")
        self.append_chat("user", content)
        self.messages.append({"role": "user", "content": content})
        project = self.project
        history = list(self.messages)
        auto_approve = bool(self.auto_approve_var.get())
        self.running = True
        self.stream_started = False
        self.stream_segment_open = False
        self.send_button.configure(state="disabled")
        self.input.configure(state="disabled")
        self.status_var.set("Agent 工作中…")
        threading.Thread(target=self._run_agent, args=(project, history, auto_approve), daemon=True).start()

    def _run_agent(self, project: Path, history: list[dict[str, str]], auto_approve: bool) -> None:
        try:
            result = run_agent(
                project,
                history,
                auto_approve,
                on_event=lambda event: self.root.after(0, self._handle_agent_event, event),
            )
            self.root.after(0, lambda: self._finish_agent(result))
        except Exception as exc:
            self.root.after(0, lambda: self._finish_agent({"error": str(exc)}))

    def _handle_agent_event(self, event: dict[str, object]) -> None:
        event_type = event.get("type")
        if event_type == "status":
            text = str(event.get("text", "Agent 工作中…"))
            self.status_var.set(text)
            self.append_progress(text)
            return
        if event_type == "delta":
            self.append_stream_delta(str(event.get("text", "")))
            return
        if event_type == "tool_start":
            tool = str(event.get("tool", "tool"))
            args = event.get("args")
            detail = ""
            if isinstance(args, dict):
                detail = str(args.get("path") or args.get("command") or "")
            index = self.events.size()
            self.pending_tools[str(event.get("id", index))] = index
            self.events.insert("end", f"… {tool}  {detail}")
            self.events.see("end")
            status = self._tool_status(tool, detail)
            self.status_var.set(status)
            self.append_progress(status)
            return
        if event_type == "tool_result":
            tool = str(event.get("tool", "tool"))
            detail = str(event.get("path") or event.get("command") or "")
            label = "✓" if event.get("ok") else "×"
            event_id = str(event.get("id", ""))
            index = self.pending_tools.pop(event_id, None)
            text = f"{label} {tool}  {detail}"
            if index is None:
                self.events.insert("end", text)
            else:
                self.events.delete(index)
                self.events.insert(index, text)
            self.events.see("end")

    @staticmethod
    def _tool_status(tool: str, detail: str) -> str:
        labels = {
            "list_files": "正在检查项目结构",
            "read_file": "正在读取文件",
            "write_file": "正在修改文件",
            "run_command": "正在执行命令",
        }
        text = labels.get(tool, "正在调用工具")
        return f"{text} · {detail}" if detail else f"{text}…"

    def _finish_agent(self, result: dict[str, object]) -> None:
        self.running = False
        self.send_button.configure(state="normal")
        self.input.configure(state="normal")
        error = result.get("error")
        if error:
            if self.stream_started:
                self.append_stream_delta(f"\n\n请求失败：{error}\n\n")
            else:
                self.append_chat("assistant", f"请求失败：{error}")
            self.status_var.set("本地 Agent 已就绪 · 上次请求失败")
            return
        answer = str(result.get("answer", "完成"))
        if self.stream_started:
            if self.stream_segment_open:
                self.chat.configure(state="normal")
                self.chat.insert("end", "\n\n", "body")
                self.chat.configure(state="disabled")
                self.stream_segment_open = False
        else:
            self.append_chat("assistant", answer)
        self.messages.append({"role": "assistant", "content": answer})
        for path in result.get("changedFiles", []):
            if path not in self.changed.get(0, "end"):
                self.changed.insert("end", str(path))
        self.status_var.set("本地 Agent 已就绪")
        self.input.focus_set()


def main() -> None:
    root = tk.Tk()
    CodePilotDesktop(root)
    root.mainloop()


if __name__ == "__main__":
    main()
