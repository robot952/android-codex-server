"use strict";

// A native parent dispatches a real child. Both models are a local SSE fixture.
const assert = require("node:assert/strict");
const { spawn } = require("node:child_process");
const fs = require("node:fs");
const http = require("node:http");
const os = require("node:os");
const path = require("node:path");
const readline = require("node:readline");
const { setTimeout: sleep } = require("node:timers/promises");

const binary = process.env.CODEX_TEST_BIN;
assert(binary && path.isAbsolute(binary), "Set CODEX_TEST_BIN to an absolute native Codex path");
const home = fs.mkdtempSync(path.join(os.tmpdir(), "codex-subagent-relay-"));
const task = "核对本轮筛选状态并汇报结果";
const report = "筛选状态已经核对完毕";
const followup = "继续核对下一组状态";
const requests = [];
const events = [];
const pending = new Map();
let child;
let sequence = 0;

function call(name, args, number) {
  return { type: "function_call", id: `fc_${number}`, call_id: `call_${number}`, name,
    namespace: "collaboration", arguments: JSON.stringify(args) };
}
let sent = false;
let followed = false;
function agentMessages(body, recipient) {
  return body.input.filter(item => item.type === "agent_message" && item.recipient === recipient);
}
function answer(body, index) {
  if (index === 1) {
    return call("spawn_agent", { task_name: "worker", message: task, fork_turns: "none" }, index);
  }
  const toChild = agentMessages(body, "/root/worker").length > 0;
  if (toChild && !sent) {
    sent = true;
    return call("send_message", { target: "/root", message: report }, index);
  }
  const firstChildFinished = agentMessages(body, "/root").some(item =>
    item.content.some(block => block.text?.startsWith("Message Type: FINAL_ANSWER\n")));
  if (!toChild && !followed && firstChildFinished) {
    followed = true;
    return call("followup_task", { target: "/root/worker", message: followup }, index);
  }
  if (!toChild && !followed && index < 12) {
    return call("wait_agent", { timeout_ms: 10000 }, index);
  }
  return { type: "message", id: `msg_${index}`, role: "assistant", phase: "final_answer",
    content: [{ type: "output_text", text: "Fixture complete." }] };
}

const api = http.createServer(async (request, response) => {
  if (request.method !== "POST" || request.url !== "/v1/responses") {
    request.resume();
    return response.writeHead(200, { "content-type": "application/json" }).end('{"data":[]}');
  }
  const chunks = [];
  for await (const chunk of request) chunks.push(chunk);
  const body = JSON.parse(Buffer.concat(chunks));
  requests.push(body);
  const index = requests.length;
  const id = `resp_fixture_${index}`;
  const item = answer(body, index);
  response.writeHead(200, { "content-type": "text/event-stream" });
  const emit = value => response.write(`data: ${JSON.stringify(value)}\n\n`);
  emit({ type: "response.created", response: { id, model: body.model } });
  emit({ type: "response.output_item.added", output_index: 0, item });
  emit({ type: "response.output_item.done", output_index: 0, item });
  emit({ type: "response.completed", response: { id, status: "completed", output: [item],
    usage: { input_tokens: 12, output_tokens: 3, total_tokens: 15 } } });
  response.end();
});
api.on("upgrade", (request, socket) => socket.end("HTTP/1.1 426 Upgrade Required\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"));

function send(message) { child.stdin.write(JSON.stringify(message) + "\n"); }
function rpc(method, params) {
  const id = ++sequence;
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => { pending.delete(id); reject(new Error(`RPC timeout: ${method}`)); }, 10000);
    pending.set(id, message => {
      clearTimeout(timer);
      if (message.error) reject(new Error(`${method}: ${message.error.message}`));
      else resolve(message.result);
    });
    send({ id, method, params });
  });
}

