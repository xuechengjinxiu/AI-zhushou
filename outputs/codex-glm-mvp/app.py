#!/usr/bin/env python3
"""Small local Codex-style coding agent for an OpenAI-compatible chat API.

The server deliberately keeps the tool surface small: list/read files, write a
file, and run a small allow-list of development commands.  It is intended as a
starting point for a more complete App Server / desktop client, not as a
multi-user production service.
"""

from __future__ import annotations

import json
import os
import shlex
import subprocess
from itertools import chain
import urllib.error
import urllib.request
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import urlparse


HOST = os.environ.get("HOST", "127.0.0.1")
PORT = int(os.environ.get("PORT", "8787"))
MODEL = os.environ.get("GLM_MODEL", "glm-5.3-flash")
API_URL = os.environ.get("GLM_API_URL", "https://toapis.cn/v1/chat/completions")
API_TOKEN = os.environ.get("TOAPIS_TOKEN") or os.environ.get("GLM_API_KEY", "")
MAX_AGENT_STEPS = 8
MAX_BODY_BYTES = 3 * 1024 * 1024


def configured_roots() -> list[Path]:
    raw = os.environ.get("PROJECT_ROOTS", "")
    values = raw.split(os.pathsep) if raw else [os.getcwd()]
    roots: list[Path] = []
    for value in values:
        if not value.strip():
            continue
        path = Path(value).expanduser().resolve()
        if path.is_dir() and path not in roots:
            roots.append(path)
    return roots or [Path.cwd().resolve()]


def looks_like_project(path: Path) -> bool:
    return any(
        (path / marker).exists()
        for marker in (".git", "package.json", "pyproject.toml", "Cargo.toml", "go.mod")
    )


def discover_projects() -> list[Path]:
    """Return projects under PROJECT_ROOTS without scanning deep directories."""
    explicit_roots = bool(os.environ.get("PROJECT_ROOTS", "").strip())
    found: list[Path] = []
    for root in configured_roots():
        # Without an explicit project catalog, launching inside a repo should
        # select that repo itself even when it has no conventional marker.
        candidates = [root] if not explicit_roots or looks_like_project(root) else []
        if not candidates:
            try:
                candidates = [item for item in root.iterdir() if item.is_dir() and not item.name.startswith(".")]
            except OSError:
                candidates = []
        for candidate in candidates:
            resolved = candidate.resolve()
            if resolved not in found:
                found.append(resolved)
    return sorted(found, key=lambda item: item.name.lower())


def project_from_input(value: str) -> Path:
    requested = Path(value).expanduser().resolve()
    for root in configured_roots():
        try:
            requested.relative_to(root)
        except ValueError:
            continue
        if requested.is_dir():
            return requested
    raise ValueError("项目目录不在 PROJECT_ROOTS 允许范围内")


def safe_path(project: Path, relative: str) -> Path:
    project = project.resolve()
    relative = relative.strip() or "."
    candidate = (project / relative).resolve()
    try:
        candidate.relative_to(project)
    except ValueError as exc:
        raise ValueError("文件路径不能离开当前项目目录") from exc
    if ".git" in candidate.relative_to(project).parts:
        raise ValueError("出于安全原因不能操作 .git 目录")
    return candidate


def json_text(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, indent=2)


def list_files(project: Path, relative: str, depth: int) -> dict[str, Any]:
    project = project.resolve()
    base = safe_path(project, relative)
    if not base.is_dir():
        raise ValueError("目标不是目录")
    depth = max(0, min(int(depth), 4))
    ignored = {".git", "node_modules", "target", "dist", "build", "__pycache__", ".venv"}
    items: list[str] = []
    base_depth = len(base.relative_to(project).parts)
    for item in sorted(base.rglob("*")):
        if any(part in ignored for part in item.relative_to(project).parts):
            continue
        item_depth = len(item.relative_to(project).parts) - base_depth
        if item_depth > depth + 1:
            continue
        label = item.relative_to(project).as_posix()
        items.append(label + ("/" if item.is_dir() else ""))
        if len(items) >= 500:
            break
    return {"ok": True, "path": relative or ".", "items": items, "truncated": len(items) >= 500}


def read_file(project: Path, relative: str) -> dict[str, Any]:
    path = safe_path(project, relative)
    if not path.is_file():
        raise ValueError("目标不是文件")
    if path.stat().st_size > 240_000:
        raise ValueError("文件过大，请先缩小读取范围")
    return {"ok": True, "path": relative, "content": path.read_text(encoding="utf-8", errors="replace")}


