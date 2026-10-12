#!/usr/bin/env node

const { execFileSync, spawn } = require("child_process");
const path = require("path");

const threadId = process.argv[2];
if (!threadId) throw new Error("usage: probe_history_compaction.js THREAD_ID");
const model = process.env.CODEX_GLM_PROBE_MODEL || "gpt-5.6-sol";
const idleTimeoutMs = Number(process.env.CODEX_GLM_PROBE_IDLE_TIMEOUT_MS || "300000");
const probeTimeoutMs = Number(process.env.CODEX_GLM_PROBE_TIMEOUT_MS || "420000");

const projectRoot = path.resolve(__dirname, "../../..");
const executable = path.join(projectRoot, "outputs/筑水帮手.app/Contents/Resources/codex-app-server");
const codexHome = path.join(process.env.HOME, "Library/Application Support/CodexGLM");
const settings = path.join(codexHome, "api-settings.plist");
const token = execFileSync("/usr/bin/plutil", ["-extract", "apiKey", "raw", settings], { encoding: "utf8" }).trim();

const child = spawn(executable, [
  "app-server", "--stdio",
  "--disable", "code_mode_host",
  "--disable", "remote_compaction_v2",
  "-c", `stream_idle_timeout_ms=${idleTimeoutMs}`,
], {
  env: { ...process.env, CODEX_HOME: codexHome, TOAPIS_TOKEN: token, NO_COLOR: "1" },
  stdio: ["pipe", "pipe", "inherit"],
});

let buffer = "";
let forkId = null;
let compactTurnId = null;
let finished = false;
const send = (message) => child.stdin.write(`${JSON.stringify(message)}\n`);
const cleanup = (exitCode) => {
  if (finished) return;
  finished = true;
  if (forkId && child.exitCode === null) {
    send({ id: 4, method: "thread/delete", params: { threadId: forkId } });
    setTimeout(() => child.kill("SIGTERM"), 1500);
  } else {
    child.kill("SIGTERM");
  }
  setTimeout(() => process.exit(exitCode), 2200);
};

child.stdout.on("data", (chunk) => {
  buffer += chunk.toString("utf8");
  while (buffer.includes("\n")) {
    const newline = buffer.indexOf("\n");
    const line = buffer.slice(0, newline);
    buffer = buffer.slice(newline + 1);
    if (!line) continue;
    const message = JSON.parse(line);
    if (message.id === 1 && message.result) {
      send({ method: "initialized", params: {} });
      send({
        id: 2,
        method: "thread/fork",
        params: { threadId, model, modelProvider: "glm", approvalPolicy: "never", sandbox: "danger-full-access" },
      });
    } else if (message.id === 2 && message.error) {
      console.error(`fork failed: ${message.error.message || JSON.stringify(message.error)}`);
      cleanup(1);
    } else if (message.id === 2 && message.result) {
      forkId = message.result.thread?.id;
      console.log(`forked ${forkId}`);
      send({ id: 3, method: "thread/compact/start", params: { threadId: forkId } });
    } else if (message.id === 3 && message.error) {
      console.error(`compact start failed: ${message.error.message || JSON.stringify(message.error)}`);
      cleanup(1);
    } else if (message.method === "turn/started" && message.params?.threadId === forkId) {
      compactTurnId = message.params.turn?.id;
      console.log(`compaction started ${compactTurnId}`);
    } else if (message.method === "turn/completed" && message.params?.threadId === forkId) {
      const turn = message.params.turn || {};
      console.log(`compaction completed status=${turn.status} error=${turn.error?.message || "none"}`);
      cleanup(turn.status === "completed" ? 0 : 1);
    }
  }
});

child.on("exit", (code) => {
  if (!finished) process.exit(code || 1);
});

send({
  id: 1,
  method: "initialize",
  params: { clientInfo: { name: "codex_glm_compaction_probe", title: "筑水帮手压缩测试", version: "1" }, capabilities: { experimentalApi: true } },
});

setTimeout(() => {
  console.error(`timed out fork=${forkId || "none"} compactTurn=${compactTurnId || "none"}`);
  cleanup(1);
}, probeTimeoutMs);
