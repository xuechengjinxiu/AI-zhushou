"""Offline UI checks shared by source tests and the relocated Windows EXE."""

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
                title = window.history_list.get(window.history_row_ids.index("history-1"))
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
                if files:
                    assert window.attachment_bar.winfo_rooty() + window.attachment_bar.winfo_height() <= window.input.winfo_rooty()
                    assert len(window.attachment_cards.winfo_children()) == len(files)

        # A long queue stays bounded and every message remains visible by scrolling.
        window.busy = True
        for index in range(8):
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
        preview = window.image_preview
        preview.render()
        assert preview.image is not None and preview.photo is not None
        if sys.platform == "win32":
            assert bool(preview.window.attributes("-fullscreen"))
        else:
            assert preview.window.bind("<Escape>")
        preview.window.focus_force()
        pump_events()
        preview.window.event_generate("<Escape>")
        pump_events()
        assert not preview.window.winfo_exists()
        window.resume_thread({"cwd": str(directory), "turns": [{"items": [
            {"type": "imageView", "path": image.name},
            {"type": "imageView", "path": "https://example.com/image.png"},
        ]}]})
        assert len(window.image_buttons) == 1
        window.image_buttons[0].invoke()
        pump_events()
        assert window.image_preview.image is not None
        window.image_preview.close()
        window.show_image(directory / "不存在.png")
        pump_events()
        assert window.image_preview.image is None
        assert "无法读取" in window.image_preview.label.cget("text")
        window.image_preview.close()
        window.clear_chat()
        assert not window.image_buttons
        window.input.delete("1.0", "end")