def write_file(project: Path, relative: str, content: str, auto_approve: bool, changed: list[str]) -> dict[str, Any]:
    if not auto_approve:
        return {"ok": False, "needs_approval": True, "message": "用户没有打开自动修改文件权限"}
    if len(content.encode("utf-8")) > 500_000:
        raise ValueError("单个文件修改不能超过 500 KB")
    project = project.resolve()
    path = safe_path(project, relative)
    if path == project:
        raise ValueError("不能把项目目录当作文件写入")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    label = path.relative_to(project).as_posix()
    if label not in changed:
        changed.append(label)
    return {"ok": True, "path": label, "message": "文件已写入"}


ALLOWED_COMMANDS = {
    "python", "python3", "pytest", "node", "npm", "pnpm", "yarn", "cargo", "go",
    "git", "ls", "pwd", "rg", "find", "sed", "cat", "tsc", "ruff", "mypy",
}
FORBIDDEN_COMMAND_TEXT = ("&&", "||", ";", "|", ">", "<", "`", "$()")
FORBIDDEN_GIT_ARGS = {"commit", "push", "reset", "clean", "checkout", "restore"}


def run_command(project: Path, command: str, auto_approve: bool) -> dict[str, Any]:
    if not auto_approve:
        return {"ok": False, "needs_approval": True, "message": "用户没有打开自动执行命令权限"}
    if not command.strip() or any(token in command for token in FORBIDDEN_COMMAND_TEXT):
        raise ValueError("只允许执行单条、无 Shell 重定向/串联的命令")
    args = shlex.split(command)
    executable = Path(args[0]).name
    if executable not in ALLOWED_COMMANDS:
        raise ValueError(f"命令 {executable!r} 不在允许列表中")
    if executable == "git" and any(arg in FORBIDDEN_GIT_ARGS for arg in args[1:]):
        raise ValueError("出于安全原因禁止执行该 Git 子命令")
    if executable in {"python", "python3"} and "-c" in args:
        raise ValueError("禁止通过 python -c 执行任意内联脚本")
    try:
        completed = subprocess.run(
            args,
            cwd=project,
            capture_output=True,
            text=True,
            timeout=45,
            env=os.environ.copy(),
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        output = ((exc.stdout or "") + "\n" + (exc.stderr or ""))[-12_000:]
        return {"ok": False, "timed_out": True, "output": output}
    output = (completed.stdout + ("\n" + completed.stderr if completed.stderr else ""))[-12_000:]
    return {"ok": completed.returncode == 0, "returncode": completed.returncode, "output": output}


TOOLS = [
    {
        "type": "function",
        "function": {
            "name": "list_files",
            "description": "列出当前项目目录中的文件和子目录。开始任务时优先调用。",
            "parameters": {
                "type": "object",
                "properties": {"path": {"type": "string"}, "depth": {"type": "integer", "minimum": 0, "maximum": 4}},
                "required": [],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "read_file",
            "description": "读取项目内一个 UTF-8 文本文件。修改前必须先读取相关文件。",
            "parameters": {"type": "object", "properties": {"path": {"type": "string"}}, "required": ["path"]},
        },
    },
    {
        "type": "function",
        "function": {
            "name": "write_file",
            "description": "完整写入项目内一个文本文件。只有用户打开自动修改权限时才可用。",
            "parameters": {
                "type": "object",
                "properties": {"path": {"type": "string"}, "content": {"type": "string"}},
                "required": ["path", "content"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "run_command",
            "description": "在当前项目目录执行单条开发命令，例如 pytest、npm test、git diff。",
            "parameters": {"type": "object", "properties": {"command": {"type": "string"}}, "required": ["command"]},
        },
    },
]


SYSTEM_PROMPT = """你是一个运行在本机项目目录中的中文编程智能体。
你的任务是理解用户需求，检查项目，修改代码并验证结果。
工作规则：
1. 先调用 list_files 了解结构，再调用 read_file 读取相关文件；不要凭空重写项目。
2. 修改时使用 write_file，保持改动小而完整；不要触碰项目目录之外或 .git。
3. 如果工具返回 needs_approval，告诉用户需要打开对应权限，不要假装已经修改成功。
4. 有权限时，修改后运行合适的测试或检查命令；失败后继续修复，最多迭代几轮。
5. 最后用中文说明完成了什么、修改了哪些文件、验证结果和可能的遗留问题。
6. 不要索要或输出 API Key、密码、Cookie、令牌等秘密。
"""


def model_request(messages: list[dict[str, Any]], on_delta: Any = None) -> dict[str, Any]:
    if not API_TOKEN:
        raise RuntimeError("未设置 TOAPIS_TOKEN（或 GLM_API_KEY）环境变量")
    payload = {"model": MODEL, "messages": messages, "tools": TOOLS, "tool_choice": "auto", "temperature": 0.2, "stream": True}
    request = urllib.request.Request(
        API_URL,
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers={"Authorization": f"Bearer {API_TOKEN}", "Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=90) as response:
            content_type = response.headers.get("Content-Type", "")
            first_line = response.readline()
            looks_like_sse = first_line.lstrip().startswith(b"data:")
            if "text/event-stream" not in content_type.lower() and not looks_like_sse:
                # Some OpenAI-compatible gateways ignore stream=true. Keep the
                # client usable while still preferring streaming when offered.
                return json.loads((first_line + response.read()).decode("utf-8"))
            return parse_streamed_response(chain([first_line], response), on_delta)
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", errors="replace")[-2_000:]
        raise RuntimeError(f"模型接口返回 HTTP {exc.code}: {detail}") from exc
    except urllib.error.URLError as exc:
        raise RuntimeError(f"无法连接模型接口: {exc.reason}") from exc


def parse_streamed_response(response: Any, on_delta: Any = None) -> dict[str, Any]:
    """Collect Chat Completions SSE chunks into the message shape we consume."""
    content = ""
    tool_calls: dict[int, dict[str, Any]] = {}
    role = "assistant"
    for raw_line in response:
        line = raw_line.decode("utf-8", errors="replace").strip()
        if not line or not line.startswith("data:"):
            continue
        data = line[5:].strip()
        if data == "[DONE]":
            break
        try:
            chunk = json.loads(data)
        except json.JSONDecodeError:
            continue
        choices = chunk.get("choices") or []
        if not choices:
            continue
        delta = choices[0].get("delta") or {}
        role = delta.get("role") or role
        text = delta.get("content")
        # Do not surface reasoning_content/reasoning: the UI shows public
        # progress and tool events instead of hidden chain-of-thought.
        if isinstance(text, str) and text:
            content += text
            if on_delta:
                on_delta(text)
        for call in delta.get("tool_calls") or []:
            index = int(call.get("index", 0))
            item = tool_calls.setdefault(index, {"id": "", "type": "function", "function": {"name": "", "arguments": ""}})
            if call.get("id"):
                item["id"] = call["id"]
            if call.get("type"):
                item["type"] = call["type"]
            function = call.get("function") or {}
            if function.get("name"):
                item["function"]["name"] += function["name"]
            if function.get("arguments"):
                item["function"]["arguments"] += function["arguments"]
    message: dict[str, Any] = {"role": role, "content": content}
    if tool_calls:
        message["tool_calls"] = [tool_calls[index] for index in sorted(tool_calls)]
    return {"choices": [{"message": message}]}


def normalize_history(raw: Any) -> list[dict[str, Any]]:
    if not isinstance(raw, list):
        return []
    history: list[dict[str, Any]] = []
    for item in raw[-20:]:
        if not isinstance(item, dict) or item.get("role") not in {"user", "assistant"}:
            continue
        content = item.get("content", "")
        if not isinstance(content, str):
            content = json_text(content)
        history.append({"role": item["role"], "content": content[-40_000:]})
    return history


def execute_tool(name: str, args: dict[str, Any], project: Path, auto_approve: bool, changed: list[str]) -> dict[str, Any]:
    if name == "list_files":
        return list_files(project, str(args.get("path", "")), int(args.get("depth", 2)))
    if name == "read_file":
        return read_file(project, str(args.get("path", "")))
    if name == "write_file":
        return write_file(project, str(args.get("path", "")), str(args.get("content", "")), auto_approve, changed)
    if name == "run_command":
        return run_command(project, str(args.get("command", "")), auto_approve)
    return {"ok": False, "message": f"未知工具: {name}"}


def run_agent(project: Path, history: list[dict[str, Any]], auto_approve: bool, on_event: Any = None) -> dict[str, Any]:
    def emit(event: dict[str, Any]) -> None:
        if on_event:
            on_event(event)

    messages: list[dict[str, Any]] = [{"role": "system", "content": SYSTEM_PROMPT}]
    messages.extend(history)
    changed: list[str] = []
    events: list[dict[str, Any]] = []
    for step in range(MAX_AGENT_STEPS):
        emit({"type": "status", "text": "正在分析任务…" if step == 0 else "正在根据工具结果继续处理…"})
        response = model_request(messages, lambda text: emit({"type": "delta", "text": text}))
        choices = response.get("choices") or []
        if not choices:
            raise RuntimeError("模型返回中没有 choices")
        message = choices[0].get("message") or {}
        tool_calls = message.get("tool_calls") or []
        if not tool_calls and message.get("function_call"):
            tool_calls = [{"id": "legacy-call", "type": "function", "function": message["function_call"]}]
        if not tool_calls:
            content = message.get("content") or "模型没有返回文本"
            emit({"type": "done"})
            return {"answer": content, "changedFiles": changed, "events": events, "model": MODEL}

        assistant_message = {"role": "assistant", "content": message.get("content") or "", "tool_calls": tool_calls}
        messages.append(assistant_message)
        for index, call in enumerate(tool_calls):
            function = call.get("function") or {}
            name = str(function.get("name", ""))
            raw_args = function.get("arguments", "{}")
            args: Any = {}
            event_id = f"{step + 1}-{index + 1}"
            try:
                args = json.loads(raw_args) if isinstance(raw_args, str) else raw_args
                if not isinstance(args, dict):
                    raise ValueError("工具参数必须是 JSON 对象")
                emit({"type": "tool_start", "id": event_id, "tool": name, "args": args})
                result = execute_tool(name, args, project, auto_approve, changed)
            except Exception as exc:  # tool errors are fed back to the model for recovery
                result = {"ok": False, "error": str(exc)}
            events.append({"tool": name, "ok": bool(result.get("ok")), "path": result.get("path"), "command": args.get("command") if isinstance(args, dict) else None})
            emit({"type": "tool_result", "id": event_id, "tool": name, "ok": bool(result.get("ok")), "path": result.get("path"), "command": args.get("command") if isinstance(args, dict) else None, "result": result})
            messages.append({
                "role": "tool",
                "tool_call_id": call.get("id") or f"tool-call-{index}",
                "name": name,
                "content": json_text(result),
            })
    emit({"type": "done"})
    return {"answer": "已达到本轮最大工具迭代次数，请查看已完成的修改后继续提问。", "changedFiles": changed, "events": events, "model": MODEL}


class Handler(BaseHTTPRequestHandler):
    server_version = "CodexGLMMVP/0.1"

    def log_message(self, format: str, *args: Any) -> None:
        print(f"[{self.log_date_time_string()}] {format % args}")

    def send_json(self, payload: dict[str, Any], status: int = HTTPStatus.OK) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        if parsed.path == "/api/projects":
            projects = [{"name": path.name, "path": str(path)} for path in discover_projects()]
            self.send_json({"projects": projects, "model": MODEL})
            return
        if parsed.path in {"/", "/index.html"}:
            file_path = Path(__file__).parent / "static" / "index.html"
            body = file_path.read_bytes()
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_json({"error": "Not found"}, HTTPStatus.NOT_FOUND)

    def do_POST(self) -> None:
        if urlparse(self.path).path != "/api/chat":
            self.send_json({"error": "Not found"}, HTTPStatus.NOT_FOUND)
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length <= 0 or length > MAX_BODY_BYTES:
                raise ValueError("请求体大小不合法")
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
            project = project_from_input(str(payload.get("project", "")))
            history = normalize_history(payload.get("messages"))
            if not history or history[-1]["role"] != "user":
                raise ValueError("需要一条用户消息")
            result = run_agent(project, history, bool(payload.get("autoApprove", False)))
            self.send_json(result)
        except Exception as exc:
            self.send_json({"error": str(exc)}, HTTPStatus.BAD_REQUEST)


def main() -> None:
    print(f"Codex GLM MVP: http://{HOST}:{PORT}")
    print(f"项目根目录: {', '.join(str(item) for item in configured_roots())}")
    print(f"模型: {MODEL}  API: {API_URL}")
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
