"""Offline integration test of native/dynamic questions on the bundled engine.

Uses an isolated CODEX_HOME and a localhost fake Responses API; no user key.
"""
import http.server
import json
import os
from pathlib import Path
import queue
import subprocess
import tempfile
import threading
import time


class Endpoint(http.server.BaseHTTPRequestHandler):
    bodies = []
    tools = []
    next_question = 0

    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.bodies.append(body)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        response = {"id": f"resp_{len(self.bodies)}", "object": "response", "status": "in_progress", "output": []}

        def event(kind, **data):
            self.wfile.write(("event: " + kind + "\ndata: " + json.dumps({"type": kind, **data}) + "\n\n").encode())
            self.wfile.flush()

        event("response.created", response=response)
        output = []
        if self.next_question < len(self.tools):
            index = self.next_question
            tool = self.tools[index]
            Endpoint.next_question += 1
            questions = [{"id": "style", "header": "偏好", "question": "你喜欢哪种方式？", "options": [
                {"label": "简短直接", "description": "简明表达"}, {"label": "多解释一点", "description": "附带说明"}]}]
            if tool == "request_user_input":
                questions[0].update(isOther=True, isSecret=False)
            item = {"id": f"fc_question_{index}", "type": "function_call", "call_id": f"call_question_{index}", "name": tool,
                    "arguments": json.dumps({"questions": questions}, ensure_ascii=False), "status": "completed"}
            event("response.output_item.added", output_index=0, item={**item, "arguments": "", "status": "in_progress"})
            event("response.function_call_arguments.delta", output_index=0, item_id=item["id"], delta=item["arguments"])
            event("response.output_item.done", output_index=0, item=item)
            output.append(item)
        event("response.completed", response={**response, "status": "completed", "output": output,
            "usage": {"input_tokens": 10, "output_tokens": 10, "total_tokens": 20}})


def main():
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Endpoint)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    binary = Path(os.environ.get("ZHUSHOU_APP_SERVER") or
                  Path(__file__).resolve().parents[3] / "work/codex-server/codex-app-server")
    with tempfile.TemporaryDirectory() as folder:
        args = [str(binary), "app-server", "--stdio"]
        config = {"model": '"glm-5.3-flash"', "model_provider": '"local_test"',
                  "model_providers.local_test.name": '"local"',
                  "model_providers.local_test.base_url": f'"http://127.0.0.1:{server.server_port}/v1"',
                  "model_providers.local_test.wire_api": '"responses"',
                  "model_providers.local_test.env_key": '"LOCAL_TEST_TOKEN"',
                  "features.default_mode_request_user_input": "true"}
        for key, value in config.items():
            args.extend(["-c", f"{key}={value}"])
        process = None
        messages = queue.Queue()

        def start():
            nonlocal process, messages
            messages = queue.Queue()
            process = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                       text=True, env={**os.environ, "CODEX_HOME": folder, "LOCAL_TEST_TOKEN": "dummy"})
            current_queue = messages
            def read(current):
                for line in current.stdout:
                    current_queue.put(json.loads(line))
            threading.Thread(target=read, args=(process,), daemon=True).start()
            send({"id": 1, "method": "initialize", "params": {
                "clientInfo": {"name": "questions_probe", "version": "1"}, "capabilities": {"experimentalApi": True}}})
            wait(lambda m: m.get("id") == 1)
            send({"method": "initialized"})

        def send(message):
            process.stdin.write(json.dumps(message, ensure_ascii=False) + "\n")
            process.stdin.flush()

        def wait(predicate):
            deadline = time.monotonic() + 20
            while time.monotonic() < deadline:
                try:
                    message = messages.get(timeout=0.5)
                except queue.Empty:
                    assert process.poll() is None, "engine exited"
                    continue
                assert "error" not in message, message
                if predicate(message):
                    return message
            raise AssertionError("engine response timed out")

        try:
            start()
            send({"id": 2, "method": "thread/start", "params": {"cwd": folder, "approvalPolicy": "never", "sandbox": "read-only",
                "dynamicTools": [{"type": "function", "name": "ask_user", "description": "Ask the user",
                    "inputSchema": {"type": "object", "properties": {"questions": {"type": "array", "items": {"type": "object"}}}, "required": ["questions"]}}]}})
            thread = wait(lambda m: m.get("id") == 2)["result"]["thread"]["id"]
            for index, tool in enumerate(["ask_user", "request_user_input", "ask_user"]):
                if index == 2:
                    process.terminate()
                    process.wait(timeout=5)
                    start()
                    send({"id": 3, "method": "thread/resume", "params": {"threadId": thread}})
                    wait(lambda m: m.get("id") == 3)
                Endpoint.tools = [tool, "request_user_input"] if index == 0 else [tool]
                Endpoint.next_question = 0
                first_body = len(Endpoint.bodies)
                send({"id": 10 + index, "method": "turn/start", "params": {"threadId": thread, "input": [{"type": "text", "text": "Ask my preference and continue."}]}})
                replies = []
                for number, pending_tool in enumerate(Endpoint.tools):
                    method = "item/tool/call" if pending_tool == "ask_user" else "item/tool/requestUserInput"
                    request = wait(lambda m: m.get("method") == method and "id" in m)
                    assert request["params"].get("questions", [{"id": "style"}])[0]["id"] == "style"
                    reply = f"第{index}-{number}个回答"
                    replies.append(reply)
                    answers = {"answers": {"style": {"answers": [reply]}}}
                    result = {"success": True, "contentItems": [{"type": "inputText", "text": json.dumps(answers, ensure_ascii=False)}]} if pending_tool == "ask_user" else answers
                    send({"id": request["id"], "result": result})
                finished = wait(lambda m: m.get("method") == "turn/completed")
                assert finished["params"]["turn"]["status"] == "completed", finished
                for number, reply in enumerate(replies):
                    assert reply in json.dumps(Endpoint.bodies[first_body + number + 1], ensure_ascii=False), reply
                print("PASS", "+".join(Endpoint.tools), "resumed" if index == 2 else "same turn", "answers reach model and turn completes")
        finally:
            if process and process.poll() is None:
                process.terminate()
                process.wait(timeout=5)
            server.shutdown()


if __name__ == "__main__":
    main()
