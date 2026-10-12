import ast
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


class PackagingRegressionTests(unittest.TestCase):
    def test_python_entry_points_compile(self) -> None:
        for name in ("codex_glm_windows.py", "windows_launcher.py", "CodexGLM.spec"):
            source = (ROOT / name).read_text(encoding="utf-8")
            ast.parse(source, filename=name)

    def test_launcher_keeps_native_imports_inside_diagnostics(self) -> None:
        tree = ast.parse((ROOT / "windows_launcher.py").read_text(encoding="utf-8"))
        top_level_imports = {
            alias.name
            for node in tree.body
            if isinstance(node, ast.Import)
            for alias in node.names
        }
        self.assertNotIn("ctypes", top_level_imports)
        self.assertNotIn("tkinter", top_level_imports)
        launcher = (ROOT / "windows_launcher.py").read_text(encoding="utf-8")
        self.assertIn("os.add_dll_directory", launcher)
        self.assertLess(launcher.index("configure_dll_search()", launcher.index("def main")), launcher.index("import codex_glm_windows", launcher.index("def main")))

    def test_spec_collects_ctypes_and_windows_runtime(self) -> None:
        spec = (ROOT / "CodexGLM.spec").read_text(encoding="utf-8")
        for dependency in ("_ctypes.__file__", "_tkinter.__file__", 'python_root / "Library" / "bin"', 'glob("*.dll")', 'codex_package / "bin" / "codex.exe"', 'codex_package / "bin" / "codex-code-mode-host.exe"', 'codex_package / "codex-resources" / "codex-command-runner.exe"', 'codex_package / "codex-path" / "rg.exe"'):
            self.assertIn(dependency, spec)
        self.assertNotIn("libffi-*.dll is missing", spec)

    def test_build_runs_packaged_executable_self_test(self) -> None:
        build = (ROOT / "build-windows.ps1").read_text(encoding="ascii")
        self.assertIn('--self-test "', build)
        self.assertIn('EnvironmentVariables["PATH"]', build)
        self.assertNotIn('Filter "libffi-*.dll"', build)
        self.assertLess(build.index("--self-test"), build.index("Compress-Archive"))

    def test_bundled_codex_runtime_is_verified_before_extraction(self) -> None:
        build = (ROOT / "build-windows.ps1").read_text(encoding="ascii")
        self.assertIn("Using bundled official Codex Windows runtime (offline).", build)
        self.assertIn("27eedae55e37ed1da4078b36a6ef9e4ffe8546a60fd6df5ee6408fdd16aff8ea", build)
        self.assertLess(build.index("Get-FileHash"), build.index("tar.exe -xzf"))

    def test_local_codex_runtime_archive_checksum(self) -> None:
        import hashlib

        archive = ROOT / "vendor" / "openai-codex-0.154.0-win32-x64.tgz"
        if not archive.is_file():
            self.skipTest("Runtime archive is downloaded by build-windows.ps1 and is not tracked in Git.")
        self.assertEqual(hashlib.sha256(archive.read_bytes()).hexdigest(), "27eedae55e37ed1da4078b36a6ef9e4ffe8546a60fd6df5ee6408fdd16aff8ea")

    def test_build_detects_supported_python_without_tracebacks(self) -> None:
        build = (ROOT / "build-windows.ps1").read_text(encoding="ascii")
        self.assertIn('@{ Command = "py"; Prefix = @("-3.11") }', build)
        self.assertIn('@{ Command = "py"; Prefix = @("-3") }', build)
        self.assertIn('(3, 11) <= sys.version_info[:2] < (3, 14)', build)
        self.assertIn('$FoundLines = & $command @Arguments 2>$null', build)
        self.assertNotIn('$FoundLines = & $candidate @Arguments', build)
        self.assertNotIn("assert sys.platform == 'win32'", build)

    def test_double_click_build_entrypoint_invokes_powershell(self) -> None:
        launcher = (ROOT / "build-windows.cmd").read_text(encoding="ascii")
        self.assertIn("-ExecutionPolicy Bypass", launcher)
        self.assertIn("build-windows.ps1", launcher)
        self.assertIn("Codex-GLM-Windows-x64.zip", launcher)

    def test_parallel_tasks_have_independent_windows_and_running_markers(self) -> None:
        app = (ROOT / "codex_glm_windows.py").read_text(encoding="utf-8")
        self.assertIn("def _activate_window(cls, selected", app)
        self.assertIn("window.root.grid_remove()", app)
        self.assertIn("selected.root.tkraise()", app)
        self.assertIn("self._activate_window(existing_window)", app)
        task_method = app[app.index("    def open_task_window("):app.index("    def _styles(")]
        self.assertNotIn("Toplevel", task_method)
        self.assertIn("CodexGLMWindow(self.window, initial_workspace=workspace, resume_thread_id=resume_thread_id)", app)
        self.assertIn('running_thread_ids: set[str] = set()', app)
        self.assertIn('if len(self.running_thread_ids) >= 3:', app)
        self.assertIn('running_spinner_frames = ("◴", "◷", "◶", "◵")', app)
        self.assertIn('running = self.running_spinner_frames[self.running_spinner_index]', app)
        self.assertIn('self.panes = tk.PanedWindow(', app)
        self.assertIn('sashcursor="sb_h_double_arrow"', app)
        self.assertIn('self.panes.sash_place(0, 250, 0)', app)
        self.assertIn('minsize=190, stretch="never"', app)
        self.assertIn('minsize=220, stretch="never"', app)
        self.assertIn('self._chat_reasoning_clicked', app)
        self.assertIn('self._set_command_row_expanded(index, True)', app)

    def test_clipboard_and_permission_controls_are_present(self) -> None:
        app = (ROOT / "codex_glm_windows.py").read_text(encoding="utf-8")
        self.assertIn('self.input.bind("<<Paste>>", self.paste_clipboard)', app)
        self.assertIn("ImageGrab.grabclipboard()", app)
        self.assertIn('EXECUTION_MODES = {"ask": "按需确认", "full": "完全访问"}', app)
        self.assertIn('"approvalPolicy": "never"', app)
        self.assertIn('"sandbox": "danger-full-access"', app)
        self.assertIn('"decision": "approved"', app)

    def test_configurable_api_origin_is_used_for_agent_and_images(self) -> None:
        import sys
        sys.path.insert(0, str(ROOT))
        from codex_glm_windows import normalize_api_origin

        self.assertEqual(normalize_api_origin("https://ai.gjxtech.com"), "https://ai.gjxtech.com")
        self.assertEqual(normalize_api_origin("https://ai.gjxtech.com/v1/"), "https://ai.gjxtech.com")
        self.assertIsNone(normalize_api_origin("https://ai.gjxtech.com/api"))
        app = (ROOT / "codex_glm_windows.py").read_text(encoding="utf-8")
        self.assertIn("def normalize_api_origin", app)
        self.assertIn('base_url = "{self.ui.api_origin}/v1"', app)
        self.assertIn('self.endpoint = f"{api_origin}/v1/images/generations"', app)
        self.assertIn('self.api_origin_settings_path', app)

    def test_code_mode_host_is_bundled_and_enabled(self) -> None:
        app = (ROOT / "codex_glm_windows.py").read_text(encoding="utf-8")
        build = (ROOT / "build-windows.ps1").read_text(encoding="ascii")
        launcher = (ROOT / "windows_launcher.py").read_text(encoding="utf-8")
        self.assertIn('[features]\\ncode_mode_host = true', app)
        self.assertIn("openai-codex-$CodexVersion-win32-x64.tgz", build)
        self.assertIn("registry.npmmirror.com/@openai/codex", build)
        for name in ("codex.exe", "codex-code-mode-host.exe", "codex-command-runner.exe", "codex-windows-sandbox-setup.exe", "rg.exe", "codex-package.json"):
            self.assertIn(name, build)
        self.assertIn("code_mode_executable", launcher)
        self.assertIn('[str(code_mode_host), "--help"]', launcher)
        self.assertIn('remote_compaction_v2 = false', app)
        self.assertIn('model_context_window = 128000', app)
        self.assertIn('model_auto_compact_token_limit = 112000', app)
        self.assertIn('stream_idle_timeout_ms = 180000', app)
        self.assertNotIn('"thread/compact/start"', app)
        self.assertIn('item_type == "contextCompaction"', app)
        self.assertIn('self.ui.inline_event("正在压缩上下文"', app)

    def test_attachment_inputs_follow_app_server_protocol(self) -> None:
        import sys
        sys.path.insert(0, str(ROOT))
        from codex_glm_windows import CodexGLMWindow

        window = CodexGLMWindow.__new__(CodexGLMWindow)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            window.attachments = [root / "图纸.png", root / "说明.mp3", root / "设计 文件.dwg", root]
            inputs = window.build_inputs("分析附件")

        self.assertEqual(inputs[0], {"type": "text", "text": "分析附件"})
        self.assertEqual(inputs[1]["type"], "localImage")
        self.assertEqual(inputs[2]["type"], "localAudio")
        self.assertEqual(inputs[3], {"type": "mention", "name": "设计 文件.dwg", "path": str(root / "设计 文件.dwg")})
        self.assertEqual(inputs[4]["type"], "mention")
        context = next(item["text"] for item in inputs if item.get("type") == "text" and "[筑水帮手附件上下文]" in item.get("text", ""))
        self.assertIn(str(root / "设计 文件.dwg"), context)
        self.assertIn("不要回答‘没有收到附件’", context)

        app = (ROOT / "codex_glm_windows.py").read_text(encoding="utf-8")
        self.assertIn('self.inline_event("附件无法读取"', app)
        self.assertIn("path.is_file() and path.stat().st_size <= 0", app)
        self.assertIn("先检查文件类型并尝试本机可用解析工具", app)

    def test_stop_is_immediate_and_replaces_stuck_agent(self) -> None:
        app = (ROOT / "codex_glm_windows.py").read_text(encoding="utf-8")
        method = app[app.index("    def interrupt_turn(self,"):app.index("    def refresh_history", app.index("    def interrupt_turn(self,"))]
        self.assertLess(method.index('self.ui.turn_completed(completion_status)'), method.index("threading.Thread"))
        self.assertIn("process.terminate()", method)
        self.assertIn("process.kill()", method)
        self.assertIn("self._restart_after_interrupt", method)

    def test_app_server_starts_without_a_console_window(self) -> None:
        app = (ROOT / "codex_glm_windows.py").read_text(encoding="utf-8")
        self.assertIn('getattr(subprocess, "CREATE_NO_WINDOW", 0)', app)
        self.assertIn("creationflags=launch_flags", app)

    def test_file_drop_registers_root_and_composer_targets(self) -> None:
        app = (ROOT / "codex_glm_windows.py").read_text(encoding="utf-8")
        self.assertIn("widgets = (self.root, self.composer_shell, self.input, self.attachment_bar, self.attachment_cards)", app)
        self.assertIn('bind("<<DropPosition>>", self._drop_position)', app)
        launcher = (ROOT / "windows_launcher.py").read_text(encoding="utf-8")
        self.assertIn("app.TkinterDnD.Tk() if app.TkinterDnD is not None else app.tk.Tk()", launcher)
        self.assertIn("NativeWindowsFileDrop", app)
        self.assertIn("WM_DROPFILES", app)
        self.assertIn("ChangeWindowMessageFilterEx", app)

    def test_windows_ui_checks_wait_for_native_layout(self) -> None:
        checks = (ROOT / "ui_checks.py").read_text(encoding="utf-8")
        self.assertIn('if sys.platform == "win32":\n            root.update()', checks)
        app = (ROOT / "codex_glm_windows.py").read_text(encoding="utf-8")
        self.assertIn('if width < 20:\n            width = 188', app)


if __name__ == "__main__":
    unittest.main()
