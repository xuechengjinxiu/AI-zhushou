import os
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import codex_glm_windows as app
from ui_checks import run_ui_checks


class ImageHistoryTests(unittest.TestCase):
    def test_archive_survives_deleted_source(self):
        with tempfile.TemporaryDirectory() as folder, patch.dict(os.environ, {"APPDATA": folder}):
            source = Path(folder) / "screenshot.png"
            source.write_bytes(b"image-content")
            saved = app.archived_image_path(source)
            self.assertNotEqual(saved, source)
            source.unlink()
            self.assertEqual(app.local_image_path(str(source), Path(folder)), saved)
            self.assertEqual(saved.read_bytes(), b"image-content")

    def test_missing_image_displays_message_without_empty_widget(self):
        window = object.__new__(app.CodexGLMWindow)
        window.append_chat = Mock()
        window.chat = Mock()
        with tempfile.TemporaryDirectory() as folder, patch.dict(os.environ, {"APPDATA": folder}):
            window.image_ready(Path(folder) / "missing.png")
        self.assertIn("图片文件已失效", window.append_chat.call_args.args[1])
        window.chat.window_create.assert_not_called()


class AgentProgressTests(unittest.TestCase):
    def setUp(self):
        self.ui = SimpleNamespace(root=Mock(), busy=True, inline_event=Mock(),
                                  activity_update=Mock(), turn_completed=Mock(), image_ready=Mock(),
                                  finish_reasoning=Mock(), command_update=Mock())
        self.client = app.AppServerClient(self.ui)

    def test_watchdog_waits_five_minutes_and_pauses_for_commands(self):
        self.client.model_progress()
        self.ui.root.after.assert_called_with(300_000, self.client.model_timed_out)
        self.client._notification("item/started", {"item": {"type": "commandExecution", "id": "cmd-1"}})
        self.assertIsNone(self.client.watchdog)
        self.client.model_timed_out()
        self.ui.turn_completed.assert_not_called()
        self.client._notification("item/completed", {"item": {"type": "commandExecution", "id": "cmd-1"}})
        self.assertIsNotNone(self.client.watchdog)
        self.client.model_timed_out()
        self.ui.turn_completed.assert_called_once_with("failed")

    def test_foreign_events_cannot_cancel_or_display_in_current_task(self):
        self.client.thread_id = "current"
        self.client._notification("error", {"threadId": "other", "error": {"message": "failed"}})
        self.client._notification("item/started", {"threadId": "other", "item": {"type": "imageView", "path": "image.png"}})
        self.ui.turn_completed.assert_not_called()
        self.ui.image_ready.assert_not_called()

    def test_terminal_failure_unlocks_task_and_cancels_timer(self):
        self.client.model_progress()
        self.client._notification("error", {"willRetry": False, "error": {"message": "disconnected"}})
        self.ui.turn_completed.assert_called_once_with("failed")
        self.assertIsNone(self.client.watchdog)

    def test_image_path_handles_spaces_file_urls_and_relative_history(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            image = root / "参考 图 #1.png"
            self.assertEqual(app.local_image_path(image.as_uri(), root), image)
            self.assertEqual(app.local_image_path(image.name, root), image)
            self.assertIsNone(app.local_image_path("https://example.com/a.png", root))
            self.assertIsNone(app.local_image_path("file://server/a.png", root))

    def test_stream_deltas_are_coalesced_before_tk_handles_them(self):
        messages = [
            {"method": "item/agentMessage/delta", "params": {"threadId": "t", "turnId": "r", "itemId": "a", "delta": str(index)}}
            for index in range(250)
        ]
        messages.append({"method": "item/reasoning/textDelta", "params": {"threadId": "t", "turnId": "r", "itemId": "b", "delta": "reason"}})
        merged = self.client._merge_stream_messages(messages)
        self.assertEqual(len(merged), 2)
        self.assertEqual(merged[0]["params"]["delta"], "".join(str(index) for index in range(250)))

    def test_stream_merging_preserves_aliases_and_non_delta_events(self):
        method = "item/commandExecution/outputDelta"
        first = {"method": method, "params": {"itemId": "cmd", "output": "first "}}
        second = {"method": method, "params": {"itemId": "cmd", "delta": "second"}}
        patch = {"method": "item/fileChange/patchUpdated", "params": {"changes": [{"path": "file"}]}}
        messages = self.client._merge_stream_messages([first, second, patch, patch, second])
        self.assertEqual(messages[0]["params"]["delta"], "first second")
        self.assertEqual([m["method"] for m in messages], [method, patch["method"], patch["method"], method])
        self.assertNotIn("delta", first["params"])

    def test_event_dispatch_yields_and_delivers_completion_before_disconnect(self):
        self.client.process = object()
        first = {"method": "item/started"}
        completion = {"method": "turn/completed"}
        for message in (first, completion, None):
            self.client.incoming.put((self.client.process, message))
        trace = []
        self.client._handle = trace.append
        self.client._process_exited = lambda: trace.append("disconnect")
        with patch.object(app.time, "perf_counter", side_effect=[0, app.UI_DRAIN_BUDGET_SECONDS + 0.001]):
            self.client._drain_incoming()
        self.assertEqual(trace, [first])
        self.ui.root.after.assert_called_with(app.UI_BACKLOG_DELAY_MS, self.client._drain_incoming)
        self.client._drain_incoming()
        self.assertEqual(trace, [first, completion, "disconnect"])


class PendingQueueTests(unittest.TestCase):
    def setUp(self):
        self.window = object.__new__(app.CodexGLMWindow)
        self.window.active_image_edits = set()
        self.window.pending_direction_queue = []
        self.window.pending_dispatch_token = None
        self.window.closed = False
        self.window.busy = True
        self.window.paused = False
        self.window.resume_requested = False
        self.window.processing_started_at = None
        self.window.processing_timer = None
        self.window.client = SimpleNamespace(thread_id="thread-a", can_send_turn=True,
            can_steer_turn=True, send_turn=Mock(), steer_turn=Mock(), clear_user_questions=Mock())
        self.window.root = Mock()
        self.window.turn_started = Mock()
        self.callbacks = []
        self.window.root.after_idle.side_effect = self.callbacks.append
        for name in ("_refresh_pending_direction", "clear_attachments", "append_chat", "inline_event",
                     "stop_marquee", "agent_message_done", "server_status", "refresh_running_indicators"):
            setattr(self.window, name, Mock())
        for name in ("permission_combo", "send_button", "stop_button"):
            setattr(self.window, name, Mock())

    def queue(self, text, attachment=None):
        inputs = [{"type": "text", "text": text}]
        if attachment:
            inputs.append({"type": "localImage", "path": attachment})
        self.window.queue_pending_direction(inputs, text)
        return inputs

    def flush(self):
        callbacks = list(self.callbacks)
        self.callbacks.clear()
        for callback in callbacks:
            callback()

    def test_identical_image_edit_is_only_sent_once_while_active_or_queued(self):
        self.window.busy = False
        self.window.client.retrying = False
        self.window._history_is_deleting = Mock(return_value=False)
        first = (b"image", "去字", "1K", "[]")
        second = (b"image", "去字", "2K", "[]")
        args = {"prompt": "去字", "image_paths": ["a.png"]}
        self.window.submit_image_edit(args, first)
        self.window.submit_image_edit(dict(args, image_paths=["b.png"]), first)
        self.assertFalse(self.window.pending_direction_queue)
        self.window.submit_image_edit(args, second)
        self.window.submit_image_edit(args, second)
        self.assertEqual(len(self.window.pending_direction_queue), 1)
        self.window.turn_completed("completed")
        self.flush()
        self.window.submit_image_edit(args, second)
        self.assertFalse(self.window.pending_direction_queue)
        self.window.turn_completed("completed")
        self.flush()
        self.assertEqual(self.window.client.send_turn.call_count, 2)
        self.assertIsNone(self.window.image_edit_status(second))
        self.window.clear_attachments.assert_not_called()

    def test_completed_turns_send_fifo_once_and_preserve_attachments(self):
        first = self.queue("first", "/tmp/reference.png")
        second = self.queue("second")
        self.window.turn_completed("completed")
        self.window.turn_completed("completed")
        self.assertEqual(len(self.callbacks), 1)
        self.flush()
        self.window.client.send_turn.assert_called_once_with(first)
        self.assertEqual(len(self.window.pending_direction_queue), 1)
        self.assertTrue(self.window.busy)
        # The real client emits turn_started before the next completion.
        self.window.busy = True
        self.window.turn_completed("completed")
        self.flush()
        self.assertEqual(self.window.client.send_turn.call_args_list[-1].args, (second,))
        self.assertFalse(self.window.pending_direction_queue)
        self.window.turn_completed("completed")
        self.flush()
        self.assertEqual(self.window.client.send_turn.call_count, 2)

    def test_start_after_pause_automatically_continues_without_user_prompt(self):
        self.queue("queued")
        self.window.turn_completed("interrupted")
        self.window.stop_turn()
        self.window._resume_paused_turn()
        self.window.client.send_turn.assert_called_once_with([])
        self.assertTrue(self.window.busy)
        self.assertFalse(self.window.paused)
        self.assertFalse(self.window.resume_requested)
        self.assertEqual(len(self.window.pending_direction_queue), 1)
        self.window.append_chat.assert_not_called()
        self.window.send_button.grid_remove.assert_called_once()
        self.window.permission_combo.configure.assert_called_with(state="disabled")

    def test_start_before_reconnection_waits_and_resumes_once(self):
        self.window.turn_completed("interrupted")
        self.window.client.can_send_turn = False
        self.window.stop_turn()
        self.window.stop_turn()
        self.window.client.send_turn.assert_not_called()
        self.assertTrue(self.window.paused and self.window.resume_requested)
        self.window.client.can_send_turn = True
        self.window._resume_paused_turn()
        self.window._resume_paused_turn()
        self.window.client.send_turn.assert_called_once_with([])
        self.assertTrue(self.window.busy)

    def test_stop_failure_disconnect_and_changed_thread_keep_queue(self):
        self.queue("first")
        for status in ("failed", "interrupted", "cancelled", "error"):
            self.window.busy = True
            self.window.turn_completed(status)
            self.flush()
        self.window.client.send_turn.assert_not_called()
        self.window.busy = True
        self.window.turn_completed("completed")
        self.window.client.can_send_turn = False
        self.flush()
        self.assertEqual(len(self.window.pending_direction_queue), 1)
        self.window.client.can_send_turn = True
        self.window.busy = True
        self.window.turn_completed("completed")
        self.window.client.thread_id = "thread-b"
        self.flush()
        self.window.client.send_turn.assert_not_called()

    def test_manual_steering_does_not_start_another_turn(self):
        first = self.queue("first")
        self.queue("second")
        self.window.apply_pending_direction()
        self.window.client.steer_turn.assert_called_once_with(first)
        self.window.client.send_turn.assert_not_called()
        self.assertEqual(len(self.window.pending_direction_queue), 1)

    def test_manual_send_before_deferred_dispatch_does_not_send_two(self):
        self.queue("first")
        self.queue("second")
        self.window.turn_completed("completed")
        self.window.apply_pending_direction()
        self.flush()
        self.window.client.send_turn.assert_called_once()
        self.window.client.steer_turn.assert_not_called()
        self.assertEqual(len(self.window.pending_direction_queue), 1)

    def test_remove_one_and_clear_cancel_deferred_dispatch(self):
        self.queue("first")
        self.queue("second")
        self.window.remove_pending_direction(self.window.pending_direction_queue[1]["id"])
        self.assertEqual([item["display"] for item in self.window.pending_direction_queue], ["first"])
        self.window.turn_completed("completed")
        self.window.clear_pending_direction()
        self.flush()
        self.window.client.send_turn.assert_not_called()


class DesktopLayoutTests(unittest.TestCase):
    def test_streamed_and_restored_file_links(self):
        with tempfile.TemporaryDirectory() as folder:
            window = object.__new__(app.CodexGLMWindow)
            root = app.tk.Tk()
            self.addCleanup(root.destroy)
            window.chat = app.tk.Text(root)
            window.chat.pack()
            window.workspace = Path(folder)
            window._follow_output = Mock()
            window.finish_reasoning = Mock()
            window.busy = window.current_assistant = False
            first = "[下载模型](<文件 目录/"
            second = "模型.zip>) 和 [说明](https://example.org)"
            window.agent_delta(first)
            window.agent_delta(second)
            window.agent_message_done()
            window.append_chat("Agent", first + second, "agent")
            ranges = window.chat.tag_ranges("message_link")
            self.assertEqual([window.chat.get(a, b) for a, b in zip(ranges[::2], ranges[1::2])],
                             ["下载模型", "说明"] * 2)
            self.assertIn("target:" + str(Path(folder) / "文件 目录" / "模型.zip"), window.chat.tag_names(ranges[0]))
            self.assertIn("target:https://example.org", window.chat.tag_names(ranges[2]))

    def test_markdown_table_parsing_and_inline_rendering(self):
        text = ("| 排名 | 报价 |\n"
                "| --- | ---: |\n"
                "| 1 | 100 |\n"
                "| 2 | 200 |\n"
                "完成。")
        tables = app.parse_markdown_tables(text)
        self.assertEqual(len(tables), 1)
        table = tables[0]
        self.assertEqual(table["header"], ["排名", "报价"])
        self.assertEqual(table["rows"], [["1", "100"], ["2", "200"]])
        self.assertEqual(app.parse_markdown_tables("| 只有表头 |\n| --- |\n"), [])
        self.assertEqual(app.parse_markdown_tables("普通文本\n|a|b|\n|---|---|"), [])
        self.assertEqual(app.markdown_table_cells(r"| a \| b | c |"), [r"a | b", "c"])
        fenced = "好的，示例：\n\n```markdown\n| 排名 | 报价 |\n| --- | ---: |\n| 1 | 100 |\n```\n\n完成。"
        self.assertEqual(app.strip_table_code_fences(fenced),
                         "好的，示例：\n\n| 排名 | 报价 |\n| --- | ---: |\n| 1 | 100 |\n\n完成。")
        self.assertEqual(app.strip_table_code_fences("```\nplain code\n```"), "```\nplain code\n```")

        root = app.tk.Tk()
        self.addCleanup(root.destroy)
        window = object.__new__(app.CodexGLMWindow)
        window.chat = app.tk.Text(root)
        window.chat.pack()
        window.workspace = Path(".")
        window._follow_output = Mock()
        window.busy = False
        window.current_assistant = False
        window.reasoning_current_block = None
        window.reasoning_blocks = []
        window.agent_delta("| 排名 | 报价 |\n| --- | ---: |\n| 1 | 100 |\n| 2 | 200 |\n完成。")
        self.assertTrue(window.chat.tag_ranges("pending_reply"))
        window.agent_message_done()
        self.assertEqual(window.chat.tag_ranges("pending_reply"), ())
        text_value = window.chat.get("1.0", "end-1c")
        self.assertNotIn("| --- |", text_value)
        self.assertNotIn("| 排名 |", text_value)
        self.assertIn("完成。", text_value)
        frames = [widget for widget in window.chat.winfo_children() if isinstance(widget, app.MarkdownTableFrame)]
        self.assertEqual(len(frames), 1)
        labels = [child.cget("text") for child in frames[0].winfo_children()]
        self.assertIn("排名", labels)
        self.assertIn("200", labels)

        window.chat.delete("1.0", "end")
        for stale in [widget for widget in window.chat.winfo_children()
                      if isinstance(widget, app.MarkdownTableFrame)]:
            stale.destroy()
        window.append_chat("Agent", text, "agent")
        frames = [widget for widget in window.chat.winfo_children() if isinstance(widget, app.MarkdownTableFrame)]
        self.assertEqual(len(frames), 1)
        text_value = window.chat.get("1.0", "end-1c")
        self.assertIn("完成。", text_value)
        self.assertNotIn("| --- |", text_value)

    def test_fenced_markdown_table_renders_without_fence_lines(self):
        fenced = "```markdown\n| 姓名 | 城市 |\n| --- | --- |\n| 张三 | 北京 |\n```\n完成。"
        root = app.tk.Tk()
        self.addCleanup(root.destroy)
        window = object.__new__(app.CodexGLMWindow)
        window.chat = app.tk.Text(root)
        window.chat.pack()
        window.workspace = Path(".")
        window._follow_output = Mock()
        window.append_chat("Agent", fenced, "agent")
        frames = [widget for widget in window.chat.winfo_children() if isinstance(widget, app.MarkdownTableFrame)]
        self.assertEqual(len(frames), 1)
        text_value = window.chat.get("1.0", "end-1c")
        self.assertNotIn("```", text_value)
        self.assertIn("完成。", text_value)

    def test_inline_image_exposes_right_click_menu_with_save(self):
        from PIL import Image
        with tempfile.TemporaryDirectory() as folder, patch.dict(os.environ, {"APPDATA": folder}):
            root = app.tk.Tk()
            self.addCleanup(root.destroy)
            window = object.__new__(app.CodexGLMWindow)
            window.chat = app.tk.Text(root)
            window.chat.pack()
            window.image_buttons = []
            window.chat_image_photos = []
            window.inline_event = Mock()
            window.root = root
            source = Path(folder) / "shot.png"
            Image.new("RGB", (32, 24), "#123456").save(source)
            window.append_inline_image(source)
            bound = [widget for widget in window.chat.winfo_children() if widget.bind("<Button-3>")]
            self.assertTrue(bound)
            menu = window._image_context_menu(source)
            labels = [menu.entrycget(index, "label") for index in range(menu.index("end") + 1)]
            self.assertEqual(labels, ["复制图片", "查看图片", "在文件管理器中显示", "另存为…"])

    def test_image_context_menu_copies_and_reveals(self):
        from PIL import Image
        with tempfile.TemporaryDirectory() as folder, patch.dict(os.environ, {"APPDATA": folder}):
            root = app.tk.Tk()
            self.addCleanup(root.destroy)
            window = object.__new__(app.CodexGLMWindow)
            window.inline_event = Mock()
            source = Path(folder) / "copy.png"
            Image.new("RGB", (32, 24), "#123456").save(source)
            copied, revealed = [], []
            with patch.object(app, "copy_image_file_to_clipboard", lambda path: copied.append(path) or True), \
                 patch.object(app, "reveal_in_file_manager", lambda path: revealed.append(path)):
                window.copy_image_file(source)
                app.reveal_in_file_manager(source)
            self.assertEqual(copied, [source])
            self.assertEqual(revealed, [source])
            window.inline_event.assert_called_once_with("图片已复制", "copy.png")

    def test_image_context_menu_saves_copy(self):
        from PIL import Image
        with tempfile.TemporaryDirectory() as folder:
            root = app.tk.Tk()
            self.addCleanup(root.destroy)
            window = object.__new__(app.CodexGLMWindow)
            window.inline_event = Mock()
            window.root = root
            source = Path(folder) / "shot.png"
            Image.new("RGB", (32, 24), "#123456").save(source)
            target = Path(folder) / "shot copy.png"
            with patch.object(app.filedialog, "asksaveasfilename", return_value=str(target)):
                window.save_image_file_as(source)
            self.assertTrue(target.is_file())
            self.assertEqual(target.read_bytes(), source.read_bytes())
            window.inline_event.assert_called_once_with("图片已另存", target.name)

            with patch.object(app.filedialog, "asksaveasfilename", return_value=""):
                window.save_image_file_as(source)
            self.assertEqual(window.inline_event.call_count, 1)


    def test_parallel_tasks_switch_views_inside_one_system_window(self):
        with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {"APPDATA": temporary}):
            root = app.tk.Tk()
            original_running = set(app.CodexGLMWindow.running_thread_ids)
            original_history = dict(app.CodexGLMWindow.shared_history)
            original_order = list(app.CodexGLMWindow.shared_history_order)
            windows = []
            try:
                first = app.CodexGLMWindow(root)
                windows.append(first)
                first.client.thread_id = "running-first"
                app.CodexGLMWindow.running_thread_ids.clear()
                app.CodexGLMWindow.running_thread_ids.add("running-first")
                first.open_task_window(resume_thread_id="running-second")
                second = app.CodexGLMWindow.instances[-1]
                windows.append(second)
                second.client.thread_id = "running-second"
                app.CodexGLMWindow.running_thread_ids.add("running-second")
                second.update_history([
                    {"id": "running-first", "preview": "任务一"},
                    {"id": "running-second", "preview": "任务二"},
                ])
                # Another client can return an older history snapshot.
                first.update_history([{"id": "running-first", "preview": "任务一"}])
                self.assertIn("running-second", first.history_buttons)
                self.assertIn("running-first", second.history_buttons)
                history_button = first.history_buttons["running-first"]
                app.CodexGLMWindow.running_spinner_index = (
                    app.CodexGLMWindow.running_spinner_index + 1
                ) % len(app.CodexGLMWindow.running_spinner_frames)
                first.refresh_running_titles()
                first.fit_history_titles()
                self.assertIs(first.history_buttons["running-first"], history_button)
                self.assertIsNot(first.client, second.client)

                for timer in root.tk.call("after", "info"):
                    root.after_cancel(timer)
                root.update_idletasks()
                self.assertIs(first.window, root)
                self.assertIs(second.window, root)
                self.assertEqual(root.winfo_children().count(first.root), 1)
                self.assertEqual(root.winfo_children().count(second.root), 1)
                self.assertEqual(first.root.winfo_manager(), "")
                self.assertEqual(second.root.winfo_manager(), "grid")
                instance_count = len(app.CodexGLMWindow.instances)

                second.history_buttons["running-first"].invoke()
                root.update_idletasks()
                self.assertEqual(first.root.winfo_manager(), "grid")
                self.assertEqual(second.root.winfo_manager(), "")
                self.assertEqual(len(app.CodexGLMWindow.instances), instance_count)
                self.assertEqual(first.client.thread_id, "running-first")
                self.assertEqual(second.client.thread_id, "running-second")
                self.assertEqual(app.CodexGLMWindow.running_thread_ids, {"running-first", "running-second"})

                first.history_buttons["running-second"].invoke()
                root.update_idletasks()
                self.assertEqual(first.root.winfo_manager(), "")
                self.assertEqual(second.root.winfo_manager(), "grid")
                self.assertEqual(root.state(), "normal")
                self.assertEqual(len(root.winfo_children()), 2)
            finally:
                try:
                    if app.CodexGLMWindow.instances:
                        app.CodexGLMWindow.instances[0].close_window()
                except app.tk.TclError:
                    pass
                app.CodexGLMWindow.running_thread_ids.clear()
                app.CodexGLMWindow.running_thread_ids.update(original_running)
                app.CodexGLMWindow.shared_history.clear()
                app.CodexGLMWindow.shared_history.update(original_history)
                app.CodexGLMWindow.shared_history_order[:] = original_order
                try:
                    if root.winfo_exists():
                        root.destroy()
                except app.tk.TclError:
                    pass

    def test_drop_data_supports_spaces_unicode_and_multiple_paths(self):
        with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {"APPDATA": temporary}):
            root = app.tk.Tk()
            try:
                window = app.CodexGLMWindow(root)
                for timer in root.tk.call("after", "info"):
                    root.after_cancel(timer)
                first = Path(temporary) / "设计 图纸.dwg"
                second = Path(temporary) / "参考图片.png"
                first.write_text("drawing", encoding="utf-8")
                second.write_bytes(b"image")
                event = type("DropEvent", (), {"data": root.tk.call("list", str(first), str(second))})()
                window._drop_files(event)
                self.assertEqual(window.attachments, [first.resolve(), second.resolve()])
                window.remove_attachment(first.resolve())
                self.assertEqual(window.attachments, [second.resolve()])
            finally:
                window.close_window()

    def test_long_input_attachments_history_and_image_preview(self):
        with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {"APPDATA": temporary}):
            root = app.tk.Tk()
            try:
                window = app.CodexGLMWindow(root)
                for timer in root.tk.call("after", "info"):
                    root.after_cancel(timer)
                run_ui_checks(window)
            finally:
                window.close_window()

    def test_reasoning_and_command_streams_keep_the_window_compact(self):
        with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {"APPDATA": temporary}):
            root = app.tk.Tk()
            try:
                window = app.CodexGLMWindow(root)
                for timer in root.tk.call("after", "info"):
                    root.after_cancel(timer)
                window.busy = True
                window.turn_started()
                payload = "内部推理内容" * 500
                for offset in range(0, len(payload), 7):
                    window.reasoning_delta(payload[offset:offset + 7])
                collapsed = window.chat.get("1.0", "end-1c")
                self.assertIn("正在思考…", collapsed)
                self.assertNotIn(payload[:100], collapsed)
                window.toggle_reasoning(None)
                self.assertIn(payload[:100], window.chat.get("1.0", "end-1c"))
                first_block = window.reasoning_blocks[0]
                window.agent_delta("第一段回答")
                window.toggle_reasoning_block(first_block)
                self.assertNotIn(payload[:100], window.chat.get("1.0", "end-1c"))
                self.assertIn("第一段回答", window.chat.get("1.0", "end-1c"))
                second_payload = "第二阶段思考" * 80
                window.reasoning_delta(second_payload)
                window.finish_reasoning()
                self.assertEqual(len(window.reasoning_blocks), 2)
                self.assertNotIn(second_payload, window.chat.get("1.0", "end-1c"))
                second_block = window.reasoning_blocks[1]
                window.agent_message_done()
                self.assertIn(second_block["tag"], window.chat.tag_names())
                window.toggle_reasoning_block(second_block)
                self.assertIn(second_payload, window.chat.get("1.0", "end-1c"))
                window.toggle_reasoning_block(second_block)
                self.assertNotIn(second_payload, window.chat.get("1.0", "end-1c"))
                before = window.events.size()
                for index in range(500):
                    window.activity_update("执行命令", f"line {index}")
                self.assertEqual(window.events.size(), before + 1)
                self.assertIn("line 499", window.events.get("end"))
            finally:
                window.close_window()

    def test_reasoning_card_and_command_rows_toggle_from_the_whole_row(self):
        with tempfile.TemporaryDirectory() as temporary, patch.dict(os.environ, {"APPDATA": temporary}):
            root = app.tk.Tk()
            try:
                window = app.CodexGLMWindow(root)
                for timer in root.tk.call("after", "info"):
                    root.after_cancel(timer)
                window.reasoning_delta("短摘要")
                block = window.reasoning_blocks[0]
                window.finish_reasoning()
                header_line_end = window.chat.index(f'{block["start"]} lineend')
                window._toggle_reasoning_at_index(header_line_end)
                self.assertTrue(block["expanded"], "blank space to the right of the summary should toggle the whole card")
                detail_line_end = window.chat.index(f'{block["start"]} + 1 line lineend')
                window._toggle_reasoning_at_index(detail_line_end)
                self.assertFalse(block["expanded"], "clicking blank space beside expanded details should collapse the card")

                window.command_update("cmd-1", "python --version", "Python 3.11", False)
                window.event_clicked(SimpleNamespace(y=2))
                row = window.command_row_ids["cmd-1"]
                self.assertTrue(window.events.get(row).startswith("▾ "))
                self.assertIn("python --version", window.command_detail_text.get("1.0", "end-1c"))
                window.command_update("cmd-1", "python --version", "Python 3.11", True)
                self.assertIn("命令已结束", window.command_detail_text.get("1.0", "end-1c"))
                window.event_clicked(SimpleNamespace(y=2))
                self.assertFalse(window.command_detail_frame.winfo_manager())
                self.assertTrue(window.events.get(row).startswith("› "))
            finally:
                window.close_window()


if __name__ == "__main__":
    unittest.main()
