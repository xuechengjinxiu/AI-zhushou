"""Question lifecycle and UI regression tests; no API connection required."""
import json
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import codex_glm_windows as app

QUESTIONS = [{"id": "style", "question": "沟通方式？", "options": [{"label": "简短直接"}, {"label": "多解释一点"}]},
             {"id": "scope", "question": "修改范围？"}]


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
