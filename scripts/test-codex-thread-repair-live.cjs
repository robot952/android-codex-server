"use strict";

// Opt in with CODEX_TEST_BIN=/absolute/path/to/codex. Only a fresh home,
// synthetic messages and a loopback Responses provider are used.
const assert = require("node:assert/strict");
const { spawn, spawnSync } = require("node:child_process");
const fs = require("node:fs");
const http = require("node:http");
const os = require("node:os");
const path = require("node:path");
const readline = require("node:readline");
const { isDeepStrictEqual } = require("node:util");
const { setTimeout: sleep } = require("node:timers/promises");

const binary = process.env.CODEX_TEST_BIN;
assert(binary && path.isAbsolute(binary), "Set CODEX_TEST_BIN to an absolute native Codex path");
fs.accessSync(binary, fs.constants.X_OK);

const helper = ["codex-thread-rebuild.py", "codex-thread-repair.py"]
  .map(name => fs.readFileSync(path.join(__dirname, "../flutter_app/assets", name), "utf8"))
  .join("\n");
const home = fs.mkdtempSync(path.join(os.tmpdir(), "codex-repair-live-"));
const env = {
  HOME: home, CODEX_HOME: home, TMPDIR: home, PATH: "/usr/bin:/bin", RUST_LOG: "error",
  HTTP_PROXY: "http://127.0.0.1:9", HTTPS_PROXY: "http://127.0.0.1:9",
  http_proxy: "http://127.0.0.1:9", https_proxy: "http://127.0.0.1:9",
  NO_PROXY: "127.0.0.1,localhost", no_proxy: "127.0.0.1,localhost",
};
const requests = [];
let rejectInput = false;
let rejected = 0;
let fixtureFailed = false;
const api = http.createServer(async (req, res) => {
  try {
    if (req.method === "GET" || req.url === "/v1/analytics/codex/turn-costs") {
      req.resume();
      res.writeHead(200, { "content-type": "application/json" });
      res.end('{"models":[],"data":[]}');
      return;
    }
    assert(req.method === "POST" && req.url === "/v1/responses");
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = JSON.parse(Buffer.concat(chunks));
    if (rejectInput) {
      rejected++;
      res.writeHead(409, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: { code: "previous_response_not_found",
        message: "Previous response not found", type: "invalid_request_error" } }));
      return;
    }
    const count = requests.push(body);
    const id = `resp_fixture_${count}`;
    const item = {
      id: `msg_fixture_${count}`, type: "message", role: "assistant", phase: "final_answer",
      content: [{ type: "output_text", text: `FIXTURE_REPLY_${count}` }],
    };
    res.writeHead(200, { "content-type": "text/event-stream" });
    const event = value => res.write(`data: ${JSON.stringify(value)}\n\n`);
    event({ type: "response.created", response: { id, model: body.model } });
    event({ type: "response.output_item.added", output_index: 0, item });
    event({ type: "response.output_item.done", output_index: 0, item });
    event({ type: "response.completed", response: { id, status: "completed", output: [item],
      usage: { input_tokens: 6, output_tokens: 3, total_tokens: 9, input_tokens_details: { cached_tokens: 0 } } } });
    res.end();
  } catch {
    fixtureFailed = true;
    res.writeHead(400);
    res.end();
  }
});

function nativeClient() {
  const overrides = {
    model_provider: "repair_fixture", model: "gpt-6-astra",
    "model_providers.repair_fixture.name": "Loopback repair fixture",
    "model_providers.repair_fixture.base_url": `http://127.0.0.1:${api.address().port}/v1`,
    "model_providers.repair_fixture.wire_api": "responses",
    "model_providers.repair_fixture.requires_openai_auth": false,
    "model_providers.repair_fixture.supports_websockets": false,
    "features.shell_tool": false, "features.multi_agent": false,
    check_for_update_on_startup: false, "analytics.enabled": false,
    suppress_unstable_features_warning: true, "otel.log_user_prompt": false,
  };
  const args = Object.entries(overrides).flatMap(([key, value]) => ["-c", `${key}=${JSON.stringify(value)}`]);
  args.push("app-server", "--listen", "stdio://");
  const child = spawn(binary, args, { cwd: home, env, stdio: ["pipe", "pipe", "ignore"] });
  const done = new Promise(resolve => child.once("close", resolve));
  child.on("error", () => {});
  child.stdin.on("error", () => {});
  const reader = readline.createInterface({ input: child.stdout });
  const messages = [];
  let seq = 0;
  reader.on("line", line => {
    try {
      const message = JSON.parse(line);
      if (!message.method || message.method === "turn/completed") messages.push(message);
    } catch {
      fixtureFailed = true;
    }
  });
  async function take(matches, method) {
    const deadline = Date.now() + 15000;
    while (Date.now() < deadline) {
      assert(!fixtureFailed, "Invalid mock request or native message");
      const index = messages.findIndex(matches);
      if (index >= 0) return messages.splice(index, 1)[0];
      assert(child.exitCode === null && !child.signalCode, "Unexpected native exit");
      await sleep(10);
    }
    throw new Error(`Native timeout during ${method}`);
  }
  const write = value => child.stdin.write(JSON.stringify(value) + "\n");
  async function rpc(method, params) {
    const id = ++seq;
    write({ id, method, params });
    const response = await take(value => value.id === id && !value.method, method);
    assert(!response.error, `Native RPC failed: ${method}`);
    return response.result;
  }
  return {
    rpc,
    async initialize() {
      await rpc("initialize", { clientInfo: { name: "repair_fixture", version: "1" },
        capabilities: { experimentalApi: true } });
      write({ method: "initialized", params: {} });
    },
    async turn(threadId, text, expected = "completed") {
      const method = text ? "turn/start" : "thread/compact/start";
      const result = await rpc(method, text ? { threadId, input: [{ type: "text", text }] } : { threadId });
      const completed = await take(value => value.method === "turn/completed" &&
        value.params.threadId === threadId && (!text || value.params.turn.id === result.turn.id), method);
      assert.equal(completed.params.turn.status, expected, `Unexpected status for ${method}`);
    },
    async stop() {
      if (child.exitCode === null && !child.signalCode) child.kill("SIGTERM");
      const timer = setTimeout(() => child.kill("SIGKILL"), 2000);
      await done;
      clearTimeout(timer);
      reader.close();
    },
  };
}

