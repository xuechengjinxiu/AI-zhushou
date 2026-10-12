"""Exercise the bundled engine against a local fake Responses endpoint. No real key."""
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
    calls = 0
    mode = "disconnect"

    def log_message(self, *_):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        type(self).calls += 1
        if self.mode in {"503", "401"}:
            self.send_response(int(self.mode))
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"error":{"message":"local test unavailable"}}')
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        response = {"id": "resp_local", "object": "response", "status": "in_progress", "output": []}
        self.event("response.created", {"response": response})
        if self.mode == "recover" and self.calls > 2:
            self.event("response.completed", {"response": {**response, "status": "completed",
                "usage": {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2}}})
        elif self.mode == "idle":
            time.sleep(3)

    def event(self, event, payload):
        self.wfile.write(("event: " + event + "\ndata: " + json.dumps({"type": event, **payload}) + "\n\n").encode())
        self.wfile.flush()


def probe(mode):
    Endpoint.mode = mode
    Endpoint.calls = 0
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Endpoint)
    port = server.server_port
    if mode == "refused":
        server.server_close()
    else:
        threading.Thread(target=server.serve_forever, daemon=True).start()
    binary = Path(__file__).resolve().parents[2] / "codex-server/codex-app-server"
    with tempfile.TemporaryDirectory(prefix="zhushui-retry-") as temporary:
        args = [str(binary), "app-server", "--stdio"]
        overrides = {
            "model": '"glm-5.3-flash"', "model_provider": '"local_test"',
            "model_providers.local_test.name": '"local retry test"',
            "model_providers.local_test.base_url": f'"http://127.0.0.1:{port}/v1"',
            "model_providers.local_test.wire_api": '"responses"',
            "model_providers.local_test.env_key": '"LOCAL_TEST_TOKEN"',
            "model_providers.local_test.request_max_retries": "0",
            "model_providers.local_test.stream_max_retries": "5",
            "model_providers.local_test.stream_idle_timeout_ms": "1000",
        }
        for key, value in overrides.items():
            args += ["-c", f"{key}={value}"]
        env = {**os.environ, "CODEX_HOME": temporary, "LOCAL_TEST_TOKEN": "dummy-local-test"}
        process = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, env=env)
        messages = queue.Queue()

        def read():
            for line in process.stdout:
                try:
                    messages.put(json.loads(line))
                except ValueError:
                    pass

        threading.Thread(target=read, daemon=True).start()

        def send(method, params, request_id=None):
            message = {"method": method, "params": params}
            if request_id is not None:
                message["id"] = request_id
            process.stdin.write(json.dumps(message) + "\n")
            process.stdin.flush()

        deadline = time.monotonic() + 70
        retries = []
        final = None
        try:
            send("initialize", {"clientInfo": {"name": "retry_test", "version": "1"}}, 1)
            while time.monotonic() < deadline:
                try:
                    message = messages.get(timeout=1)
                except queue.Empty:
                    continue
                if "error" in message and "id" in message:
                    raise AssertionError(message["error"])
                if message.get("id") == 1:
                    send("initialized", {})
                    send("thread/start", {"cwd": temporary, "approvalPolicy": "never", "sandbox": "read-only"}, 2)
                elif message.get("id") == 2:
                    thread = message["result"]["thread"]["id"]
                    send("turn/start", {"threadId": thread, "input": [{"type": "text", "text": "Say OK"}]}, 3)
                elif message.get("method") == "error":
                    params = message["params"]
                    retries.append(params["willRetry"])
                    print(mode, "error", json.dumps(params, ensure_ascii=False), flush=True)
                elif message.get("method") == "turn/completed":
                    final = message["params"]["turn"]["status"]
                    break
            print(mode, "calls", Endpoint.calls, "willRetry", retries, "final", final, flush=True)
            assert final == ("completed" if mode == "recover" else "failed"), (mode, final)
            assert len([x for x in retries if x]) <= 5
            if mode == "recover":
                assert Endpoint.calls == 3 and retries == [True, True]
            elif mode == "401":
                # The bundled engine retries even auth errors; the desktop
                # client deliberately interrupts these instead (Swift test).
                assert retries == [True] * 5 + [False]
            elif mode in {"disconnect", "idle"}:
                assert retries == [True] * 5 + [False]
        finally:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
            if mode != "refused":
                server.shutdown()


if __name__ == "__main__":
    import sys
    for scenario in sys.argv[1:] or ["disconnect", "recover", "503", "idle"]:
        probe(scenario)
