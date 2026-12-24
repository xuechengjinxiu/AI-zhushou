"""Offline UI checks shared by source tests and the relocated Windows EXE."""

from io import StringIO
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace


def run_ui_checks(window) -> None:
    from PIL import Image

    root = window.window
    root.deiconify()
    def pump_events() -> None:
        if sys.platform == "win32":
            root.update()
            return
        root.update_idletasks()
        root.after(150, root.quit)
        root.mainloop()
        root.update_idletasks()

    long_text = "\n".join(f"第 {n} 行：建筑参考图、楼层和关键尺寸。" for n in range(1, 41))
    with tempfile.TemporaryDirectory(prefix="zhushui-ui-") as temporary:
        directory = Path(temporary)
        image = directory / "建模 截图 #1.png"
        Image.new("RGB", (640, 360), "#327dc3").save(image)
        note = directory / "说明.txt"
        note.write_text("尺寸说明", encoding="utf-8")
        window.update_history([{"id": "history-1", "cwd": str(directory),
                                "preview": "这是办公建筑\r\n说明：参考图纸\u2028" + "很长的任务标题" * 20}])
        for width in (1040, 1380):
            root.geometry(f"{width}x760")
            for files in ([], [note], [image], [image, note]):
                window.attachments = files
                window.update_attachment_label()
                window.input.delete("1.0", "end")
                window.input.insert("1.0", long_text)
                pump_events()
                window.fit_history_titles()
                title = window.history_buttons["history-1"].cget("text")
                assert "\n" not in title and "\r" not in title and "\u2028" not in title
                assert title.endswith("…"), title
                assert not window.input_scrollbar.winfo_ismapped()
                assert window.chat_scrollbar.winfo_ismapped()
                assert window.history_scrollbar.winfo_ismapped()
                assert window.events_scrollbar.winfo_ismapped()
                assert window.chat_scrollbar.winfo_width() <= 10
                assert window.history_scrollbar.winfo_width() <= 10
                window.input.yview_moveto(0)
                root.update_idletasks()
                assert window.input.yview()[0] == 0
                window.input.yview_moveto(1)
                root.update_idletasks()
                assert window.input.yview()[0] > 0 and window.input.yview()[1] > 0.99
                assert window.input.get("1.0", "end-1c") == long_text
                bottom = window.input.winfo_rooty() + window.input.winfo_height()
                for control in (window.permission_combo, window.model_combo, window.send_button):
                    assert control.winfo_rooty() >= bottom
                    assert control.winfo_rootx() + control.winfo_width() <= root.winfo_rootx() + root.winfo_width()
                assert window.permission_combo.winfo_rootx() + window.permission_combo.winfo_width() <= window.model_combo.winfo_rootx()
                assert window.project_button.winfo_rooty() < window.composer_shell.winfo_rooty()
                assert window.brand_label.cget("text") == "AI筑手"
                assert window.sidebar_toggle.winfo_exists()
                window.toggle_sidebar()
                pump_events()
                assert window.sidebar_collapsed and window.collapsed_sidebar_toggle.winfo_ismapped()
                window.toggle_sidebar()
                pump_events()
                assert not window.sidebar_collapsed and not window.collapsed_sidebar_toggle.winfo_ismapped()
                assert "推理" not in window.model_combo.cget("text")
                root.lift()
                root.focus_force()
                pump_events()
                window.show_model_selector()
                pump_events()
                assert window.selector_popup is not None and window.selector_popup.winfo_exists()
                assert window.selector_popup.winfo_reqheight() > 250
                window._close_model_selector()
                if files:
                    assert window.attachment_bar.winfo_rooty() + window.attachment_bar.winfo_height() <= window.input.winfo_rooty()
                    assert len(window.attachment_cards.winfo_children()) == len(files)

        # The queue stays compact with one item and scrolls when it grows.
        window.busy = True
        window.queue_pending_direction([{"type": "text", "text": "排队问题 0"}], "排队问题 0")
        pump_events()
        assert window.pending_scrollbar.winfo_height() <= window.pending_canvas.winfo_height() + 2
        assert window.pending_bar.winfo_height() <= (window.pending_canvas.winfo_height()
                                                   + window.pending_action.winfo_height() + 50)
        assert window.pending_rows.winfo_children()[0].winfo_rooty() == window.pending_canvas.winfo_rooty()
        for index in range(1, 8):
            window.queue_pending_direction([{"type": "text", "text": f"排队问题 {index}"}], f"排队问题 {index}")
        pump_events()
        assert len(window.pending_rows.winfo_children()) == 8
        assert window.pending_canvas.winfo_height() <= 110
        window.pending_canvas.yview_moveto(1)
        pump_events()
        assert window.pending_canvas.yview()[0] > 0
        window.pending_rows.winfo_children()[1].winfo_children()[0].invoke()
        assert len(window.pending_direction_queue) == 7
        assert window.pending_direction_queue[1]["display"] == "排队问题 2"
        window.clear_pending_direction()
        window.busy = False
        pump_events()
        assert not window.pending_bar.winfo_ismapped()

        window.attachments = [image, note]
        window.update_attachment_label()
        window.remove_attachment(image)
        pump_events()
        assert window.attachments == [note]
        assert len(window.attachment_cards.winfo_children()) == 1

        many_threads = [
            {"id": f"history-{index}", "cwd": str(directory), "preview": f"历史任务 {index}"}
            for index in range(80)
        ]
        window.update_history(many_threads)
        window.chat.configure(state="normal")
        window.chat.insert("end", "\n".join(f"会话内容 {index}" for index in range(160)))
        window.chat.configure(state="disabled")
        for index in range(160):
            window.events.insert("end", f"工作记录 {index}")
        pump_events()
        for scrollbar in (window.chat_scrollbar, window.history_scrollbar, window.events_scrollbar):
            assert scrollbar.itemcget(scrollbar.thumb, "state") == "normal"
            assert scrollbar.thumb_bottom > scrollbar.thumb_top
        window.chat.yview_moveto(0)
        window.history_list.yview_moveto(0)
        window.events.yview_moveto(0)
        pump_events()
        assert window.chat.yview()[0] == 0
        assert window.history_list.yview()[0] == 0
        assert window.events.yview()[0] == 0
        window.chat.yview_moveto(1)
        window.history_list.yview_moveto(1)
        window.events.yview_moveto(1)
        pump_events()
        assert window.chat.yview()[1] > 0.99
        assert window.history_list.yview()[1] > 0.99
        assert window.events.yview()[1] > 0.99

        # New output follows the tail only while the reader is there.
        window.chat.yview_moveto(0.4)
        window.events.yview_moveto(0.4)
        pump_events()
        read_line = window.chat.index("@0,0")
        read_event = window.events.nearest(0)
        for index in range(20):
            window.inline_event("任务进行中", f"输出 {index}")
            window.agent_delta(f"新回复 {index}\n")
        pump_events()
        assert window.chat.index("@0,0") == read_line
        assert window.events.nearest(0) == read_event
        window.chat.yview_moveto(1)
        window.events.yview_moveto(1)
        pump_events()
        for index in range(20):
            window.inline_event("最新输出", str(index))
        pump_events()
        assert window.chat.yview()[1] > 0.99
        assert window.events.yview()[1] > 0.99

        pane_width = window.panes.winfo_width()
        left_sash = window.panes.sash_coord(0)[0]
        window.panes.sash_place(0, left_sash + 28, 0)
        pump_events()
        assert window.panes.sash_coord(0)[0] >= left_sash + 20
        window.panes.sash_place(0, 1, 0)
        pump_events()
        assert window.panes.sash_coord(0)[0] >= 190
        window.panes.sash_place(0, left_sash, 0)
        window.panes.sash_place(1, pane_width - 1, 0)
        pump_events()
        assert pane_width - window.panes.sash_coord(1)[0] >= 215
        window.panes.sash_place(1, pane_width - 320, 0)
        pump_events()

        window.command_update("ui-check-command", "python --version", "Python 3.11", False)
        command_row = window.command_row_ids["ui-check-command"]
        pump_events()
        command_bounds = window.events.bbox(command_row)
        assert command_bounds is not None
        command_click = SimpleNamespace(y=command_bounds[1] + command_bounds[3] // 2)
        window.event_clicked(command_click)
        assert window.expanded_command_index == command_row
        assert window.events.get(command_row).startswith("▾ ")
        assert "python --version" in window.command_detail_text.get("1.0", "end-1c")
        window.command_update("ui-check-command", "python --version", "Python 3.11", True)
        assert "命令已结束" in window.command_detail_text.get("1.0", "end-1c")
        window.event_clicked(command_click)
        assert window.expanded_command_index is None
        assert window.events.get(command_row).startswith("› ")

        window.current_assistant = True
        window.activity_update("修改文件", "已生成补丁")
        window.command_update("ui-check-command", "python --version", "Python 3.11", True)
        assert window.current_assistant
        window.chat.configure(state="normal")
        window.chat.delete("1.0", "end")
        window.chat.insert("end", "前一段回答")
        window.chat.configure(state="disabled")
        window.current_assistant = False
        window.agent_delta("后一段回答")
        assert window.chat.get("1.0", "end-1c") == "前一段回答\n\nAI筑手\n后一段回答"
        window.inline_event("执行状态")
        assert "后一段回答\n\n✓ 执行状态\n" in window.chat.get("1.0", "end-1c")

        assert not window.marquee_active
        window.busy = True
        window.turn_started()
        pump_events()
        assert window.marquee_active and window.marquee_timer is not None
        assert all(window.marquee.itemcget(item, "state") == "normal" for item in window.marquee_items)
        window.turn_completed("completed")
        assert not window.marquee_active and window.marquee_timer is None
        assert all(window.marquee.itemcget(item, "state") == "hidden" for item in window.marquee_items)

        first_reasoning = "第一阶段思考内容" * 30
        second_reasoning = "第二阶段思考内容" * 30
        window.busy = True
        window.turn_started()
        window.reasoning_delta(first_reasoning)
        first_block = window.reasoning_blocks[-1]
        pump_events()
        summary_bounds = window.chat.bbox(first_block["start"])
        assert summary_bounds is not None
        window._chat_reasoning_clicked(SimpleNamespace(
            x=window.chat.winfo_width() - 8,
            y=summary_bounds[1] + summary_bounds[3] // 2,
        ))
        assert first_block["expanded"]
        pump_events()
        detail_bounds = window.chat.bbox(f'{first_block["start"]} + 1 line')
        assert detail_bounds is not None
        window._chat_reasoning_clicked(SimpleNamespace(
            x=window.chat.winfo_width() - 8,
            y=detail_bounds[1] + detail_bounds[3] // 2,
        ))
        assert not first_block["expanded"]
        window.toggle_reasoning_block(first_block)
        assert first_reasoning in window.chat.get("1.0", "end-1c")
        window.agent_delta("阶段回答")
        window.toggle_reasoning_block(first_block)
        assert first_reasoning not in window.chat.get("1.0", "end-1c")
        window.reasoning_delta(second_reasoning)
        second_block = window.reasoning_blocks[-1]
        assert second_block is not first_block
        window.turn_completed("completed")
        assert second_block["tag"] in window.chat.tag_names()
        window.toggle_reasoning_block(second_block)
        assert second_reasoning in window.chat.get("1.0", "end-1c")
        window.toggle_reasoning_block(second_block)
        assert second_reasoning not in window.chat.get("1.0", "end-1c")

        window.client.workspace = str(directory)
        window.client._notification("item/started", {"item": {"type": "imageView", "path": str(image)}})
        assert len(window.image_buttons) == 1
        window.image_buttons[-1].invoke()
        pump_events()
        editor = window.image_editor
        editor.render()
        assert editor.image is not None and editor.photo is not None
        def check_artwork():
            x, y, w, h = editor.rect
            cx, cy = x + w / 2, y + h / 2
            items = editor.canvas.find_overlapping(cx, cy, cx, cy)
            assert "artwork" in editor.canvas.gettags(items[-1])
            root = editor.frame
            control = editor.controls
            hit = root.winfo_containing(control.winfo_rootx() + 3, control.winfo_rooty() + 3)
            assert hit is not None and str(hit).startswith(str(control))
        check_artwork()
        assert str(editor.frame) in tuple(map(str,window.panes.panes()))
        assert str(window.inspector_panel) not in tuple(map(str,window.panes.panes()))
        artwork = editor.canvas.find_withtag("artwork")
        for tool in ("框选", "涂抹", "画笔"):
            editor.tool.set(tool)
            x, y, w, h = editor.rect
            editor.begin(SimpleNamespace(x=x+w*0.2,y=y+h*0.25))
            editor.end(SimpleNamespace(x=x+w*0.4,y=y+h*0.5))
        check_artwork()
        editor.render()
        assert editor.canvas.find_withtag("artwork") == artwork and len(artwork) == 1
        assert len(editor.marks) == 3
        editor.prompt.insert("1.0", "把选中区域改成红色")
        args = editor.export()
        assert args["quality"] == "1K"
        with Image.open(args["image_paths"][0]) as base, Image.open(args["mask_path"]) as mask:
            assert base.size == mask.size
            assert set(mask.getdata()) == {0,255}
            assert mask.getpixel((round(mask.width*0.3),round(mask.height*0.35))) == 255
            assert mask.getpixel((0,0)) == 0
        assert len(args["image_paths"]) == 2
        editor.undo(); assert len(editor.marks) == 2
        editor.clear(); assert not editor.marks
        window.preview_image(editor.path)
        pump_events()
        preview = window.image_preview
        preview.render()
        assert preview.image is not None and preview.photo is not None
        preview.close()
        editor.close()
        assert str(window.inspector_panel) in tuple(map(str,window.panes.panes()))
        window.resume_thread({"cwd": str(directory), "turns": [{"items": [
            {"type": "imageView", "path": image.name},
            {"type": "imageView", "path": "https://example.com/image.png"},
        ]}]})
        assert len(window.image_buttons) == 1
        window.image_buttons[0].invoke()
        pump_events()
        assert window.image_editor.image is not None
        window.image_editor.close()
        window.show_image(directory / "不存在.png")
        pump_events()
        assert window.image_editor.image is None
        assert "无法读取" in window.image_editor.status.cget("text")
        window.image_editor.close()
        window.clear_chat()
        assert not window.image_buttons
        window.input.delete("1.0", "end")
        run_history_group_check(window, directory)
        run_retry_check(window, image)
        run_question_check(window)


def run_question_check(window) -> None:
    client = window.client
    original_stdin, original_busy = client.stdin, window.busy
    window.clear_chat()
    window.busy = True
    params = {"questions": [{"id": "style", "question": "请填写下一步"}]}
    try:
        client._handle({"id": 701, "method": "item/tool/requestUserInput", "params": params})
        window.agent_delta("执行记录\n" * 80)
        client._handle({"id": 702, "method": "item/tool/call", "params": {"tool": "ask_user", "arguments": params}})
        first, second = window.question_cards.values()
        assert window.pending_questions_button.cget("text") == "待回答 (2)"
        window.chat.yview_moveto(1)
        window.pending_questions_button.invoke()
        assert window.chat.yview()[0] < 0.5
        first.values[0][1].set("第一张")
        client.stdin = None
        first.send_button.invoke()
        assert first.status.get() == "回复未发送" and "701" in client.pending_user_questions
        assert first.values[0][1].get() == "第一张"
        pipe = StringIO()
        client.stdin = pipe
        first.send_button.invoke()
        assert first.status.get() == "已发送" and second.on_submit is not None
        assert window.status.cget("text") == "● 等待你的回答"
        assert window.pending_questions_button.cget("text") == "待回答 (1)"
        client._notification("serverRequest/resolved", {"requestId": 701})
        second.values[0][1].set("第二张")
        second.send_button.invoke()
        assert not window.question_cards and not window.pending_questions_button.winfo_manager()
        first_reply, second_reply = map(json.loads, pipe.getvalue().splitlines())
        assert first_reply == {"id": 701, "result": {"answers": {"style": {"answers": ["第一张"]}}}}
        assert second_reply["id"] == 702
        assert json.loads(second_reply["result"]["contentItems"][0]["text"])["answers"]["style"]["answers"] == ["第二张"]
    finally:
        client.stdin, window.busy = original_stdin, original_busy
        client.cancel_watchdog()
        window.clear_chat()


def run_history_group_check(window, directory: Path) -> None:
    from unittest.mock import patch

    project = directory / "first" / "同名项目"
    other = directory / "second" / project.name
    window._render_history([
        {"id": "group-a-1", "cwd": str(project), "preview": "第一段"},
        {"id": "group-b-1", "cwd": str(other), "preview": "另一项目"},
        {"id": "group-a-2", "cwd": str(project / "."), "preview": "第二段"},
        {"id": "general", "cwd": "", "preview": "通用历史"},
    ])
    a_key = window._history_path(str(project))
    b_key = window._history_path(str(other))
    assert list(window.history_groups) == [a_key, b_key, window.general_history_path]
    assert window.history_buttons["group-a-2"].grid_info()["row"] < window.history_headers[b_key][0].grid_info()["row"]
    with patch.object(window, "open_task_window") as open_task:
        window.history_headers[a_key][3].invoke()
        open_task.assert_called_once_with(workspace=project)
    client = window.client
    previous_process, previous_send = client.process, client.send
    previous_initialized, previous_thread = client.initialized, client.thread_id
    calls = []
    client.process = SimpleNamespace(poll=lambda: None)
    client.send = calls.append
    client.initialized = True
    try:
        with patch("tkinter.messagebox.askyesno", return_value=True) as confirm:
            window.running_thread_ids.add("group-a-1")
            try:
                window.delete_history_group(a_key)
                confirm.assert_not_called()
            finally:
                window.running_thread_ids.discard("group-a-1")
            # On Windows, posting a native menu can block until pointer input.
            with patch.object(window, "_popup_history_menu") as popup:
                window.history_headers[a_key][2].invoke()
                menu = popup.call_args.args[0]
                try:
                    menu.invoke("删除此组的全部历史会话")
                finally:
                    menu.destroy()
            confirm.assert_called_once()
        deletes = [call for call in calls if call["method"] == "thread/delete"]
        assert [call["params"]["threadId"] for call in deletes] == ["group-a-1", "group-a-2"]
        with patch.object(window, "history_deleted", wraps=window.history_deleted) as completed:
            client._handle({"id": deletes[1]["id"], "error": {"message": "模拟删除失败"}})
            completed.assert_not_called()
            client._handle({"id": deletes[0]["id"], "result": {}})
            completed.assert_called_once_with({"group-a-2": "模拟删除失败", "group-a-1": None})
        assert not window.deleting_history_ids
        from codex_glm_windows import REASONING_OPTIONS
        assert "极高" in [label for _, label in REASONING_OPTIONS]
        with patch.object(client, "model_progress"), patch.object(window, "turn_started"):
            client.thread_id = "group-reasoning-test"
            window.reasoning_var.set("极高")
            window.reasoning_changed()
            client.send_turn([{"type": "text", "text": "测试"}])
            assert calls[-1]["params"]["effort"] == "xhigh"
    finally:
        client.process, client.send, client.initialized = previous_process, previous_send, previous_initialized
        client.thread_id = previous_thread
        window.clear_chat()


def run_retry_check(window, image: Path) -> None:
    client = window.client
    original_process, original_send = client.process, client.send
    calls = []
    client.process = SimpleNamespace(poll=lambda: None)
    client.send = calls.append
    client.initialized = True
    try:
        client.request("thread/resume", {}, "resume")
        client._handle({"id": calls[-1]["id"], "result": {"thread": {
            "id": "retry-test", "cwd": str(image.parent), "turns": [
                {"id": "first", "items": [
                    {"type": "userMessage", "content": [{"type": "text", "text": "保留这条消息"}]},
                    {"type": "agentMessage", "text": "保留这条回复"},
                ]},
                {"id": "last", "status": "failed", "items": [
                    {"type": "userMessage", "content": [
                        {"type": "text", "text": "旧的最后一条消息"},
                        {"type": "localImage", "path": str(image)},
                    ]},
                    {"type": "agentMessage", "text": "这里是旧结果"},
                ]},
            ],
        }}})
        window.retry_widget.invoke()
        assert window.retry_editor.get("1.0", "end-1c") == "旧的最后一条消息"
        window.retry_cancel.invoke()
        assert len(calls) == 1
        window.retry_widget.invoke()
        window.retry_editor.delete("1.0", "end")
        window.retry_editor.insert("1.0", "改过的最后一条消息")
        window.input.insert("1.0", "保留主输入框草稿")
        window.retry_send.invoke()
        assert calls[-1]["method"] == "thread/revert"
        assert calls[-1]["params"]["beforeTurnId"] == "last"
        client._handle({"id": calls[-1]["id"], "error": {"message": "thread/revert only supports paginated threads"}})
        assert calls[-1]["method"] == "thread/rollback"
        client._handle({"id": calls[-1]["id"], "error": {"message": "测试撤回失败"}})
        assert not any(call["method"] == "turn/start" for call in calls)
        assert "这里是旧结果" in window.chat.get("1.0", "end-1c")
        assert window.retry_editor.get("1.0", "end-1c") == "改过的最后一条消息"
        window.retry_send.invoke()
        reply = {"id": calls[-1]["id"], "result": {"thread": {"id": "retry-test", "turns": []}}}
        client._handle(reply)
        client._handle(reply)
        starts = [call for call in calls if call["method"] == "turn/start"]
        assert len(starts) == 1
        assert starts[0]["params"]["input"] == [
            {"type": "text", "text": "改过的最后一条消息"},
            {"type": "localImage", "path": str(image)},
        ]
        transcript = window.chat.get("1.0", "end-1c")
        assert "保留这条消息" in transcript and "保留这条回复" in transcript
        assert "旧的最后一条消息" not in transcript and "这里是旧结果" not in transcript
        assert transcript.count("改过的最后一条消息") == 1
        assert window.input.get("1.0", "end-1c") == "保留主输入框草稿"
        client._handle({"id": starts[0]["id"], "result": {"turn": {"id": "retried"}}})
        client._notification("turn/completed", {"threadId": "retry-test", "turn": {"id": "retried", "status": "failed"}})
        assert window.retry_widget is not None
    finally:
        client.process, client.send = original_process, original_send
        window.clear_chat()
        window.input.delete("1.0", "end")