async function main() {
  try {
    await new Promise((resolve, reject) => { api.once("error", reject); api.listen(0, "127.0.0.1", resolve); });
    const config = {
      model_provider: "fixture", model: "gpt-6-astra", "model_providers.fixture.name": "Loopback fixture",
      "model_providers.fixture.base_url": `http://127.0.0.1:${api.address().port}/v1`,
      "model_providers.fixture.wire_api": "responses", "model_providers.fixture.requires_openai_auth": false,
      "model_providers.fixture.supports_websockets": false, "features.shell_tool": false, "features.multi_agent": true,
      "agents.max_threads": 2, "agents.max_depth": 1, suppress_unstable_features_warning: true,
    };
    const args = Object.entries(config).flatMap(([k, v]) => ["-c", `${k}=${JSON.stringify(v)}`]);
    const quote = value => "'" + value.replaceAll("'", "'\"'\"'") + "'";
    const command = [binary, ...args, "app-server", "--listen", "stdio://"].map(quote).join(" ");
    const source = ["codex-history-compat", "codex-history-proxy", "codex-history-relay", "codex-request-metrics"]
      .map(name => fs.readFileSync(path.join(__dirname, "../flutter_app/assets", name + ".cjs"), "utf8")).join("\n");
    const offlineProxy = "http://127.0.0.1:9";
    child = spawn(process.execPath, ["-e", source + "\nrunRelay(process.argv[1]).catch(() => { process.exitCode = 1; });", command],
      { cwd: home, stdio: ["pipe", "pipe", "pipe"], env: { HOME: home, CODEX_HOME: home, PATH: process.env.PATH,
        RUST_LOG: "error", HTTP_PROXY: offlineProxy, HTTPS_PROXY: offlineProxy, http_proxy: offlineProxy,
        https_proxy: offlineProxy, NO_PROXY: "localhost,127.0.0.1", no_proxy: "localhost,127.0.0.1" } });
    child.stderr.resume();
    readline.createInterface({ input: child.stdout }).on("line", line => {
      const message = JSON.parse(line);
      const callback = pending.get(message.id);
      if (callback && !message.method) { pending.delete(message.id); callback(message); }
      else events.push(message);
    });
    await rpc("initialize", { clientInfo: { name: "native_spawn_fixture", version: "1" }, capabilities: { experimentalApi: true } });
    send({ method: "initialized", params: {} });
    const { thread } = await rpc("thread/start", { cwd: home, sandbox: "read-only", approvalPolicy: "never" });
    await rpc("turn/start", { threadId: thread.id, input: [{ type: "text", text: "Dispatch the fixture worker." }] });
    const completed = () => events.filter(event => event.method === "turn/completed" && event.params.turn.status === "completed");
    for (let i = 0; i < 300 && completed().length < 3; i++) await sleep(50);
    const turns = completed();
    assert(turns.some(event => event.params.threadId === thread.id), "Native parent must finish");
    const childTurns = turns.filter(event => event.params.threadId !== thread.id);
    assert.equal(childTurns.length, 2, "Child must complete its initial and follow-up tasks");
    assert.equal(new Set(childTurns.map(event => event.params.threadId)).size, 1, "Follow-up must reuse the first child");

    function expected(type, author, recipient, text) {
      return [
        { type: "input_text", text: `Message Type: ${type}\nTask name: ${recipient}\nSender: ${author}\nPayload:\n` },
        { type: "input_text", text },
      ];
    }
    const worker = "/root/worker";
    const initialTask = expected("NEW_TASK", "/root", worker, task);
    const nextTask = expected("NEW_TASK", "/root", worker, followup);
    const childRequests = requests.map(body => agentMessages(body, worker)).filter(items => items.length);
    assert.deepEqual(childRequests[0].map(item => item.content), [initialTask]);
    assert.deepEqual(childRequests.at(-1).map(item => item.content), [initialTask, nextTask],
      "Follow-up must retain the original task and deliver its own exact text once");

    const messagesToParent = requests.map(body => agentMessages(body, "/root")).filter(items => items.length);
    const childReply = expected("MESSAGE", worker, "/root", report);
    assert(messagesToParent.some(items => items.some(item => item.author === worker &&
      item.content[0]?.text === childReply[0].text)), "Parent must receive the worker's explicit message");
    for (const items of messagesToParent) {
      const replies = items.filter(item => item.content[0]?.text === childReply[0].text);
      assert.deepEqual(replies.map(item => item.content), [childReply], "Child's exact report must appear once per request");
    }
    console.log("Native spawn, child report, and follow-up preserved the exact Chinese text through the shipped relay.");
  } finally {
    if (child && child.exitCode === null) {
      const exited = new Promise(resolve => child.once("exit", resolve));
      child.kill("SIGTERM");
      const timer = setTimeout(() => child.kill("SIGKILL"), 2000);
      await exited;
      clearTimeout(timer);
    }
    api.closeAllConnections();
    await new Promise(resolve => api.close(resolve));
    fs.rmSync(home, { recursive: true, force: true });
  }
}
main().catch(error => { console.error(error); process.exitCode = 1; });