function checkCheckpoint(original, repaired) {
  const lines = data => data.toString("utf8").split("\n");
  const before = lines(original);
  const after = lines(repaired);
  assert.equal(before.length, after.length);
  const changed = before.flatMap((line, index) => line === after[index] ? [] : [index]);
  assert.equal(changed.length, 1, "Expected exactly one changed record");
  const i = changed[0];
  const expected = JSON.parse(before[i]);
  assert.equal(expected.type, "compacted");
  assert.equal(expected.payload.compaction_response_id, "resp_fixture_3");
  expected.payload.compaction_response_id = null;
  assert(isDeepStrictEqual(JSON.parse(after[i]), expected), "Other checkpoint data changed");
}

function visible(thread) {
  return thread.turns.flatMap(turn => turn.items.flatMap(item => {
    if (item.type === "userMessage") return [item.content[0].text];
    if (item.type === "agentMessage") return [item.text];
    return [];
  }));
}

async function main() {
  let client;
  try {
    await new Promise((resolve, reject) => {
      api.once("error", reject);
      api.listen(0, "127.0.0.1", resolve);
    });
    client = nativeClient();
    await client.initialize();
    const options = { cwd: home, approvalPolicy: "on-request", sandbox: "read-only" };
    const started = await client.rpc("thread/start", options);
    const threadId = started.thread.id;
    await client.turn(threadId, "OLD_FIRST");
    await client.turn(threadId, "OLD_SECOND");
    await client.turn(threadId); // Native compaction, including the provider response ID.
    rejectInput = true;
    await client.turn(threadId, "FAILED_INPUT", "failed");
    rejectInput = false;
    assert(rejected > 0);
    assert.equal(requests.length, 3);
    const read = async () => (await client.rpc("thread/read", { threadId, includeTurns: true })).thread;
    const source = await read();
    const filename = source.path;
    assert(fs.realpathSync(filename).startsWith(path.join(home, "sessions") + path.sep));
    const expected = ["OLD_FIRST", "FIXTURE_REPLY_1", "OLD_SECOND", "FIXTURE_REPLY_2", "FAILED_INPUT"];
    assert(isDeepStrictEqual(visible(source), expected), "Unexpected initial transcript");

    function invoke(action, status) {
      const result = spawnSync("python3", ["-I", "-", threadId, action, filename],
        { env, cwd: home, input: helper, encoding: "utf8", timeout: 15000 });
      assert.equal(result.status, 0, "Offline repair failed to execute");
      assert.equal(result.stdout.trim(), status, `Unexpected ${action} result`);
    }
    async function reopen() {
      client = nativeClient();
      await client.initialize();
      const { thread } = await client.rpc("thread/resume", { ...options, threadId });
      assert.equal(thread.id, threadId);
      assert(isDeepStrictEqual(visible(await read()), expected), "Visible history changed on resume");
      assert.equal(requests.length, 3, "Repair or resume sent a model request");
    }
    const bytes = () => fs.readFileSync(filename);
    invoke("repair", "busy");
    await client.stop();
    const original = bytes();
    invoke("repair", "repaired");
    checkCheckpoint(original, bytes());
    await reopen();
    await client.stop();
    invoke("restore", "restored");
    assert(bytes().equals(original), "Restore did not reproduce the original bytes");

    invoke("repair", "repaired");
    checkCheckpoint(original, bytes());
    await reopen();
    await client.turn(threadId, "NEW_INPUT");
    assert(isDeepStrictEqual(visible(await read()), [...expected, "NEW_INPUT", "FIXTURE_REPLY_4"]),
      "Follow-up did not extend the same transcript");
    await client.stop();
    assert(!fixtureFailed && requests.length === 4, "Expected one explicit follow-up");
    const request = requests.at(-1);
    assert(request.previous_response_id == null, "Unexpected previous_response_id");
    assert(!JSON.stringify(request).includes("resp_fixture_3"), "Stale checkpoint ID sent upstream");
    const texts = request.input.filter(item => item.role === "user")
      .flatMap(item => item.content.map(part => part.text));
    for (const text of ["OLD_FIRST", "OLD_SECOND", "NEW_INPUT"]) {
      assert(texts.includes(text), "A required user message was missing from provider input");
    }
    assert(texts.some(text => text?.includes("FIXTURE_REPLY_3")), "Compaction summary missing from input");
    const continued = bytes();
    invoke("restore", "conflict");
    assert(bytes().equals(continued), "Refused restore changed the new history");
    console.log("Native Codex repair passed: writer lock, same ID and history, byte restore, fresh follow-up, stale restore blocked.");
  } finally {
    if (client) await client.stop();
    api.closeAllConnections();
    await new Promise(resolve => api.close(resolve));
    fs.rmSync(home, { recursive: true, force: true });
  }
}

main().catch(error => {
  console.error(error.message);
  process.exitCode = 1;
});
