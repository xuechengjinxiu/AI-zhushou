"""Question lifecycle and UI regression tests; no API connection required."""
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import codex_glm_windows as app

QUESTIONS = [{"id": "style", "question": "沟通方式？", "options": [{"label": "简短直接"}, {"label": "多解释一点"}]},
             {"id": "scope", "question": "修改范围？"}]


class ContextWindowSettingsTests(unittest.TestCase):
    def test_missing_file_is_created_with_defaults_and_reloaded(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "context-settings.json"
            self.assertEqual(app.load_context_window_settings(Path(directory), "glm-5.3-flash"),
                             (128_000, 112_000))
            self.assertEqual(json.loads(path.read_text(encoding="utf-8")), {
                "model_context_window": 128_000,
                "model_auto_compact_token_limit": 112_000,
                "model_context_limits": {},
            })
            path.write_text(json.dumps({
                "model_context_window": 65_536,
                "model_auto_compact_token_limit": 60_000,
            }), encoding="utf-8")
            self.assertEqual(app.load_context_window_settings(Path(directory), "gpt-6.1-sol"),
                             (65_536, 60_000))

    def test_compact_limit_must_be_inside_context_window(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "context-settings.json"
            for compact in (0, -1, 128_000, 128_001, True):
                path.write_text(json.dumps({
                    "model_context_window": 128_000,
                    "model_auto_compact_token_limit": compact,
                }), encoding="utf-8")
                with self.subTest(compact=compact), self.assertRaises(ValueError):
                    app.load_context_window_settings(Path(directory), "glm-5.3-flash")

    def test_selected_model_limit_is_enforced_when_declared(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "context-settings.json"
            path.write_text(json.dumps({
                "model_context_window": 65_536,
                "model_auto_compact_token_limit": 60_000,
                "model_context_limits": {"gpt-6.1-sol": 32_768},
            }), encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "上下文上限是 32768"):
                app.load_context_window_settings(Path(directory), "gpt-6.1-sol")
            self.assertEqual(app.load_context_window_settings(Path(directory), "another-model"),
                             (65_536, 60_000))

    def test_malformed_and_out_of_range_values_are_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "context-settings.json"
            path.write_text("{bad json", encoding="utf-8")
            with self.assertRaises(ValueError):
                app.load_context_window_settings(Path(directory), "glm-5.3-flash")
            for window in (True, 0, 1_023, 2_000_001, "128000"):
                path.write_text(json.dumps({
                    "model_context_window": window,
                    "model_auto_compact_token_limit": 100,
                }), encoding="utf-8")
                with self.subTest(window=window), self.assertRaises(ValueError):
                    app.load_context_window_settings(Path(directory), "glm-5.3-flash")


class UserQuestionProtocolTests(unittest.TestCase):
    def setUp(self):
        self.ui = SimpleNamespace(root=Mock(), busy=True, server_request=Mock(), close_user_questions=Mock())
        self.client = app.AppServerClient(self.ui)
        self.client.response = Mock(return_value=True)

    def test_native_multi_question_response_once(self):
        self.client._handle({"method": "item/tool/requestUserInput", "id": 701, "params": {"questions": QUESTIONS}})
        self.ui.server_request.assert_called_once()
        self.assertIsNone(self.client.watchdog)
        answers = {"style": {"answers": ["简短直接"]}, "scope": {"answers": ["当前项目"]}}
        self.client.answer_user_questions(701, answers)
        self.client.response.assert_called_once_with(701, {"answers": answers})
        self.client.answer_user_questions(701, answers)
        self.client.response.assert_called_once()

    def test_dynamic_call_with_string_arguments_and_skip(self):
        self.client._dynamic_tool(702, {"tool": "ask_user", "arguments": json.dumps({"questions": QUESTIONS})})
        self.client.answer_user_questions(702, {"style": {"answers": []}, "scope": {"answers": []}})
        result = self.client.response.call_args.args[1]
        self.assertTrue(result["success"])
        self.assertEqual(json.loads(result["contentItems"][0]["text"])["answers"]["style"]["answers"], [])

    def test_resolved_and_stopped_requests_cannot_be_answered(self):
        self.client.request_user_questions(703, {"questions": QUESTIONS})
        self.client._notification("serverRequest/resolved", {"requestId": 703})
        self.client.answer_user_questions(703, {})
        self.client.response.assert_not_called()
        self.client.request_user_questions(704, {"questions": QUESTIONS})
        self.client.stop()
        self.client.answer_user_questions(704, {})
        self.client.response.assert_not_called()
        self.ui.close_user_questions.assert_called()

    def test_waiting_for_input_pauses_watchdog(self):
        self.client.request_user_questions(705, {"questions": QUESTIONS})
        self.client.model_progress()
        self.assertIsNone(self.client.watchdog)
        self.client.answer_user_questions(705, {})
        self.assertIsNotNone(self.client.watchdog)

    def test_broken_pipe_keeps_answer_retryable_and_waiting(self):
        self.client.request_user_questions(708, {"questions": QUESTIONS})
        self.client.response.side_effect = [False, True]
        answers = {"style": {"answers": ["简短直接"]}}
        self.assertFalse(self.client.answer_user_questions(708, answers))
        self.assertIsNone(self.client.watchdog)
        self.assertTrue(self.client.answer_user_questions(708, answers))
        self.assertFalse(self.client.answer_user_questions(708, answers))
        self.assertEqual(self.client.response.call_count, 2)

    def test_invalid_and_foreign_requests_do_not_show_cards(self):
        self.client.request_user_questions(706, {"questions": [QUESTIONS[0], QUESTIONS[0]]}, True)
        self.assertFalse(self.client.response.call_args.args[1]["success"])
        self.client._handle({"method": "item/tool/requestUserInput", "id": 707,
                             "params": {"threadId": "other", "questions": QUESTIONS}})
        self.ui.server_request.assert_not_called()


class UserQuestionCardTests(unittest.TestCase):
    def test_options_freeform_skip_and_disabled_cards(self):
        root = app.tk.Tk()
        root.withdraw()
        try:
            submit = Mock(return_value=True)
            card = app.UserQuestionCard(root, QUESTIONS, submit)
            card.submit()
            submit.assert_not_called()
            card.values[0][0].set("简短直接")
            card.values[1][1].set("当前项目")
            card.submit()
            self.assertEqual(submit.call_args.args[0], {"style": {"answers": ["简短直接"]}, "scope": {"answers": ["当前项目"]}})
            card.submit()
            submit.assert_called_once()
            self.assertTrue(all(str(control.cget("state")) == "disabled" for control in card.controls))
            custom = app.UserQuestionCard(root, QUESTIONS[:1], submit)
            custom.values[0][0].set("简短直接")
            custom.values[0][1].set("自定义方式")
            custom.submit()
            self.assertEqual(submit.call_args.args[0]["style"]["answers"], ["自定义方式"])
            skip = app.UserQuestionCard(root, QUESTIONS, submit)
            skip.submit(True)
            self.assertEqual(submit.call_args.args[0]["style"]["answers"], [])
        finally:
            root.destroy()


if __name__ == "__main__":
    unittest.main()
