"use strict";

const assert = require("node:assert/strict");
const cp = require("node:child_process");
const crypto = require("node:crypto");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const readline = require("node:readline");
const bridgePath = path.resolve(__dirname, "../flutter_app/assets/claude-code-bridge.cjs");
const { ClaudeBridge, ThreadStore, prepareInput, bounded, modelCatalog, usageBreakdown } = require(bridgePath);
const timeoutMs = 5000;

// The fake runs as a CLI subprocess and waits for the SDK control handshake.
// It never emits a canned reply before the bridge has installed its listeners.
function fakeClaudeMain() {
  const assert = require("node:assert/strict");
  const fs = require("node:fs");
  const readline = require("node:readline");
  const args = process.argv.slice(2);
  const valueOf = flag => args[args.indexOf(flag) + 1];
  const session = valueOf(args.includes("--resume") ? "--resume" : "--session-id");
  const send = value => process.stdout.write(JSON.stringify(value) + "\n");
  const audit = value => fs.appendFileSync(process.env.CLAUDE_TEST_AUDIT, JSON.stringify(value) + "\n");
  const input = readline.createInterface({ input: process.stdin });
  let initialized = false;
  let scenario;
  let request;
  let holdExit = false;
  audit({ type: "spawn", pid: process.pid, args, cwd: process.cwd(), effortEnv: process.env.CLAUDE_CODE_EFFORT_LEVEL, subagentModelEnv: process.env.CLAUDE_CODE_SUBAGENT_MODEL, subagentForceEnv: process.env.CLAUDE_CODE_SUBAGENT_MODEL_FORCE });
  assert.equal(process.env.DISABLE_AUTOUPDATER, "1");
  assert.equal(process.env.DISABLE_UPDATES, "1");
  assert.equal(valueOf("--input-format"), "stream-json");
  assert.equal(valueOf("--output-format"), "stream-json");
  assert.equal(valueOf("--permission-mode"), "default");
  assert.equal(valueOf("--permission-prompt-tool"), "stdio");
  assert.ok(args.includes("--include-partial-messages"));
  assert.ok(!args.includes("--dangerously-skip-permissions"));
  const result = text => send({ type: "result", is_error: false, result: text });
  const workspaceFile = name => process.env.CLAUDE_TEST_AUDIT.replace(/\/audit\.jsonl$/, "") + "/" + name;
  input.on("line", line => {
    const message = JSON.parse(line);
    audit({ type: "input", pid: process.pid, message });
    if (message.type === "control_request") {
      if (message.request.subtype === "initialize") {
        assert.equal(initialized, false);
        initialized = true;
        if (valueOf("--model") === "fixture-late-initialize") {
          audit({ type: "initialize-held" });
          process.once("SIGTERM", () => {
            send({ type: "control_response", response: { subtype: "success", request_id: message.request_id, response: {} } });
            // Give the bridge a chance to process this intentionally late reply.
            setTimeout(() => process.exit(0), 100);
          });
          return;
        }
        send({ type: "control_response", response: { subtype: "success", request_id: message.request_id, response: {} } });
      } else if (message.request.subtype === "interrupt") {
        if (scenario === "steer-held" || scenario === "steer-rejected-late") {
          if (scenario === "steer-rejected-late") {
            send({ type: "control_response", response: { subtype: "error", request_id: message.request_id, error: "Fixture rejected interrupt" } });
          }
          const gate = setInterval(() => {
            if (!fs.existsSync(workspaceFile("steer-release"))) return;
            clearInterval(gate);
            result("LATE_RESULT_AFTER_INTERRUPT");
          }, 10);
        } else {
          result("LATE_RESULT_AFTER_INTERRUPT");
        }
      }
      return;
    }
    if (message.type === "control_response") {
      assert.equal(message.response.request_id, "fixture-control");
      if (scenario === "unknown-control") {
        assert.equal(message.response.subtype, "error");
        result("UNSUPPORTED_CONTROL_REJECTED");
        return;
      }
      const answer = message.response.response;
      if (scenario === "question") {
        result(answer.behavior === "allow" ? JSON.stringify(answer.updatedInput.answers) : "QUESTION_DENIED");
      } else {
        if (answer.behavior === "allow") assert.deepEqual(answer.updatedInput, request.input);
        send({ type: "user", message: { content: [{ type: "tool_result", tool_use_id: "fixture-tool", content: answer.behavior === "allow" ? "command output" : "not executed", is_error: answer.behavior !== "allow" }] } });
        result(answer.behavior === "allow" ? "TOOL_ALLOWED" : "TOOL_DENIED");
      }
      return;
    }
    assert.equal(initialized, true, "prompt arrived before control initialize");
    assert.equal(message.type, "user");
    assert.equal(message.message.role, "user");
    scenario = message.message.content.find(block => block.type === "text")?.text.replace(/^CASE:/, "") || "image";
    send({ type: "system", subtype: "init", session_id: session });
    if (scenario === "usage" || scenario === "usage-unknown") {
      const model = scenario === "usage" ? "claude-opus-5-5" : "custom-unknown";
      const first = { type: "assistant", message: { id: "usage-first", model, usage: { input_tokens: 100, cache_read_input_tokens: 200, cache_creation_input_tokens: 50, output_tokens: 30 }, content: [{ type: "text", text: "first" }] } };
      send(first); send(first);
      send({ type: "assistant", parent_tool_use_id: "child-agent", message: { id: "child-usage", model: "other-model", usage: { input_tokens: 9000, output_tokens: 999 }, content: [] } });
      send({ type: "stream_event", event: { type: "message_start", message: { id: "usage-latest", model, usage: { input_tokens: 150, cache_read_input_tokens: 250, cache_creation_input_tokens: 75, output_tokens: 0 } } } });
      send({ type: "stream_event", event: { type: "message_delta", usage: { output_tokens: 40 } } });
      send({ type: "assistant", message: { id: "usage-latest", model, usage: { input_tokens: 150, cache_read_input_tokens: 250, cache_creation_input_tokens: 75, output_tokens: 40 }, content: [{ type: "text", text: "latest" }] } });
      send(first); // A repeated earlier snapshot must not roll the context back.
      send({ type: "result", is_error: false, usage: { input_tokens: 999999, output_tokens: 99999 }, modelUsage: {
        "other-model": { contextWindow: 9999 },
        ...(scenario === "usage" ? { [model]: { contextWindow: 1000000, inputTokens: 999999 } } : {}),
      } });
    } else if (scenario === "usage-model-attribution") {
      const snapshot = (id, model) => send({ type: "assistant", message: {
        id, model, usage: { input_tokens: 100, output_tokens: 20 }, content: [],
      } });
      snapshot("unknown-initial");
      snapshot("request-a", " actual-model-a ");
      send({ type: "stream_event", event: { type: "message_start", message: {
        id: "request-b", usage: { input_tokens: 100, output_tokens: 0 },
      } } });
      send({ type: "stream_event", event: { type: "message_delta", usage: { output_tokens: 20 } } });
      snapshot("request-b");
      snapshot("request-c", "actual-model-c");
      snapshot("request-a"); // A delayed snapshot must not inherit C's model.
      snapshot("request-b", "actual-model-b"); // Only this same request is enriched.
      snapshot("request-d", " ");
      // A model can arrive before usable token counts in the same message.
      send({ type: "stream_event", event: { type: "message_start", message: {
        id: "header-only", model: "actual-model-header",
      } } });
      send({ type: "stream_event", event: { type: "message_delta", usage: { input_tokens: 100, output_tokens: 20 } } });
      snapshot("header-only");
      result("MODEL_ATTRIBUTION_DONE");
    } else if (scenario === "usage-model-missing") {
      send({ type: "assistant", message: {
        id: "unknown-next-turn", usage: { input_tokens: 100, output_tokens: 20 }, content: [],
      } });
      result("UNKNOWN_MODEL_DONE");
    } else if (scenario === "stream") {
      send({ type: "stream_event", event: { type: "message_start", message: { id: "message-one" } } });
      send({ type: "stream_event", event: { type: "content_block_start", index: 0, content_block: { type: "text", text: "" } } });
      const delta = Buffer.from(JSON.stringify({ type: "stream_event", event: { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: "你好 Claude" } } }) + "\n");
      const split = delta.indexOf(Buffer.from("你")) + 1;
      process.stdout.write(delta.subarray(0, split));
      process.stdout.write(delta.subarray(split));
      const snapshot = { type: "assistant", message: { id: "message-one", content: [{ type: "text", text: "你好 Claude" }] } };
      send(snapshot); send(snapshot);
      send({ type: "assistant", parent_tool_use_id: "nested-agent", message: { id: "nested", content: [{ type: "text", text: "NESTED_TEXT_MUST_NOT_LEAK" }] } });
      send({ type: "assistant", message: { id: "message-two", content: [{ type: "text", text: "Only snapshot" }] } });
      send({ type: "assistant", message: { id: "message-two", content: [{ type: "text", text: "Only snapshot" }] } });
      result("你好 Claude\nOnly snapshot");
    } else if (scenario === "stream-no-id") {
      // Claude-compatible gateways may omit the message ID on message_start
      // but include one on the final assistant snapshot.
      send({ type: "stream_event", event: { type: "message_start", message: { usage: { input_tokens: 100, output_tokens: 0 } } } });
      send({ type: "stream_event", event: { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: "无 ID 仍只显示一次" } } });
      send({ type: "stream_event", event: { type: "message_delta", usage: { output_tokens: 20 } } });
      send({ type: "assistant", message: { id: "message-no-id", usage: { input_tokens: 100, output_tokens: 20 }, content: [{ type: "text", text: "无 ID 仍只显示一次" }] } });
      result("无 ID 仍只显示一次");
    } else if (scenario === "stream-replay-delta") {
      // A reconnect may replay the last delta verbatim, then send a
      // cumulative delta before continuing with fresh text. The bridge must
      // retain one canonical item and emit only the unseen suffix.
      const text = "重连后只保留一次，请继续";
      send({ type: "stream_event", event: { type: "message_start", message: { id: "replay-one" } } });
      send({ type: "stream_event", event: { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: "重连后只保留" } } });
      send({ type: "stream_event", event: { type: "message_start", message: { id: "replay-two" } } });
      send({ type: "stream_event", event: { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: "重连后只保留" } } });
      send({ type: "stream_event", event: { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: "重连后只保留一次" } } });
      send({ type: "stream_event", event: { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: "，请继续" } } });
      send({ type: "assistant", message: { id: "replay-final", content: [{ type: "text", text }] } });
      result("STREAM_REPLAY_DEDUP_DONE");
    } else if (scenario === "stream-replay-tail-safe") {
      // The next valid chunk can be a short phrase that matches the current
      // text's prefix/suffix. It must not be treated as a replay unless the
      // exact chunk was emitted before.
      const text = "重复词重复词";
      send({ type: "stream_event", event: { type: "message_start", message: { id: "tail-one" } } });
      send({ type: "stream_event", event: { type: "content_block_delta", index: 0, delta: { type: "text_delta", text } } });
      send({ type: "stream_event", event: { type: "message_start", message: { id: "tail-two" } } });
      send({ type: "stream_event", event: { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: "重复词" } } });
      send({ type: "assistant", message: { id: "tail-final", content: [{ type: "text", text: text + "重复词" }] } });
      result("STREAM_REPLAY_TAIL_SAFE_DONE");
    } else if (scenario === "stream-thinking-dropped") {
      // The CLI snapshots every content block of one message separately, and a
      // replayed snapshot can drop the leading thinking block. The same text
      // then arrives under a shifted content index, which used to emit a second
      // assistant card holding the same answer.
      const text = "我先看一下当前的配置和目录结构。";
      send({ type: "stream_event", event: { type: "message_start", message: { id: "think-message" } } });
      send({ type: "stream_event", event: { type: "content_block_start", index: 0, content_block: { type: "thinking", thinking: "" } } });
      send({ type: "stream_event", event: { type: "content_block_delta", index: 0, delta: { type: "thinking_delta", thinking: "先看看环境" } } });
      send({ type: "stream_event", event: { type: "content_block_delta", index: 1, delta: { type: "text_delta", text } } });
      send({ type: "assistant", message: { id: "think-message", content: [{ type: "thinking", thinking: "先看看环境" }, { type: "text", text }] } });
      send({ type: "assistant", message: { id: "think-message", content: [{ type: "text", text }] } });
      result("STREAM_THINKING_DROPPED_DONE");
    } else if (scenario === "semantic-duplicate") {
      // Some gateways identify message_start but omit the ID on the first
      // assistant snapshot, then assign a different ID to a repeated snapshot.
      // Tool IDs can drift the same way, which used to create duplicate text
      // and two identical Bash cards in the app.
      const text = "我先看一下当前目录和这台机器的基础信息。";
      const input = { command: "pwd" };
      send({ type: "stream_event", event: { type: "message_start", message: { id: "stream-message" } } });
      send({ type: "stream_event", event: { type: "content_block_delta", index: 0, delta: { type: "text_delta", text } } });
      send({ type: "assistant", message: { content: [
        { type: "text", text }, { type: "tool_use", id: "tool-one", name: "Bash", input },
      ] } });
      // A reconnect can emit another message_start before the same response's
      // final snapshot. Fingerprints must survive this transport reset.
      send({ type: "stream_event", event: { type: "message_start", message: { id: "stream-retry" } } });
      send({ type: "assistant", message: { id: "snapshot-two", content: [
        { type: "text", text }, { type: "tool_use", id: "tool-two", name: "Bash", input: { command: "pwd" } },
      ] } });
      // More reconnects can change the tool ID again or reuse a previous one.
      // Every alias must continue to target the first visible card.
      for (const id of ["tool-three", "tool-two", "tool-four"]) {
        send({ type: "assistant", message: { id: "snapshot-" + id, content: [
          { type: "text", text }, { type: "tool_use", id, name: "Bash", input: { command: "pwd" } },
        ] } });
      }
      send({ type: "user", message: { content: [{ type: "tool_result", tool_use_id: "tool-four", content: "/home/yan", is_error: false }] } });
      result("SEMANTIC_DUPLICATE_DONE");
    } else if (["permission", "question", "cancel-approval", "steer-held", "steer-rejected-late"].includes(scenario)) {
      request = scenario === "question"
        ? { subtype: "can_use_tool", tool_name: "AskUserQuestion", tool_use_id: "fixture-tool", input: { questions: [
          { header: "颜色", question: "Which color?", options: [{ label: "Blue", description: "Cool" }, { label: "Red", description: "Warm" }] },
          { header: "环境", question: "Which environment?", options: [{ label: "Local", description: "Local fixture" }] },
        ] } }
        : { subtype: "can_use_tool", tool_name: "Bash", tool_use_id: "fixture-tool", input: { command: "printf fixture", description: "Fixture command" } };
      send({ type: "assistant", message: { id: "tool-message", content: [{ type: "tool_use", id: "fixture-tool", name: request.tool_name, input: request.input }] } });
      send({ type: "control_request", request_id: "fixture-control", request });
      if (scenario === "cancel-approval") send({ type: "control_cancel_request", request_id: "fixture-control" });
    } else if (scenario === "unknown-control") {
      send({ type: "control_request", request_id: "fixture-control", request: { subtype: "unsupported-fixture" } });
    } else if (scenario === "hang") {
      send({ type: "stream_event", event: { type: "content_block_delta", delta: { type: "text_delta", text: "WAITING" } } });
    } else if (scenario === "slow-exit") {
      holdExit = true;
      result("DELAYED_EXIT_RESULT");
      audit({ type: "result-sent" });
      const gate = setInterval(() => {
        if (fs.existsSync(process.env.CLAUDE_TEST_RELEASE)) {
          clearInterval(gate);
          process.exit(0);
        }
      }, 10);
    } else if (scenario === "unicode-limit") {
      assert.equal(message.message.content[1].text.length, 500000);
      for (const id of ["large-one", "large-two"]) {
        send({ type: "assistant", message: { id, content: [{ type: "text", text: "汉".repeat(131072) }] } });
      }
      result("LARGE_RESULT_ALREADY_STREAMED");
    } else if (scenario === "error") {
      send({ type: "result", is_error: true, errors: ["fixture failure"] });
    } else if (scenario === "malformed") {
      process.stdout.write("{invalid-json}\n");
    } else if (scenario === "early-exit") {
      process.stderr.write("DO_NOT_EXPOSE_RAW_CLI_STDERR\n");
      process.exit(9);
    } else if (scenario === "image") {
      assert.ok(message.message.content.some(block => block.type === "image"));
      result("IMAGE_RECEIVED");
    } else if (scenario === "delegation") {
      // A delegated agent answers on the parent's transport behind
      // `parent_tool_use_id`, then the spawn result carries its address. A
      // later SendMessage may name either the teammate or that address.
      send({ type: "assistant", message: { id: "spawn-message", content: [
        { type: "tool_use", id: "spawn-one", name: "Task", input: { subagent_type: "Explore", description: "查找解析器", prompt: "定位解析器", run_in_background: false } },
      ] } });
      // The real CLI replays the delegated prompt on the parent's transport
      // once the child is running. It is the same text the spawn carried, so it
      // must not become a second prompt or an assistant bubble — and a gateway
      // that mislabels the replay as an assistant block must not either.
      send({ type: "user", parent_tool_use_id: "spawn-one", message: { role: "user", content: [{ type: "text", text: "定位解析器" }] } });
      send({ type: "assistant", parent_tool_use_id: "spawn-one", message: { id: "child-echo-message", content: [{ type: "text", text: "定位解析器" }] } });
      send({ type: "assistant", parent_tool_use_id: "spawn-one", message: { id: "child-message", content: [{ type: "text", text: "解析器位于 codex_protocol.dart" }] } });
      send({ type: "assistant", parent_tool_use_id: "spawn-one", message: { id: "child-tool-message", content: [
        { type: "tool_use", id: "child-bash", name: "Bash", input: { command: "grep -n parseItem codex_protocol.dart" } },
      ] } });
      send({ type: "user", parent_tool_use_id: "spawn-one", message: { content: [
        { type: "tool_result", tool_use_id: "child-bash", content: "1486: static TimelineEntry? parseItem" },
      ] } });
      // The parent can only address the teammate by name while it is running;
      // the `agentId` address arrives with the closing report below.
      send({ type: "assistant", message: { id: "relay-message", content: [
        { type: "tool_use", id: "relay-one", name: "SendMessage", input: { to: "Explore", summary: "继续处理第二个文件", message: "请继续处理第二个文件并汇报" } },
        { type: "tool_use", id: "relay-unknown", name: "SendMessage", input: { to: "ghost", summary: "未知协作方", message: "这条消息没有可打开的会话" } },
      ] } });
      send({ type: "user", message: { content: [
        { type: "tool_result", tool_use_id: "relay-one", content: "已转达" },
      ] } });
      // The CLI appends its bookkeeping after the answer: the address and then a
      // `<usage>` block. Neither is part of what the agent said.
      send({ type: "user", message: { content: [
        { type: "tool_result", tool_use_id: "spawn-one", content: "解析器已定位。\nagentId: a1b2c3d4e5f6 (use SendMessage with to: 'a1b2c3d4e5f6' to continue this agent)\n<usage>total_tokens: 33446\ntool_uses: 5\nduration_ms: 45100</usage>" },
      ] } });
      // After the report, the parent may address the same collaborator by its
      // `agentId` instead of its name.
      send({ type: "assistant", message: { id: "relay-address-message", content: [
        { type: "tool_use", id: "relay-address", name: "SendMessage", input: { to: "a1b2c3d4e5f6", summary: "再次跟进", message: "请补充第二个文件的结论" } },
      ] } });
      result("DELEGATION_DONE");
    } else if (scenario === "delegation-many") {
      // Three agents of the same type in one message. The App labels each row by
      // the leaf of its agent path, so a label taken from the type would make
      // every row read the same.
      send({ type: "assistant", message: { id: "many-spawn-message", content: [
        { type: "tool_use", id: "many-one", name: "Task", input: { subagent_type: "Explore", description: "检查 nginx 配置", prompt: "检查 nginx", run_in_background: false } },
        { type: "tool_use", id: "many-two", name: "Task", input: { subagent_type: "Explore", description: "检查 nginx 配置", prompt: "再检查一次 nginx", run_in_background: false } },
        { type: "tool_use", id: "many-three", name: "Task", input: { subagent_type: "Explore", description: "排查 /var/log 下的报错", prompt: "排查日志", run_in_background: false } },
      ] } });
      send({ type: "user", message: { content: [
        { type: "tool_result", tool_use_id: "many-one", content: "配置正常。\nagentId: aa11bb22cc33" },
        { type: "tool_result", tool_use_id: "many-two", content: "配置正常。\nagentId: dd44ee55ff66" },
        { type: "tool_result", tool_use_id: "many-three", content: "日志无异常。\nagentId: 0099aa88bb77" },
      ] } });
      result("DELEGATION_MANY_DONE");
    } else if (scenario === "delegation-live") {
      // A delegated conversation stays open while the parent is still working.
      // The child is written by the parent's run, so it has no writer of its
      // own and must still read as running to anyone who opens it.
      send({ type: "assistant", message: { id: "live-spawn-message", content: [
        { type: "tool_use", id: "live-spawn", name: "Task", input: { subagent_type: "Explore", description: "长时间检索", prompt: "检索整个仓库", run_in_background: false } },
      ] } });
      send({ type: "assistant", parent_tool_use_id: "live-spawn", message: { id: "live-child-message", content: [{ type: "text", text: "仍在检索中" }] } });
      // The closing report is held back until the test releases the fixture, so
      // the child stays open while its own page is read.
      const gate = setInterval(() => {
        if (!fs.existsSync(workspaceFile("live-release"))) return;
        clearInterval(gate);
        send({ type: "user", message: { content: [{ type: "tool_result", tool_use_id: "live-spawn", content: "检索完成。\nagentId: f6e5d4c3b2a1" }] } });
        result("DELEGATION_LIVE_DONE");
      }, 10);
    } else if (scenario === "delegation-background") {
      // Detached agents return an async launch result and continue after the
      // parent turn finishes. The task frame arrives on a later resumed turn.
      send({ type: "assistant", message: { id: "background-spawn-message", content: [
        { type: "tool_use", id: "background-spawn", name: "Task", input: { subagent_type: "Explore", description: "后台检索", prompt: "异步检索整个仓库", run_in_background: true } },
      ] } });
      send({ type: "system", subtype: "task_started", task_id: "bg-agent-123", run_id: "bg-run-123", tool_use_id: "background-spawn", status: "running", is_backgrounded: true });
      send({ type: "user", message: { content: [{
        type: "tool_result",
        tool_use_id: "background-spawn",
        content: "Async agent launched successfully\nagentId: bg-agent-123",
        toolUseResult: { isAsync: true, status: "async_launched", agentId: "bg-agent-123", outputFile: "/tmp/bg-agent-123.txt" },
      }] } });
      result("PARENT_BACKGROUND_DONE");
    } else if (scenario === "delegation-background-interrupt") {
      // Keep the parent in progress until the test issues turn/interrupt. The
      // async child must stay live when the parent transport is stopped.
      send({ type: "assistant", message: { id: "background-interrupt-message", content: [
        { type: "tool_use", id: "background-interrupt", name: "Task", input: { subagent_type: "Explore", description: "中断后继续", prompt: "继续在后台处理", run_in_background: true } },
      ] } });
      send({ type: "user", message: { content: [{
        type: "tool_result",
        tool_use_id: "background-interrupt",
        content: "Async agent launched successfully\nagentId: bg-agent-interrupt",
        toolUseResult: { isAsync: true, status: "async_launched", agentId: "bg-agent-interrupt" },
      }] } });
    } else if (scenario === "background-reuse") {
      // This response is intentionally a plain second turn. The bridge must
      // send it through the still-open detached CLI rather than spawning a
      // competing --resume process, while the original background child stays
      // addressable for its later task notification.
      result("BACKGROUND_REUSE_DONE");
    } else if (scenario === "background-notification") {
      // Claude 2.1 emits task frames as top-level system messages while a
      // resumed parent turn is active. This must settle the child and update
      // the original parent turn before the new result is handled.
      send({ type: "system", subtype: "task_updated", task_id: "bg-agent-123", run_id: "bg-run-123", patch: { status: "completed" } });
      send({ type: "system", subtype: "task_notification", task_id: "bg-agent-123", run_id: "bg-run-123", tool_use_id: "background-spawn", output_file: "/tmp/bg-agent-123.txt", status: "completed", summary: "后台检索完成", usage: { subagent_tokens: 12, tool_uses: 1, duration_ms: 20 } });
      result("BACKGROUND_NOTIFICATION_DONE");
    } else if (scenario === "delegation-tail") {
      // One CLI build prints the `<usage>` block above the address instead of
      // below it, and one prints only the block. The pass peels the tail off
      // repeatedly, so neither order may survive onto the child's page.
      send({ type: "assistant", message: { id: "tail-spawn-message", content: [
        { type: "tool_use", id: "tail-one", name: "Task", input: { subagent_type: "Explore", description: "校验报告尾部", prompt: "校验报告", run_in_background: false } },
        { type: "tool_use", id: "tail-two", name: "Task", input: { subagent_type: "Explore", description: "只带用量块", prompt: "再校验一次", run_in_background: false } },
      ] } });
      send({ type: "user", message: { content: [
        { type: "tool_result", tool_use_id: "tail-one", content: "第一份结论。\n<usage>total_tokens: 120\ntool_uses: 2\nduration_ms: 30</usage>\nagentId: 1234abcd (use SendMessage with to: '1234abcd' to continue this agent)" },
      ] } });
      send({ type: "user", message: { content: [
        { type: "tool_result", tool_use_id: "tail-two", content: "第二份结论。\n<usage>total_tokens: 90\ntool_uses: 1\nduration_ms: 12</usage>" },
      ] } });
      result("DELEGATION_TAIL_DONE");
    } else if (message.message.content[0].text === "/compact") {
      // `/compact` is a local command: the CLI rewrites the resumed session,
      // reports the boundary, and produces no conversational output of its own.
      assert.ok(args.includes("--resume"));
      if (fs.existsSync(workspaceFile("no-boundary"))) {
        // The App must read a reason instead of waiting for its own timeout.
        result("COMPACTION_WITHOUT_BOUNDARY");
        return;
      }
      send({ type: "system", subtype: "compact_boundary", compact_metadata: { trigger: "manual", pre_tokens: 180000, post_tokens: 42000 } });
      send({ type: "assistant", message: { id: "compact-summary", content: [{ type: "text", text: "COMPACTION_SUMMARY_MUST_NOT_LEAK" }] } });
      result("COMPACTED");
    } else if (scenario === "compact-no-boundary") {
      fs.writeFileSync(workspaceFile("no-boundary"), "");
      result("SEEDED_FOR_COMPACTION_FAILURE");
    } else {
      result("FALLBACK_RESULT");
    }
  });
  input.on("close", () => { if (!holdExit) process.exit(0); });
}

class Peer {
  constructor(root, fake, state = path.join(root, "state")) {
    this.state = state;
    this.messages = [];
    this.waiters = new Set();
    this.nextId = 1;
    this.child = cp.spawn(process.execPath, [bridgePath, "--directory", root], {
      cwd: root,
      // Isolate HOME and credentials; no real model service is involved.
      env: { PATH: process.env.PATH, HOME: root, TMPDIR: root, LANG: "C.UTF-8", CLAUDE_BIN: fake, CODEX_REMOTE_CLAUDE_STATE: state, CLAUDE_TEST_AUDIT: path.join(root, "audit.jsonl"), CLAUDE_TEST_RELEASE: path.join(root, "release-cli") },
      stdio: ["pipe", "pipe", "pipe"],
    });
    this.stderr = "";
    this.child.stderr.on("data", data => { this.stderr += data.toString(); });
    this.output = readline.createInterface({ input: this.child.stdout });
    this.output.on("line", line => {
      this.messages.push(JSON.parse(line));
      for (const waiter of [...this.waiters]) waiter.check();
    });
    this.closed = new Promise(resolve => this.child.once("close", (code, signal) => {
      this.exit = { code, signal };
      for (const waiter of [...this.waiters]) waiter.check();
      resolve(this.exit);
    }));
  }
  mark() { return this.messages.length; }
  send(value) { this.child.stdin.write(JSON.stringify(value) + "\n"); }
  wait(predicate, after = 0, waitMs = timeoutMs) {
    return new Promise((resolve, reject) => {
      const waiter = { check: () => {
        const found = this.messages.slice(after).find(predicate);
        if (found) return finish(null, found);
        if (this.exit) finish(new Error("bridge exited before expected response: " + JSON.stringify(this.exit)));
      } };
      const finish = (error, value) => {
        clearTimeout(timer); this.waiters.delete(waiter);
        error ? reject(error) : resolve(value);
      };
      const timer = setTimeout(() => finish(new Error("timed out waiting for bridge response")), waitMs);
      this.waiters.add(waiter);
      waiter.check();
    });
  }
  request(method, params = {}, waitMs = timeoutMs) {
    const id = this.nextId++;
    // Register before writing, and retain events to avoid fast-response races.
    const response = this.wait(message => message.id === id && !message.method, 0, waitMs);
    this.send({ id, method, params });
    return response;
  }
  async ok(method, params = {}) {
    const value = await this.request(method, params);
    assert.equal(value.error, undefined, method + ": " + JSON.stringify(value.error));
    return value.result;
  }
  async initialize() {
    const result = await this.ok("initialize");
    assert.equal(result.serverInfo.name, "claude-code-bridge");
    this.send({ method: "initialized", params: {} });
    return this;
  }
  async thread(cwd) { return (await this.ok("thread/start", cwd ? { cwd } : {})).thread.id; }
  async turn(threadId, scenario, options = {}) {
    const after = this.mark();
    const { prompt, ...rest } = options;
    const result = await this.ok("turn/start", { threadId, input: [{ type: "text", text: prompt ?? "CASE:" + scenario }], ...rest });
    return { id: result.turn.id, after, threadId };
  }
  async complete(turn, expected = "completed") {
    const event = await this.wait(message => message.method === "turn/completed" && message.params.turn.id === turn.id, turn.after);
    assert.equal(event.params.turn.status, expected);
    return event;
  }
  async history(threadId) { return (await this.ok("thread/resume", { threadId })).initialTurnsPage.data; }
  async close(signal) {
    if (!this.exit) {
      if (signal) this.child.kill(signal);
      else this.child.stdin.end();
    }
    const timer = setTimeout(() => this.child.kill("SIGKILL"), timeoutMs);
    await this.closed;
    clearTimeout(timer);
    this.output.close();
  }
}

async function until(predicate) {
  const deadline = Date.now() + timeoutMs;
  while (!predicate()) {
    if (Date.now() >= deadline) throw new Error("timed out waiting for fixture cleanup");
    await new Promise(resolve => setTimeout(resolve, 10));
  }
}
const cases = [];
function test(name, body) { cases.push({ name, body }); }
const assistantTexts = turn => turn.items.filter(item => item.type === "agentMessage").map(item => item.text);
const approvalFor = turn => message => message.method === "item/permissions/requestApproval" && message.params.turnId === turn.id;
const questionFor = turn => message => message.method === "item/tool/requestUserInput" && message.params.turnId === turn.id;
const auditFor = root => fs.readFileSync(path.join(root, "audit.jsonl"), "utf8").trim().split("\n").map(JSON.parse);

test("initialize, ordered handshake, Unicode streaming and duplicate snapshots", async ({ peer, root }) => {
  const catalog = await peer.ok("model/list");
  assert.equal(catalog.data.find(model => model.isDefault).model, "default");
  assert.ok(catalog.data.some(model => model.model === "claude-opus-5-5"));
  const id = await peer.thread();
  const turn = await peer.turn(id, "stream", { model: "fixture-model" });
  await peer.complete(turn);
  const history = await peer.history(id);
  assert.equal(history.length, 1);
  assert.deepEqual(assistantTexts(history[0]), ["你好 Claude", "Only snapshot"]);
  assert.equal(peer.messages.filter(message => message.method === "turn/completed" && message.params.turn.id === turn.id).length, 1);
  const deltas = peer.messages.filter(message => message.method === "item/agentMessage/delta" && message.params.turnId === turn.id);
  assert.equal(deltas.map(message => message.params.delta).join("|"), "你好 Claude|Only snapshot");
  const audit = auditFor(root);
  assert.equal(audit[1].message.request.subtype, "initialize");
  assert.equal(audit[2].message.type, "user");
  assert.equal(audit[0].args[audit[0].args.indexOf("--model") + 1], "fixture-model");
  assert.equal(audit[0].cwd, root);
  const next = await peer.turn(id, "fallback");
  await peer.complete(next);
  const starts = auditFor(root).filter(value => value.type === "spawn");
  assert.equal(starts[1].args[starts[1].args.indexOf("--resume") + 1], id);
  assert.ok(!starts[1].args.includes("--session-id"));
  const listed = await peer.ok("thread/list");
  assert.equal(listed.data[0].id, id);
  assert.equal(listed.data[0].source, "claude-code");
  assert.equal(listed.data[0].modelProvider, "anthropic");
});

test("streamed text reconciles when message_start omits its ID", async ({ peer }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "stream-no-id");
  await peer.complete(turn);
  assert.deepEqual(assistantTexts((await peer.history(id))[0]), ["无 ID 仍只显示一次"]);
  const deltas = peer.messages.filter(message => message.method === "item/agentMessage/delta" && message.params.turnId === turn.id);
  assert.deepEqual(deltas.map(message => message.params.delta), ["无 ID 仍只显示一次"]);
  const usage = (await peer.ok("thread/read", { threadId: id })).tokenUsage;
  assert.equal(usage.total.totalTokens, 120, "temporary stream keys cannot double-count a request");
  const live = peer.messages.filter(message => message.method === "thread/tokenUsage/updated" && message.params.threadId === id && !message.params.requestMetrics.historical);
  assert.deepEqual(live.map(message => message.params.requestMetrics.requestId), ["message-no-id"]);
});

test("replayed stream deltas keep one item and append only unseen suffix", async ({ peer }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "stream-replay-delta");
  await peer.complete(turn);
  const latest = (await peer.history(id))[0];
  assert.deepEqual(assistantTexts(latest), ["重连后只保留一次，请继续"]);
  const deltas = peer.messages.filter(message => message.method === "item/agentMessage/delta" && message.params.turnId === turn.id);
  assert.deepEqual(deltas.map(message => message.params.delta), ["重连后只保留", "一次", "，请继续"]);
});

test("replay mode preserves a legal short continuation matching the existing tail", async ({ peer }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "stream-replay-tail-safe");
  await peer.complete(turn);
  const latest = (await peer.history(id))[0];
  assert.deepEqual(assistantTexts(latest), ["重复词重复词重复词"]);
  const deltas = peer.messages.filter(message => message.method === "item/agentMessage/delta" && message.params.turnId === turn.id);
  assert.deepEqual(deltas.map(message => message.params.delta), ["重复词重复词", "重复词"]);
});

test("snapshot replay that drops the thinking block keeps one assistant item", async ({ peer }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "stream-thinking-dropped");
  await peer.complete(turn);
  const latest = (await peer.history(id))[0];
  assert.deepEqual(assistantTexts(latest), ["我先看一下当前的配置和目录结构。"]);
  const deltas = peer.messages.filter(message => message.method === "item/agentMessage/delta" && message.params.turnId === turn.id);
  assert.deepEqual(deltas.map(message => message.params.delta), ["我先看一下当前的配置和目录结构。"]);
  assert.equal(latest.items.filter(item => item.type === "agentMessage")[0].id, "assistant-think-message-1");
});

test("semantic per-index dedup reconciles mismatched message and tool IDs", async ({ peer }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "semantic-duplicate");
  await peer.complete(turn);
  const latest = (await peer.history(id))[0];
  assert.deepEqual(assistantTexts(latest), ["我先看一下当前目录和这台机器的基础信息。"]);
  const tools = latest.items.filter(item => item.type === "commandExecution");
  assert.equal(tools.length, 1);
  assert.equal(tools[0].id, "tool-one");
  assert.equal(tools[0].command, "pwd");
  assert.equal(tools[0].status, "completed");
  assert.equal(tools[0].output, "/home/yan");
  const deltas = peer.messages.filter(message => message.method === "item/agentMessage/delta" && message.params.turnId === turn.id);
  assert.deepEqual(deltas.map(message => message.params.delta), ["我先看一下当前目录和这台机器的基础信息。"]);
});

test("thread list title remains the first prompt while preview follows the latest prompt", async ({ peer }) => {
  const id = await peer.thread();
  const first = await peer.turn(id, "first stable title");
  await peer.complete(first);
  let listed = await peer.ok("thread/list");
  let row = listed.data.find(thread => thread.id === id);
  assert.equal(row.name, "CASE:first stable title");
  assert.equal(row.preview, "CASE:first stable title");

  const second = await peer.turn(id, "second mutable preview");
  await peer.complete(second);
  listed = await peer.ok("thread/list");
  row = listed.data.find(thread => thread.id === id);
  assert.equal(row.name, "CASE:first stable title");
  assert.equal(row.preview, "CASE:second mutable preview");
});

test("legacy thread list title is inferred from its first saved user turn", async ({ peer }) => {
  const id = await peer.thread();
  const first = await peer.turn(id, "legacy stable title");
  await peer.complete(first);

  // Simulate a record written before persistent thread names were introduced.
  const store = new ThreadStore(peer.state);
  const record = store.get(id);
  delete record.name;
  record.preview = "CASE:later mutable preview";
  store.save(record);

  const listed = await peer.ok("thread/list");
  const row = listed.data.find(thread => thread.id === id);
  assert.equal(row.name, "CASE:legacy stable title");
  assert.equal(row.preview, "CASE:later mutable preview");
});

test("explicit Opus 5.5, supported efforts and server-default selection reach CLI", async ({ peer, root }) => {
  const id = await peer.thread();
  for (const effort of ["low", "medium", "high", "xhigh", "max"]) {
    await peer.complete(await peer.turn(id, "fallback", { model: "claude-opus-5-5", effort }));
    const spawn = auditFor(root).filter(value => value.type === "spawn").at(-1);
    assert.equal(spawn.args[spawn.args.indexOf("--model") + 1], "claude-opus-5-5");
    assert.equal(spawn.args[spawn.args.indexOf("--effort") + 1], effort);
    const snapshot = await peer.ok("thread/read", { threadId: id });
    assert.equal(snapshot.model, "claude-opus-5-5");
    assert.equal(snapshot.reasoningEffort, effort);
  }
  await peer.complete(await peer.turn(id, "fallback", { model: "default" }));
  const spawn = auditFor(root).filter(value => value.type === "spawn").at(-1);
  assert.ok(!spawn.args.includes("--model"), "default must defer to native settings");
  assert.ok(!spawn.args.includes("--effort"), "omitted effort must not retain an earlier per-turn override");
  for (const options of [{ effort: "ultra" }, { model: "--dangerous" }, { model: "invalid\nmodel" }, { model: "x".repeat(201) }]) {
    assert.ok((await peer.request("turn/start", { threadId: id, input: [{ type: "text", text: "should not run" }], ...options })).error);
  }
  assert.equal(auditFor(root).filter(value => value.type === "spawn").length, 6);
  const custom = modelCatalog({ model: "m-claude", reasoningEffort: "high" }).data[0];
  assert.equal(custom.model, "m-claude");
  assert.equal(custom.isDefault, true);
  assert.deepEqual(custom.supportedReasoningEfforts, []);
  assert.equal(custom.contextWindowTokens, undefined, "custom aliases cannot imply context capacity");
});

test("a model outside the native catalog still honors the configured effort", async ({ peer, root }) => {
  const configDir = path.join(root, ".claude");
  fs.mkdirSync(configDir, { recursive: true });
  fs.writeFileSync(path.join(configDir, "settings.json"), JSON.stringify({
    effortLevel: "high", env: { CLAUDE_CODE_EFFORT_LEVEL: "high", ANTHROPIC_MODEL: "claude-opus-5-5", DISABLE_AUTOUPDATER: "0", DISABLE_UPDATES: "0" },
  }));
  const id = await peer.thread();
  // Claude Code owns the effort vocabulary, so a proxied or user-defined alias
  // must receive the same flag as a catalog model. Whether it takes effect is
  // the CLI's decision, not a reason to drop the user's setting.
  for (const model of ["claude-haiku-4-5", "custom-model-id"]) {
    await peer.complete(await peer.turn(id, "fallback", { model }));
    const spawn = auditFor(root).filter(value => value.type === "spawn").at(-1);
    assert.equal(spawn.args[spawn.args.indexOf("--model") + 1], model);
    assert.equal(spawn.args[spawn.args.indexOf("--effort") + 1], "high", `${model} keeps the configured default effort`);
    assert.equal(spawn.effortEnv, "high", `${model} exports the effort to the CLI`);
    assert.ok(!spawn.args.includes("--setting-sources"), "native permissions and hooks must remain enabled");
    // 2.1.293 reads settings.json's env ahead of the process environment, and
    // per-agent frontmatter outranks the variable on its own. Only a
    // command-line --settings outranks the file, so the sub-agent pin and the
    // force switch have to travel there too, or delegated work silently runs on
    // the main model.
    assert.deepEqual(JSON.parse(spawn.args[spawn.args.indexOf("--settings") + 1]), {
      effortLevel: "high",
      env: {
        DISABLE_AUTOUPDATER: "1",
        DISABLE_UPDATES: "1",
        CLAUDE_CODE_SUBAGENT_MODEL: model,
        CLAUDE_CODE_SUBAGENT_MODEL_FORCE: "1",
        CLAUDE_CODE_EFFORT_LEVEL: "high",
      },
    });
    assert.equal(spawn.subagentForceEnv, "1", `${model} forces the sub-agent pin to win`);
    assert.equal((await peer.ok("thread/read", { threadId: id })).reasoningEffort, "high");
  }
  // A per-turn override reaches the same model and can be cleared again.
  await peer.complete(await peer.turn(id, "fallback", { model: "custom-model-id", effort: "max" }));
  const overridden = auditFor(root).filter(value => value.type === "spawn").at(-1);
  assert.equal(overridden.args[overridden.args.indexOf("--effort") + 1], "max");
  await peer.complete(await peer.turn(id, "fallback", { model: "claude-opus-5-5", effort: "low" }));
  const opus = auditFor(root).filter(value => value.type === "spawn").at(-1);
  assert.equal(opus.args[opus.args.indexOf("--effort") + 1], "low", "an explicit per-turn effort wins over the default");
  assert.equal(opus.effortEnv, "low");
});

test("current context includes cache tokens, deduplicates usage and survives restart", async ({ peer, root, fake, peers }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "usage", { model: "claude-opus-5-5" });
  await peer.complete(turn);
  const snapshot = await peer.ok("thread/resume", { threadId: id });
  assert.deepEqual(snapshot.tokenUsage.last, { inputTokens: 475, cachedInputTokens: 250, outputTokens: 40, reasoningOutputTokens: 0, totalTokens: 515 });
  assert.deepEqual(snapshot.tokenUsage.total, { inputTokens: 825, cachedInputTokens: 450, outputTokens: 70, reasoningOutputTokens: 0, totalTokens: 895 });
  assert.equal(snapshot.tokenUsage.modelContextWindow, 1000000);
  const usageEvent = peer.messages.filter(message => message.method === "thread/tokenUsage/updated" && message.params.threadId === id).at(-1);
  assert.deepEqual(usageEvent.params.tokenUsage, snapshot.tokenUsage);
  assert.deepEqual(usageEvent.params.requestMetrics, { historical: true });
  const requests = peer.messages.filter(message => message.method === "thread/tokenUsage/updated" && message.params.threadId === id && !message.params.requestMetrics.historical);
  assert.deepEqual([...new Set(requests.map(message => message.params.requestMetrics.requestId))].sort(), ["usage-first", "usage-latest"]);
  assert.equal(requests.at(-1).params.requestMetrics.usage.totalTokens, 380, "late usage belongs to the old request, not the context ring's latest request");
  assert.equal(requests.at(-1).params.requestMetrics.durationMillis, undefined, "aggregate CLI duration is not a per-request duration");
  await peer.close();
  const restarted = new Peer(root, fake, peer.state);
  peers.push(restarted);
  await restarted.initialize();
  assert.deepEqual((await restarted.ok("thread/resume", { threadId: id })).tokenUsage, snapshot.tokenUsage);
  await restarted.complete(await restarted.turn(id, "usage-unknown", { model: "custom-unknown" }));
  const switched = await restarted.ok("thread/read", { threadId: id });
  assert.equal(switched.tokenUsage.modelContextWindow, 0, "a new unknown model must not inherit old model capacity");
  assert.equal(switched.tokenUsage.last.totalTokens, 515, "context is the latest request, not cumulative usage");
  assert.equal(switched.tokenUsage.total.totalTokens, 1790);
  assert.equal(usageBreakdown({ output_tokens: 7 }), null, "output alone cannot establish context input size");
  assert.equal(usageBreakdown({ input_tokens: -1, output_tokens: 7 }), null);
});

test("request models come from the same message, never the configured or previous model", async ({ peer }) => {
  const id = await peer.thread();
  await peer.complete(await peer.turn(id, "usage-model-attribution", { model: "configured-never-used" }));
  const requests = peer.messages.filter(message => message.method === "thread/tokenUsage/updated" &&
    message.params.threadId === id && !message.params.requestMetrics.historical);
  assert.deepEqual(requests.map(message => [message.params.requestMetrics.requestId, message.params.requestMetrics.model]), [
    ["unknown-initial", null],
    ["request-a", "actual-model-a"],
    ["request-b", null],
    ["request-b", null],
    ["request-b", null],
    ["request-c", "actual-model-c"],
    ["request-a", "actual-model-a"],
    ["request-b", "actual-model-b"],
    ["request-d", null],
    ["header-only", "actual-model-header"],
    ["header-only", "actual-model-header"],
  ]);
  await peer.complete(await peer.turn(id, "usage-model-missing", { model: "another-configured-model" }));
  const nextTurnUsage = peer.messages.filter(message => message.method === "thread/tokenUsage/updated" &&
    message.params.requestMetrics.requestId === "unknown-next-turn");
  assert.equal(nextTurnUsage.length, 1);
  assert.equal(nextTurnUsage[0].params.requestMetrics.model, null, "previous turn model cannot identify a new request");
});

test("the configured compaction window, not the model capacity, is the ring denominator", async ({ peer, root, fake, peers }) => {
  // 设置页配了压缩窗口时，CLI 什么时候压缩就由它决定，用户真正关心的是
  // "离压缩还有多远"。所以圆环的分母要报压缩窗口，模型自带的容量单独存，
  // 不能混在一起——否则 256K 的配置会一直显示成 1.0m 的 5%。
  const configDir = path.join(root, ".claude");
  fs.mkdirSync(configDir, { recursive: true });
  fs.writeFileSync(path.join(configDir, "settings.json"), JSON.stringify({
    env: { CLAUDE_CODE_AUTO_COMPACT_WINDOW: "256000", CLAUDE_CODE_MAX_CONTEXT_TOKENS: "256000" },
  }));
  const id = await peer.thread();
  await peer.complete(await peer.turn(id, "usage", { model: "claude-opus-5-5" }));
  const snapshot = await peer.ok("thread/resume", { threadId: id });
  assert.equal(snapshot.tokenUsage.modelContextWindow, 256000, "the ring divides by the configured compaction window");
  // CLI 上报的 1.0m 单独存着，没被压缩窗口覆盖掉。
  const record = JSON.parse(fs.readFileSync(path.join(peer.state, id, "thread.json"), "utf8"));
  assert.equal(record.modelWindow, 1000000, "the model capacity the CLI reported is kept separately");
  const usageEvent = peer.messages.filter(message => message.method === "thread/tokenUsage/updated" && message.params.threadId === id).at(-1);
  assert.equal(usageEvent.params.tokenUsage.modelContextWindow, 256000, "the live event carries the same denominator");
  // 重启后不能退回模型容量：恢复路径以前读的是持久化的 modelContextWindow。
  await peer.close();
  const restarted = new Peer(root, fake, peer.state);
  peers.push(restarted);
  await restarted.initialize();
  assert.equal((await restarted.ok("thread/resume", { threadId: id })).tokenUsage.modelContextWindow, 256000, "the denominator survives a restart");
  // 清掉配置就回到 CLI 上报的容量。
  fs.writeFileSync(path.join(configDir, "settings.json"), JSON.stringify({ env: {} }));
  await restarted.complete(await restarted.turn(id, "usage", { model: "claude-opus-5-5" }));
  assert.equal((await restarted.ok("thread/read", { threadId: id })).tokenUsage.modelContextWindow, 1000000, "an unset window falls back to the model capacity");
});

test("tool approval explicitly allows, denies and ignores an unrelated response", async ({ peer }) => {
  const id = await peer.thread();
  for (const accepted of [true, false]) {
    const turn = await peer.turn(id, "permission");
    const approval = await peer.wait(approvalFor(turn), turn.after);
    assert.equal(approval.params.threadId, id);
    assert.equal(approval.params.permissions.claudeTool.name, "Bash");
    peer.send({ id: "not-this-request", result: { permissions: approval.params.permissions } });
    assert.equal((await peer.ok("thread/read", { threadId: id })).thread.status, "active");
    peer.send({ id: approval.id, result: accepted ? { permissions: approval.params.permissions } : {} });
    await peer.wait(message => message.method === "serverRequest/resolved" && message.params.requestId === approval.id, turn.after);
    await peer.complete(turn);
    const latest = (await peer.history(id))[0];
    assert.deepEqual(assistantTexts(latest), [accepted ? "TOOL_ALLOWED" : "TOOL_DENIED"]);
    const tool = latest.items.find(item => item.id === "fixture-tool");
    assert.equal(tool.type, "commandExecution");
    assert.equal(tool.command, "printf fixture");
    assert.equal(tool.status, accepted ? "completed" : "failed");
    assert.equal(tool.output, accepted ? "command output" : "not executed");
  }
});

test("completion waits for CLI exit and the next turn starts immediately", async ({ peer, root }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "slow-exit");
  await until(() => fs.existsSync(path.join(root, "audit.jsonl")) && auditFor(root).some(value => value.type === "result-sent"));
  // RPC response establishes an ordering barrier after the result was emitted.
  await peer.ok("initialize");
  assert.ok(!peer.messages.slice(turn.after).some(message => message.method === "turn/completed" && message.params.turn.id === turn.id));
  assert.ok(fs.existsSync(path.join(peer.state, id, "writer.lock")));
  fs.writeFileSync(path.join(root, "release-cli"), "release");
  await peer.complete(turn);
  assert.equal(fs.existsSync(path.join(peer.state, id, "writer.lock")), false);
  const next = await peer.turn(id, "fallback");
  await peer.complete(next);
});

test("large Unicode turns stay readable and match persisted output", async ({ peer, root }) => {
  const id = await peer.thread();
  const input = [{ type: "text", text: "CASE:unicode-limit" }, { type: "text", text: "文".repeat(500000) }];
  const turn = await peer.turn(id, "unicode-limit", { input });
  await peer.complete(turn);
  const resumed = (await peer.history(id))[0];
  const file = path.join(peer.state, id, turn.id + ".json");
  assert.ok(fs.statSync(file).size <= 2 * 1024 * 1024, "persisted UTF-8 JSON exceeded its read limit");
  assert.deepEqual(JSON.parse(fs.readFileSync(file, "utf8")), resumed);
  const shown = new Map();
  for (const message of peer.messages.slice(turn.after)) {
    if (message.method === "item/agentMessage/delta" && message.params.turnId === turn.id) {
      const { itemId, delta } = message.params;
      shown.set(itemId, (shown.get(itemId) || "") + delta);
    }
  }
  assert.deepEqual([...shown.values()], assistantTexts(resumed));
  assert.ok(assistantTexts(resumed).join("").includes("截断"), "truncated output must be explicit");
  assert.equal(resumed.items[0].content[1].text.length, 500000);
  assert.ok(auditFor(root).some(value => value.message?.type === "user"));
});

test("full access requires both flags and never bypasses AskUserQuestion", async ({ peer }) => {
  const id = await peer.thread();
  const fullAccess = { approvalPolicy: "never", sandboxPolicy: { type: "dangerFullAccess" } };
  const turn = await peer.turn(id, "permission", fullAccess);
  await peer.complete(turn);
  assert.ok(!peer.messages.slice(turn.after).some(approvalFor(turn)));
  assert.deepEqual(assistantTexts((await peer.history(id))[0]), ["TOOL_ALLOWED"]);
  for (const options of [{ approvalPolicy: "never" }, { sandboxPolicy: { type: "dangerFullAccess" } }]) {
    const restricted = await peer.turn(id, "permission", options);
    const approval = await peer.wait(approvalFor(restricted), restricted.after);
    peer.send({ id: approval.id, result: {} });
    await peer.complete(restricted);
  }
  const questionTurn = await peer.turn(id, "question", fullAccess);
  const question = await peer.wait(questionFor(questionTurn), questionTurn.after);
  assert.deepEqual(question.params.questions.map(item => item.id), ["0", "1"]);
  assert.equal(question.params.questions[0].options[0].description, "Cool");
  peer.send({ id: question.id, result: { answers: { "0": { answers: ["Blue"] }, "1": { answers: ["Local", "Other"] } } } });
  await peer.complete(questionTurn);
  assert.deepEqual(JSON.parse(assistantTexts((await peer.history(id))[0])[0]), { "Which color?": "Blue", "Which environment?": "Local, Other" });
  const skipped = await peer.turn(id, "question");
  const pending = await peer.wait(questionFor(skipped), skipped.after);
  peer.send({ id: pending.id, result: { answers: { "0": { answers: ["Blue"] } } } });
  await peer.complete(skipped);
  assert.deepEqual(assistantTexts((await peer.history(id))[0]), ["QUESTION_DENIED"]);
});

test("interrupt rejects stale turn ids, resolves approval and permits a new turn", async ({ peer }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "permission");
  const approval = await peer.wait(approvalFor(turn), turn.after);
  assert.ok((await peer.request("turn/interrupt", { threadId: id, turnId: crypto.randomUUID() })).error);
  assert.equal((await peer.ok("thread/read", { threadId: id })).thread.status, "active");
  await peer.ok("turn/interrupt", { threadId: id, turnId: turn.id });
  await peer.complete(turn, "interrupted");
  assert.ok(peer.messages.some(message => message.method === "serverRequest/resolved" && message.params.requestId === approval.id));
  peer.send({ id: approval.id, result: { permissions: approval.params.permissions } });
  const latest = (await peer.history(id))[0];
  assert.equal(latest.status, "interrupted");
  assert.ok(!JSON.stringify(latest).includes("LATE_RESULT_AFTER_INTERRUPT"));
  assert.equal(peer.messages.filter(message => message.method === "turn/completed" && message.params.turn.id === turn.id).length, 1);
  const next = await peer.turn(id, "fallback");
  await peer.complete(next);
});

test("steering write rejection or exception never accepts or later sends an unsent message", async () => {
  for (const stage of ["interrupt", "user"]) for (const failure of ["closed", "throw"]) {
    const events = [], saved = [];
    const bridge = new ClaudeBridge({ send: value => events.push(value) });
    bridge.persist = run => saved.push(JSON.parse(JSON.stringify(run.turn)));
    bridge.closeChildren = () => {};
    bridge.terminate = () => {};
    const run = {
      initialized: true, thread: { id: "fixture-thread" },
      turn: { id: "fixture-turn", status: "inProgress", items: [] },
      child: { stdin: { writable: true } }, streamedByIndex: new Map(),
      streamReplayByIndex: new Map(), streamDeltaHistoryByIndex: new Map(), toolAliases: new Map(),
    };
    bridge.active.set(run.thread.id, run);
    bridge.control = (_run, value) => {
      if ((value.type === "user") === (stage === "user")) {
        if (failure === "throw") throw new Error("fixture write failed");
        return false;
      }
      return true;
    };
    const pending = bridge.steer(run.thread, prepareInput([{ type: "text", text: "never accepted" }]), { expectedTurnId: run.turn.id });
    const rejected = assert.rejects(pending, /通道已关闭|fixture write failed/);
    if (stage === "user") assert.equal(bridge.continueSteer(run), true);
    await rejected;
    assert.equal(run.pendingSteer, null);
    assert.equal(bridge.continueSteer(run), false, "A late result must not dispatch the rejected input");
    assert.equal(run.turn.items.length, 0);
    assert.ok(!events.some(value => value.params?.item?.type === "userMessage"));
    if (stage === "user") {
      assert.equal(run.turn.status, "failed");
      assert.equal(saved.at(-1).items.length, 0, "Persisted history must not retain the rejected input");
    }
  }
});

test("explicit steering interrupts and sends text plus images on the same native process", async ({ peer, root }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "permission");
  const approval = await peer.wait(approvalFor(turn), turn.after);
  const invalid = await peer.request("turn/steer", { threadId: id, expectedTurnId: crypto.randomUUID(), input: [{ type: "text", text: "CASE:image" }] });
  assert.ok(invalid.error, "A stale turn must not interrupt or receive input");
  const image = path.join(root, "steering.png");
  fs.writeFileSync(image, Buffer.from("fixture image"));
  const steered = await peer.ok("turn/steer", { threadId: id, expectedTurnId: turn.id, input: [
    { type: "text", text: "CASE:image" }, { type: "localImage", path: image },
  ] });
  assert.equal(steered.turnId, turn.id);
  await peer.complete(turn);
  assert.ok(peer.messages.some(message => message.method === "serverRequest/resolved" && message.params.requestId === approval.id));
  const latest = (await peer.history(id))[0];
  assert.equal(latest.items.filter(item => item.type === "userMessage").length, 2);
  assert.deepEqual(assistantTexts(latest), ["IMAGE_RECEIVED"]);
  assert.equal(peer.messages.filter(message => message.method === "turn/completed" && message.params.turn.id === turn.id).length, 1);
  const audit = auditFor(root);
  assert.equal(audit.filter(value => value.type === "spawn").length, 1);
  const inputs = audit.filter(value => value.message?.type === "user");
  assert.equal(inputs.length, 2);
  assert.equal(inputs[0].pid, inputs[1].pid);
  assert.ok(inputs[1].message.message.content.some(block => block.type === "image" && block.source.data));
  assert.ok(!JSON.stringify(latest).includes("Zml4dHVyZSBpbWFnZQ=="), "History must not persist image bytes");
});

test("successive explicit steers keep one active turn and reject ordinary concurrent starts", async ({ peer, root }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "hang");
  await peer.wait(message => message.method === "item/agentMessage/delta", turn.after);
  for (let count = 0; count < 2; count++) {
    await peer.ok("turn/steer", { threadId: id, expectedTurnId: turn.id, input: [{ type: "text", text: "CASE:hang" }] });
    assert.equal((await peer.ok("thread/read", { threadId: id })).thread.status, "active");
    assert.ok((await peer.request("turn/start", { threadId: id, input: [{ type: "text", text: "Must remain queued" }] })).error);
  }
  await peer.ok("turn/steer", { threadId: id, expectedTurnId: turn.id, input: [{ type: "text", text: "CASE:fallback" }] });
  await peer.complete(turn);
  const history = (await peer.history(id))[0];
  assert.equal(history.items.filter(item => item.type === "userMessage").length, 4);
  assert.deepEqual(assistantTexts(history), ["WAITING", "WAITING", "WAITING", "FALLBACK_RESULT"], "each steered pass keeps distinct streamed/fallback output");
  assert.equal(auditFor(root).filter(value => value.type === "spawn").length, 1);
});

test("a pending steer rejects duplicates and cannot allow a racing old approval", async ({ peer, root }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "steer-held");
  const approval = await peer.wait(approvalFor(turn), turn.after);
  const pending = peer.request("turn/steer", { threadId: id, expectedTurnId: turn.id, input: [{ type: "text", text: "CASE:fallback" }] });
  await until(() => auditFor(root).some(value => value.message?.request?.subtype === "interrupt"));
  const repeated = await peer.request("turn/steer", { threadId: id, expectedTurnId: turn.id, input: [{ type: "text", text: "Must remain queued" }] });
  assert.match(repeated.error.message, /上一条引导/);
  peer.send({ id: approval.id, result: { permissions: approval.params.permissions } });
  await peer.wait(message => message.method === "serverRequest/resolved" && message.params.requestId === approval.id);
  await peer.ok("initialize");
  assert.ok(!auditFor(root).some(value => value.message?.type === "control_response"), "an interrupted old tool cannot receive a late permission grant");
  fs.writeFileSync(path.join(root, "steer-release"), "release");
  assert.equal((await pending).error, undefined);
  await peer.complete(turn);
  assert.equal((await peer.history(id))[0].items.filter(item => item.type === "userMessage").length, 2);
});

test("foreground stop cancels a pending steer without sending its queued input", async ({ peer, root }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "steer-held");
  await peer.wait(approvalFor(turn), turn.after);
  const pending = peer.request("turn/steer", { threadId: id, expectedTurnId: turn.id, input: [{ type: "text", text: "Must remain queued" }] });
  await until(() => auditFor(root).some(value => value.message?.request?.subtype === "interrupt"));
  await peer.ok("turn/interrupt", { threadId: id, turnId: turn.id });
  assert.match((await pending).error.message, /未发送/);
  await peer.complete(turn, "interrupted");
  assert.equal(auditFor(root).filter(value => value.message?.type === "user").length, 1);
  assert.equal((await peer.history(id))[0].items.filter(item => item.type === "userMessage").length, 1);
});

test("rejected steering preserves the active turn and never sends on a late result", async ({ peer, root }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "steer-rejected-late");
  await peer.wait(approvalFor(turn), turn.after);
  const rejected = await peer.request("turn/steer", { threadId: id, expectedTurnId: turn.id, input: [{ type: "text", text: "Must remain queued" }] });
  assert.match(rejected.error.message, /未发送/);
  assert.equal((await peer.ok("thread/read", { threadId: id })).thread.status, "active");
  fs.writeFileSync(path.join(root, "steer-release"), "release");
  await peer.complete(turn);
  assert.equal(auditFor(root).filter(value => value.message?.type === "user").length, 1);
  assert.equal((await peer.history(id))[0].items.filter(item => item.type === "userMessage").length, 1);
});

test("steering times out without sending and ignores the late result boundary", async ({ peer, root }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "steer-held");
  await peer.wait(approvalFor(turn), turn.after);
  const rejected = await peer.request("turn/steer", { threadId: id, expectedTurnId: turn.id, input: [{ type: "text", text: "Must remain queued" }] }, 20000);
  assert.match(rejected.error.message, /等待超时.*未发送/);
  fs.writeFileSync(path.join(root, "steer-release"), "release");
  await peer.complete(turn);
  assert.equal(auditFor(root).filter(value => value.message?.type === "user").length, 1);
  assert.equal((await peer.history(id))[0].items.filter(item => item.type === "userMessage").length, 1);
});

test("steering does not kill a background child or open another native writer", async ({ peer, root }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "delegation-background-interrupt");
  const started = await peer.wait(message => message.method === "item/completed" && message.params.turnId === turn.id && message.params.item?.kind === "started", turn.after);
  const childId = started.params.item.agentThreadId;
  await peer.ok("turn/steer", { threadId: id, expectedTurnId: turn.id, input: [{ type: "text", text: "CASE:hang" }] });
  const child = await peer.ok("thread/read", { threadId: childId });
  assert.equal(child.thread.status, "active");
  assert.equal(child.initialTurnsPage.data[0].status, "inProgress");
  await peer.ok("turn/steer", { threadId: id, expectedTurnId: turn.id, input: [{ type: "text", text: "CASE:fallback" }] });
  await peer.complete(turn);
  assert.equal((await peer.ok("thread/read", { threadId: childId })).thread.status, "active");
  assert.equal(auditFor(root).filter(value => value.type === "spawn").length, 1);
});

test("CLI cancellation resolves only its pending approval", async ({ peer, root }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "cancel-approval");
  const approval = await peer.wait(approvalFor(turn), turn.after);
  await peer.wait(message => message.method === "serverRequest/resolved" && message.params.requestId === approval.id, turn.after);
  peer.send({ id: approval.id, result: { permissions: approval.params.permissions } });
  await peer.ok("initialize");
  assert.ok(!auditFor(root).some(value => value.message?.type === "control_response"));
  await peer.ok("turn/interrupt", { threadId: id, turnId: turn.id });
  await peer.complete(turn, "interrupted");
});

test("interruption before initialize never sends a late user prompt", async ({ peer, root }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "hang", { model: "fixture-late-initialize" });
  await until(() => fs.existsSync(path.join(root, "audit.jsonl")) && auditFor(root).some(value => value.type === "initialize-held"));
  assert.match((await peer.request("turn/steer", { threadId: id, expectedTurnId: turn.id, input: [{ type: "text", text: "Must remain queued" }] })).error.message, /初始化/);
  await peer.ok("turn/interrupt", { threadId: id, turnId: turn.id });
  await peer.complete(turn, "interrupted");
  assert.ok(!auditFor(root).some(value => value.message?.type === "user"));
  assert.equal((await peer.history(id))[0].status, "interrupted");
});

test("image payload uses base64 while history stores only its remote path", async ({ peer, root }) => {
  const image = path.join(root, "fixture.png");
  const bytes = Buffer.from("89504e470d0a1a0a", "hex");
  fs.writeFileSync(image, bytes);
  const id = await peer.thread();
  const turn = await peer.turn(id, "image", { input: [{ type: "localImage", path: image }] });
  await peer.complete(turn);
  const content = auditFor(root).find(value => value.message?.type === "user").message.message.content;
  assert.deepEqual(content, [{ type: "image", source: { type: "base64", media_type: "image/png", data: bytes.toString("base64") } }]);
  const latest = (await peer.history(id))[0];
  assert.deepEqual(latest.items[0].content, [{ type: "localImage", path: image }]);
  assert.ok(!JSON.stringify(latest).includes(bytes.toString("base64")));
  assert.equal(fs.statSync(path.join(peer.state, id, "thread.json")).mode & 0o777, 0o600);
});

test("history pagination, compact views, list search and workspace isolation", async ({ peer, root }) => {
  const store = new ThreadStore(peer.state);
  const record = store.create(root, null);
  record.name = "Searchable fixture";
  for (let index = 0; index < 6; index++) {
    const id = crypto.randomUUID();
    record.turnIds.push(id);
    store.saveTurn(record, { id, status: "completed", items: [{ id: "answer-" + index, type: "agentMessage", text: "line-" + index + ":" + "x".repeat(5000) }] });
  }
  store.save(record);
  const first = await peer.ok("thread/resume", { threadId: record.id, initialTurnsPage: { limit: 2, sortDirection: "desc" } });
  assert.deepEqual(first.initialTurnsPage.data.map(turn => turn.id), record.turnIds.slice(-2).reverse());
  const second = await peer.ok("thread/turns/list", { threadId: record.id, limit: 2, cursor: first.initialTurnsPage.nextCursor });
  assert.deepEqual(second.data.map(turn => turn.id), record.turnIds.slice(2, 4).reverse());
  const last = await peer.ok("thread/turns/list", { threadId: record.id, limit: 2, cursor: second.nextCursor });
  assert.deepEqual(last.data.map(turn => turn.id), record.turnIds.slice(0, 2).reverse());
  assert.equal(last.nextCursor, null);
  const asc = await peer.ok("thread/turns/list", { threadId: record.id, limit: 2, sortDirection: "asc", cursor: record.turnIds[1] });
  assert.deepEqual(asc.data.map(turn => turn.id), record.turnIds.slice(2, 4));
  const summary = await peer.ok("thread/turns/list", { threadId: record.id, limit: 1, itemsView: "summary" });
  assert.ok(summary.data[0].items[0].text.length < 4100);
  assert.match(summary.data[0].items[0].text, /已截断/);
  const unloaded = await peer.ok("thread/turns/list", { threadId: record.id, itemsView: "notLoaded" });
  assert.ok(unloaded.data.every(turn => turn.items.length === 0 && turn.itemsView === "notLoaded"));
  assert.equal((await peer.ok("thread/read", { threadId: record.id, includeTurns: false })).initialTurnsPage, undefined);
  assert.ok((await peer.request("thread/turns/list", { threadId: record.id, cursor: "missing" })).error);
  const otherDirectory = path.join(root, "other-workspace");
  fs.mkdirSync(otherDirectory);
  await peer.thread(otherDirectory);
  const secondId = await peer.thread();
  await peer.ok("thread/name/set", { threadId: secondId, name: "Second fixture" });
  const listed = await peer.ok("thread/list", { limit: 1 });
  assert.equal(listed.data.length, 1);
  assert.equal(listed.totalCount, 2);
  assert.ok(listed.nextCursor);
  const remainder = await peer.ok("thread/list", { limit: 1, cursor: listed.nextCursor });
  assert.equal(remainder.data.length, 1);
  assert.equal(remainder.totalCount, 2);
  assert.equal(remainder.nextCursor, null);
  assert.notEqual(remainder.data[0].id, listed.data[0].id);
  assert.deepEqual((await peer.ok("thread/list", { searchTerm: "SEARCHABLE" })).data.map(thread => thread.id), [record.id]);
  assert.equal((await peer.ok("thread/list", { searchTerm: "SEARCHABLE" })).totalCount, 1);
  assert.deepEqual((await peer.ok("thread/list", { archived: true })).data, []);
  assert.ok((await peer.request("thread/list", { cursor: "missing" })).error);
});

test("bad history records are isolated and symlink reads are rejected", async ({ peer }) => {
  const good = await peer.thread();
  const broken = await peer.thread();
  const file = path.join(peer.state, broken, "thread.json");
  fs.writeFileSync(file, "{corrupt");
  assert.deepEqual((await peer.ok("thread/list")).data.map(thread => thread.id), [good]);
  assert.ok((await peer.request("thread/resume", { threadId: broken })).error);
  fs.unlinkSync(file);
  fs.symlinkSync(path.join(peer.state, good, "thread.json"), file);
  assert.ok((await peer.request("thread/resume", { threadId: broken })).error);
  const store = new ThreadStore(peer.state);
  const record = store.get(good);
  record.turnIds = [crypto.randomUUID()];
  store.save(record);
  fs.writeFileSync(path.join(peer.state, good, record.turnIds[0] + ".json"), "{bad-turn");
  assert.ok((await peer.request("thread/resume", { threadId: good })).error);
  assert.equal((await peer.ok("initialize")).serverInfo.name, "claude-code-bridge");
});

test("owning connection can rename an active thread without losing the name on later saves", async ({ peer }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "hang");
  await peer.wait(message => message.method === "item/agentMessage/delta", turn.after);
  await peer.ok("thread/name/set", { threadId: id, name: "Generated title" });
  assert.equal((await peer.ok("thread/read", { threadId: id })).thread.name, "Generated title");
  await peer.ok("turn/interrupt", { threadId: id, turnId: turn.id });
  await peer.complete(turn, "interrupted");
  assert.equal((await peer.ok("thread/resume", { threadId: id })).thread.name, "Generated title");
  const next = await peer.turn(id, "fallback");
  await peer.complete(next);
  assert.equal((await peer.ok("thread/read", { threadId: id })).thread.name, "Generated title");
});

test("two connections cannot start or rename a live writer", async ({ peer, root, fake, peers }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "hang");
  await peer.wait(message => message.method === "item/agentMessage/delta", turn.after);
  const other = new Peer(root, fake, peer.state);
  peers.push(other);
  await other.initialize();
  assert.equal((await other.ok("thread/read", { threadId: id })).thread.status, "active");
  assert.ok((await other.request("turn/start", { threadId: id, input: [{ type: "text", text: "CASE:fallback" }] })).error);
  assert.ok((await other.request("thread/name/set", { threadId: id, name: "Wrong writer" })).error);
  await peer.ok("turn/interrupt", { threadId: id, turnId: turn.id });
  await peer.complete(turn, "interrupted");
  const recovered = await other.turn(id, "fallback");
  await other.complete(recovered);
});

test("bridge crash leaves readable interrupted history and recovers a dead lock", async ({ peer, root, fake, peers }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "hang");
  await peer.wait(message => message.method === "item/agentMessage/delta", turn.after);
  await until(() => JSON.parse(fs.readFileSync(path.join(peer.state, id, "thread.json"), "utf8")).claudeSessionId === id);
  await peer.close("SIGKILL");
  assert.ok(fs.existsSync(path.join(peer.state, id, "writer.lock")));
  const restarted = new Peer(root, fake, peer.state);
  peers.push(restarted);
  await restarted.initialize();
  const snapshot = await restarted.ok("thread/resume", { threadId: id });
  assert.equal(snapshot.thread.status, "idle");
  assert.equal(snapshot.initialTurnsPage.data[0].status, "interrupted");
  assert.deepEqual(assistantTexts(snapshot.initialTurnsPage.data[0]), ["WAITING"]);
  const next = await restarted.turn(id, "fallback");
  await restarted.complete(next);
  assert.equal((await restarted.history(id)).length, 2);
});

test("CLI failure, malformed output, early exit and unknown control are bounded", async ({ peer }) => {
  for (const scenario of ["error", "malformed", "early-exit"]) {
    const id = await peer.thread();
    const turn = await peer.turn(id, scenario);
    const event = await peer.complete(turn, "failed");
    assert.ok(event.params.turn.error.message.length < 4100);
    assert.ok(!JSON.stringify(peer.messages).includes("DO_NOT_EXPOSE_RAW_CLI_STDERR"));
  }
  const id = await peer.thread();
  const turn = await peer.turn(id, "unknown-control");
  await peer.complete(turn);
  assert.deepEqual(assistantTexts((await peer.history(id))[0]), ["UNSUPPORTED_CONTROL_REJECTED"]);
});

test("invalid requests and attachment limits cannot start a CLI", async ({ peer, root }) => {
  const id = await peer.thread();
  for (const input of [[], null, [null], [{ type: "text", text: "  " }], [{ type: "unknown" }], Array.from({ length: 33 }, () => ({ type: "text", text: "x" }))]) {
    assert.ok((await peer.request("turn/start", { threadId: id, input })).error);
  }
  assert.ok((await peer.request("thread/resume", { threadId: "../../outside" })).error);
  assert.ok((await peer.request("thread/start", { cwd: "relative/path" })).error);
  assert.equal((await peer.request("unsupported/method", { threadId: id })).error.code, -32601);
  assert.equal(fs.existsSync(path.join(root, "audit.jsonl")), false);
  const image = path.join(root, "large.png");
  fs.writeFileSync(image, Buffer.alloc(5 * 1024 * 1024 + 1));
  assert.throws(() => prepareInput([{ type: "localImage", path: image }]), /5 MB/);
  fs.truncateSync(image, 4 * 1024 * 1024);
  assert.throws(() => prepareInput([{ type: "localImage", path: image }, { type: "localImage", path: image }]), /6 MB/);
  const link = path.join(root, "link.png");
  fs.symlinkSync(image, link);
  assert.throws(() => prepareInput([{ type: "localImage", path: link }]));
  assert.throws(() => prepareInput([{ type: "localImage", path: "relative.png" }]), /路径/);
  assert.throws(() => prepareInput([{ type: "localImage", path: path.join(root, "image.svg") }]), /格式/);
  assert.throws(() => prepareInput([{ type: "text", text: "x".repeat(512 * 1024 + 1) }]), /文本附件/);
  assert.equal(bounded("abc", 2), "ab\n[内容过长，已截断]");
  assert.equal(bounded(null), "");
});

test("a delegated agent becomes a child conversation with activity and message rows", async ({ peer, root }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "delegation", { model: "fixture-model" });
  await peer.complete(turn);
  const [parent] = await peer.history(id);
  const activities = parent.items.filter(item => item.type === "subAgentActivity");
  // One row per lifecycle change, in the order the parent made them: the
  // delegation starts, the parent writes to it, it reports back, and the parent
  // keeps writing to the address the report handed over.
  assert.deepEqual(activities.map(item => item.kind), ["started", "sendInput", "completed", "sendInput"]);
  const [started, relay, completed, addressed] = activities;
  // The App opens the child page by `agentThreadId` and labels the row by the
  // last path segment, so the readable agent name has to be the whole path.
  // That name is the description: several `Explore` agents spawned in one turn
  // would otherwise all read `Explore`.
  assert.ok(started.agentThreadId);
  assert.equal(started.agentPath, "查找解析器");
  assert.equal(started.message, "查找解析器");
  // The row's text comes from `kind`; its status is settled by the turn finish
  // pass like every other in-progress card.
  assert.equal(started.status, "completed");
  assert.equal(relay.status, "completed");
  assert.equal(completed.status, "completed");
  // A SendMessage is a message row, ranked by the App as `sendInput` → the
  // "已向 X 发送消息" transcript row.
  assert.equal(relay.id, "relay-one");
  assert.equal(relay.agentThreadId, started.agentThreadId);
  assert.equal(relay.agentPath, "查找解析器");
  assert.equal(relay.message, "继续处理第二个文件");
  // The teammate name and the `agentId` from the closing report address the
  // same delegated conversation, so the row stays openable.
  assert.equal(addressed.id, "relay-address");
  assert.equal(addressed.agentThreadId, started.agentThreadId);
  assert.equal(addressed.message, "再次跟进");
  // A message to a teammate the bridge never saw start stays an ordinary card
  // instead of creating a phantom collaborator.
  const ghost = parent.items.find(item => item.id === "relay-unknown");
  assert.equal(ghost.type, "mcpToolCall");
  assert.equal(ghost.title, "发送消息");
  assert.equal(parent.items.filter(item => item.type === "subAgentActivity").length, 4);
  // The child's own blocks never enter the parent transcript.
  assert.equal(parent.items.some(item => item.text === "解析器位于 codex_protocol.dart"), false);
  assert.equal(assistantTexts(parent).includes("DELEGATION_DONE"), true);

  const child = await peer.ok("thread/read", { threadId: started.agentThreadId });
  assert.equal(child.thread.parentThreadId, id);
  assert.equal(child.thread.threadSource, "subagent");
  assert.equal(child.thread.name, "查找解析器");
  assert.equal(child.thread.status, "idle");
  // The child conversation keeps its own cards, including the tool result.
  const [childTurn] = child.initialTurnsPage.data;
  assert.equal(childTurn.status, "completed");
  // The delegated page has to open on what the parent asked for, the way a
  // normal conversation opens on the user's message. The CLI replays the prompt
  // as a `user` message on the parent's transport; a missing role check turned
  // it into the sub-agent's own words, so it has to stay a user message.
  const promptItem = childTurn.items.find(item => item.type === "userMessage");
  assert.deepEqual(promptItem.content, [{ type: "text", text: "定位解析器" }]);
  assert.equal(childTurn.items.filter(item => item.type === "userMessage").length, 1);
  // The closing report is the delegation's answer, and the parent page never
  // shows it as a message of its own — so it has to end up on the child, minus
  // the `agentId` line the bridge used as an address.
  assert.deepEqual(assistantTexts(childTurn), ["解析器位于 codex_protocol.dart", "解析器已定位。"]);
  const command = childTurn.items.find(item => item.type === "commandExecution");
  assert.equal(command.command, "grep -n parseItem codex_protocol.dart");
  assert.equal(command.status, "completed");
  assert.match(command.output, /1486/);
  // A delegated conversation belongs to its parent page, not to the list.
  assert.deepEqual((await peer.ok("thread/list")).data.map(thread => thread.id), [id]);
  // The user's model governs delegated work too: per-agent frontmatter would
  // otherwise pick a smaller model for agents like Explore.
  const spawn = auditFor(root).find(value => value.type === "spawn");
  assert.equal(spawn.subagentModelEnv, "fixture-model");
  const audit = auditFor(root);
  assert.equal(audit.find(value => value.type === "spawn").args[audit.find(value => value.type === "spawn").args.indexOf("--model") + 1], "fixture-model");
});

test("the CLI's bookkeeping tail never reaches the sub-agent page", async ({ peer }) => {
  const id = await peer.thread();
  await peer.complete(await peer.turn(id, "delegation-tail"));
  // The parent carries several rows per delegation (activity, then the message
  // row), so the children are collected by identity instead of by row.
  const children = new Set((await peer.ok("thread/read", { threadId: id })).initialTurnsPage.data[0].items
    .filter(item => item.type === "subAgentActivity" && item.agentThreadId)
    .map(item => item.agentThreadId));
  const reports = [];
  for (const childId of children) {
    const [turn] = (await peer.ok("thread/read", { threadId: childId })).initialTurnsPage.data;
    reports.push(assistantTexts(turn).at(-1));
  }
  // The address and the `<usage>` block are the delegation's accounting, not the
  // agent's answer, so the page ends on the sentence either way round.
  assert.deepEqual(reports, ["第一份结论。", "第二份结论。"]);
});

test("the settings default is the only sub-agent model source", async ({ peer, root }) => {
  // 会话级子 Agent 模型已经移除：设置页写进 settings.json 的全局默认是唯一来源，
  // bridge 忽略任何 per-turn 的 subagentModel，保证会话之间不会互相串设置。
  const configDir = path.join(root, ".claude");
  fs.mkdirSync(configDir, { recursive: true });
  fs.writeFileSync(path.join(configDir, "settings.json"), JSON.stringify({ env: { CLAUDE_CODE_SUBAGENT_MODEL: "claude-sonnet-4-6" } }));
  const id = await peer.thread();
  const lastSpawn = () => auditFor(root).filter(value => value.type === "spawn").at(-1);
  const runTurn = async options => {
    await peer.complete(await peer.turn(id, "fallback", { model: "fixture-model", ...options }));
    const spawn = lastSpawn();
    // The sub-agent pin never leaks into the main model argument.
    assert.equal(spawn.args[spawn.args.indexOf("--model") + 1], "fixture-model");
    return spawn.subagentModelEnv;
  };

  assert.equal(await runTurn({}), "claude-sonnet-4-6", "the settings default applies to every conversation");
  // 过期的会话级 payload 不再被采纳，一律回到全局默认。
  assert.equal(await runTurn({ subagentModel: "claude-haiku-4-5" }), "claude-sonnet-4-6", "a per-turn choice is ignored");
  assert.equal(await runTurn({ subagentModel: "inherit" }), "claude-sonnet-4-6", "a per-turn inherit is ignored too");
});

test("an unset sub-agent choice follows the main model", async ({ peer, root }) => {
  const id = await peer.thread();
  await peer.complete(await peer.turn(id, "fallback", { model: "fixture-model" }));
  const spawn = auditFor(root).filter(value => value.type === "spawn").at(-1);
  assert.equal(spawn.subagentModelEnv, "fixture-model", "an absent choice follows the main model");
  assert.equal(spawn.args[spawn.args.indexOf("--model") + 1], "fixture-model");

  // 会话级子模型已移除，per-turn 的值（包括非法值）整条被忽略，
  // 既不会进入 CLI 参数，也不会再触发模型名校验，一律回到全局默认。
  await peer.complete(await peer.turn(id, "fallback", { model: "fixture-model", subagentModel: "-bad flag" }));
  const ignoredSpawn = auditFor(root).filter(value => value.type === "spawn").at(-1);
  assert.equal(ignoredSpawn.subagentModelEnv, "fixture-model");
  assert.equal(ignoredSpawn.args[ignoredSpawn.args.indexOf("--model") + 1], "fixture-model");
});

test("active compaction reports one notice card and never leaks the summary pass", async ({ peer, root }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "compact", { model: "fixture-model" });
  await peer.complete(turn);
  const before = auditFor(root).filter(value => value.type === "spawn").length;
  const result = await peer.ok("thread/compact/start", { threadId: id });
  assert.deepEqual(result, {});
  // The pass re-enters the same native session, so the CLI resumes it instead
  // of opening a fresh one, and it receives `/compact` as a local command.
  const spawn = auditFor(root).filter(value => value.type === "spawn").at(-1);
  assert.equal(auditFor(root).filter(value => value.type === "spawn").length, before + 1);
  const sessionId = spawn.args[spawn.args.indexOf("--resume") + 1];
  assert.ok(sessionId);
  assert.equal(spawn.subagentModelEnv, "fixture-model");
  const compaction = auditFor(root).filter(value => value.type === "input").map(value => value.message).find(message => message.type === "user" && message.message?.content?.[0]?.text === "/compact");
  assert.ok(compaction);
  // The compaction turn carries the notice and nothing else: the summary the
  // CLI writes during the pass must not appear in the conversation.
  // History pages newest-first, so the notice turn is the first entry.
  const turns = await peer.history(id);
  const compactionTurn = turns[0];
  assert.deepEqual(compactionTurn.items.map(item => item.type), ["contextCompaction"]);
  assert.equal(compactionTurn.items[0].status, "completed");
  assert.equal(compactionTurn.status, "completed");
  assert.equal(turns.length, 2);
  assert.equal(JSON.stringify(turns).includes("COMPACTION_SUMMARY_MUST_NOT_LEAK"), false);
  // Occupancy is corrected from the boundary so the context ring reflects the
  // compacted session without waiting for another model response.
  assert.equal((await peer.ok("thread/read", { threadId: id, includeTurns: false })).tokenUsage.last.inputTokens, 42000);
  // The pass released the writer, so the conversation stays usable.
  const next = await peer.turn(id, "fallback");
  await peer.complete(next);
});

test("compaction without a boundary fails with a reason instead of timing out", async ({ peer, root }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "compact-no-boundary");
  await peer.complete(turn);
  const response = await peer.request("thread/compact/start", { threadId: id });
  assert.match(response.error.message, /未完成压缩/);
  const turns = await peer.history(id);
  assert.deepEqual(turns[0].items.map(item => item.type), ["contextCompaction"]);
  assert.equal(turns[0].status, "failed");
  assert.ok(turns[0].error.message);
  // Nothing from the aborted pass may be appended to the session.
  assert.equal(JSON.stringify(turns).includes("COMPACTION_WITHOUT_BOUNDARY"), false);
  const error = await peer.request("thread/compact/start", { threadId: crypto.randomUUID() });
  assert.ok(error.error);
});

test("delegated agents of one type get distinct readable labels", async ({ peer }) => {
  const id = await peer.thread();
  await peer.complete(await peer.turn(id, "delegation-many"));
  const [parent] = await peer.history(id);
  const started = parent.items.filter(item => item.type === "subAgentActivity" && item.kind === "started");
  // The description names the row; the type would have made all three the same.
  assert.deepEqual(started.map(item => item.agentPath), ["检查 nginx 配置", "检查 nginx 配置 2", "排查 var log 下的报错"]);
  // A path separator inside a description would cut the label at the last
  // segment, because the App reads the name off the end of the path.
  assert.equal(started.some(item => item.agentPath.includes("/")), false);
  // Distinct labels must not become distinct addresses: every agent still
  // answers to the type it was spawned with.
  const addresses = started.map(item => item.agentThreadId);
  assert.equal(new Set(addresses).size, 3);
  assert.equal((await peer.ok("thread/read", { threadId: addresses[1] })).thread.name, "检查 nginx 配置 2");
});

test("a running delegated conversation reads as running on its own page", async ({ peer, root }) => {
  const id = await peer.thread();
  const turn = await peer.turn(id, "delegation-live");
  const spawned = await peer.wait(value => value.method === "item/completed" && value.params.item?.type === "subAgentActivity", turn.after);
  const childId = spawned.params.item.agentThreadId;
  // The child's own answer is stored before the page is read but is not
  // announced on the parent's transport, so wait for the fixture to stop
  // writing rather than racing it.
  await new Promise(resolve => setTimeout(resolve, 100));
  const live = await peer.ok("thread/read", { threadId: childId });
  assert.equal(live.thread.status, "active");
  // The child's turn file is written on a debounce, so the page reports
  // whatever has been persisted; the thread status is what proves the page
  // knows the delegation is still live.
  assert.equal(live.initialTurnsPage.data.length, 1);
  // A page opened mid-flight still shows what the parent asked for.
  assert.deepEqual(
    live.initialTurnsPage.data[0].items.filter(item => item.type === "userMessage").map(item => item.content[0].text),
    ["检索整个仓库"],
  );
  fs.writeFileSync(path.join(root, "live-release"), "");
  await peer.complete(turn);
  const settled = await peer.ok("thread/read", { threadId: childId });
  assert.equal(settled.thread.status, "idle");
  assert.equal(settled.initialTurnsPage.data[0].status, "completed");
  // A finished delegation ends on the answer it reported back, not on its last
  // tool card.
  assert.deepEqual(assistantTexts(settled.initialTurnsPage.data[0]), ["仍在检索中", "检索完成。"]);
});

test("a background agent survives parent completion and notifies its original turn", async ({ peer, root }) => {
  const id = await peer.thread();
  const turnOptions = { model: "fixture-model", effort: "medium" };
  const parentTurn = await peer.turn(id, "delegation-background", turnOptions);
  await peer.complete(parentTurn);
  const firstPage = await peer.history(id);
  const first = firstPage.find(turn => turn.id === parentTurn.id);
  assert.ok(first);
  const started = first.items.find(item => item.type === "subAgentActivity" && item.kind === "started");
  const waiting = first.items.find(item => item.type === "subAgentActivity" && item.kind === "waiting");
  assert.ok(started?.agentThreadId);
  assert.equal(started.status, "inProgress");
  assert.equal(waiting.message, "等待后台智能体完成");
  assert.equal(waiting.status, "inProgress");
  const childBefore = await peer.ok("thread/read", { threadId: started.agentThreadId });
  assert.equal(childBefore.thread.status, "active");

  // The detached native CLI remains the sole transport for the next turn.
  // There must be no second --resume process competing for the same session.
  const spawnCountBeforeReuse = auditFor(root).filter(value => value.type === "spawn").length;
  const rejected = await peer.request("turn/start", { threadId: id, input: [{ type: "text", text: "CASE:background-reuse" }], model: "other-model", effort: "medium" });
  assert.match(rejected.error?.message || "", /暂不能切换模型/);
  const reusedTurn = await peer.turn(id, "background-reuse", turnOptions);
  await peer.complete(reusedTurn);
  const audit = auditFor(root);
  const spawnCountAfterReuse = audit.filter(value => value.type === "spawn").length;
  assert.equal(spawnCountAfterReuse, spawnCountBeforeReuse);
  const spawnPid = audit.find(value => value.type === "spawn").pid;
  const userPids = audit.filter(value => value.type === "input" && value.message.type === "user").map(value => value.pid);
  assert.ok(userPids.length >= 2);
  assert.equal(userPids[1], spawnPid);
  const reused = (await peer.history(id)).find(turn => turn.id === reusedTurn.id);
  assert.deepEqual(assistantTexts(reused), ["BACKGROUND_REUSE_DONE"]);
  assert.equal(reused.items.some(item => item.type === "subAgentActivity" && item.kind === "waiting"), false);

  const resumedTurn = await peer.turn(id, "background-notification", turnOptions);
  await peer.complete(resumedTurn);
  const turns = await peer.history(id);
  const original = turns.find(turn => turn.id === parentTurn.id);
  assert.ok(original);
  const settledStarted = original.items.find(item => item.id === started.id);
  const settledWaiting = original.items.find(item => item.id === waiting.id);
  const completed = original.items.find(item => item.type === "subAgentActivity" && item.kind === "completed");
  assert.equal(settledStarted.status, "completed");
  assert.equal(settledWaiting.status, "completed");
  assert.equal(completed.agentThreadId, started.agentThreadId);
  assert.equal(completed.status, "completed");
  const completionEvent = peer.messages.find(message => message.method === "item/completed" && message.params.item?.id === completed.id);
  assert.equal(completionEvent.params.turnId, parentTurn.id);
  const childAfter = await peer.ok("thread/read", { threadId: started.agentThreadId });
  assert.equal(childAfter.thread.status, "idle");
  assert.equal(childAfter.initialTurnsPage.data[0].status, "completed");
  assert.ok(assistantTexts(childAfter.initialTurnsPage.data[0]).includes("后台检索完成"));
});

test("a background agent remains active when its parent turn is interrupted", async ({ peer }) => {
  const id = await peer.thread();
  const parentTurn = await peer.turn(id, "delegation-background-interrupt");
  const started = await peer.wait(message => message.method === "item/completed" && message.params.turnId === parentTurn.id && message.params.item?.kind === "started", parentTurn.after);
  const childId = started.params.item.agentThreadId;
  await peer.ok("turn/interrupt", { threadId: id, turnId: parentTurn.id });
  await peer.complete(parentTurn, "interrupted");
  const child = await peer.ok("thread/read", { threadId: childId });
  assert.equal(child.thread.status, "active");
  assert.equal(child.initialTurnsPage.data[0].status, "inProgress");
  const parent = (await peer.history(id)).find(turn => turn.id === parentTurn.id);
  const waiting = parent.items.find(item => item.type === "subAgentActivity" && item.kind === "waiting");
  assert.equal(waiting.status, "inProgress");
});

test("a hydrated background child does not add a waiting row to the next turn", async ({ peer, root, fake, peers }) => {
  const id = await peer.thread();
  const parentTurn = await peer.turn(id, "delegation-background");
  await peer.complete(parentTurn);
  const original = (await peer.history(id)).find(turn => turn.id === parentTurn.id);
  assert.equal(original.items.filter(item => item.type === "subAgentActivity" && item.kind === "waiting").length, 1);

  // Reconnect after the detached transport is gone. The child record is still
  // running on disk, so the next bridge instance hydrates it before starting
  // the new turn. Hydration must restore notification routing without painting
  // another waiting row on the new parent turn.
  await peer.close();
  // A real Claude worker can outlive a bridge transport restart. Recreate that
  // externally-owned running marker after stop() records the old transport as
  // interrupted, then verify the next process hydrates and settles it.
  const store = new ThreadStore(peer.state);
  const stoppedParent = store.readTurn(store.get(id), parentTurn.id);
  assert.equal(stoppedParent.items.some(item => item.type === "subAgentActivity" && ["started", "waiting"].includes(item.kind) && item.status === "inProgress"), false);
  const childRecord = store.list().find(thread => thread.parentThreadId === id && thread.backgroundTask?.agentId === "bg-agent-123");
  assert.ok(childRecord);
  childRecord.backgroundTask = { ...childRecord.backgroundTask, status: "running" };
  store.save(childRecord);
  const restarted = new Peer(root, fake, peer.state);
  peers.push(restarted);
  await restarted.initialize();
  const next = await restarted.turn(id, "background-notification");
  await restarted.complete(next);
  const latest = (await restarted.history(id)).find(turn => turn.id === next.id);
  assert.deepEqual(assistantTexts(latest), ["BACKGROUND_NOTIFICATION_DONE"]);
  assert.equal(latest.items.some(item => item.type === "subAgentActivity" && item.kind === "waiting"), false);
  const settled = (await restarted.history(id)).find(turn => turn.id === parentTurn.id);
  const completed = settled.items.find(item => item.type === "subAgentActivity" && item.kind === "completed");
  assert.ok(completed?.agentThreadId);
  assert.equal(completed.status, "completed");
  const child = await restarted.ok("thread/read", { threadId: completed.agentThreadId });
  assert.equal(child.initialTurnsPage.data[0].status, "completed");
});

test("a compaction pass rejected before it starts leaves no unreadable turn behind", async ({ peer, root }) => {
  const id = await peer.thread();
  await peer.complete(await peer.turn(id, "compact", { model: "fixture-model" }));
  const before = (await peer.ok("thread/resume", { threadId: id })).thread;
  // A setting the pass cannot read makes start() reject the compaction after
  // its notice turn was built. Registering that turn before start() accepted it
  // would persist a turn id whose turn file never got written, and history
  // paging reads every id in the page, so the whole conversation would stop
  // loading.
  const configuration = path.join(root, ".claude", "settings.json");
  fs.mkdirSync(path.dirname(configuration), { recursive: true });
  fs.writeFileSync(configuration, "{not json");
  const rejected = await peer.request("thread/compact/start", { threadId: id });
  assert.ok(rejected.error);
  fs.rmSync(configuration, { force: true });

  const after = (await peer.ok("thread/resume", { threadId: id })).thread;
  assert.deepEqual(after.turnIds, before.turnIds);
  assert.equal(after.status, "idle");
  assert.equal(after.activeTurnId, null);
  // Every registered turn must still be readable, and the conversation usable.
  const turns = await peer.history(id);
  assert.equal(turns.length, 1);
  assert.equal(turns[0].status, "completed");
  assert.equal(turns.some(turn => turn.items.some(item => item.type === "contextCompaction")), false);
  await peer.complete(await peer.turn(id, "fallback"));
  assert.equal(auditFor(root).filter(value => value.type === "spawn").length, 2);
});

test("malformed client JSON receives a parse error and shuts down safely", async ({ peer }) => {
  const error = peer.wait(message => message.id === null && message.error?.code === -32700);
  peer.child.stdin.write("{bad-input}\n");
  await error;
  await peer.close();
  assert.equal(peer.exit.code, 0);
});

async function main() {
  let passed = 0;
  for (const entry of cases) {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), "claude-code-protocol-"));
    const fake = path.join(root, "fake-claude.cjs");
    fs.writeFileSync(fake, "#!/usr/bin/env node\n(" + fakeClaudeMain.toString() + ")();\n", { mode: 0o700 });
    const peer = new Peer(root, fake);
    const peers = [peer];
    try {
      await peer.initialize();
      await entry.body({ peer, root, fake, peers });
      process.stdout.write("ok " + (++passed) + " - " + entry.name + "\n");
    } catch (error) {
      error.message = entry.name + ": " + error.message;
      throw error;
    } finally {
      await Promise.all(peers.map(peer => peer.close()));
      fs.rmSync(root, { recursive: true, force: true });
    }
  }
  process.stdout.write("Claude Code bridge protocol tests passed (" + passed + " scenarios)\n");
}
main().catch(error => {
  process.stderr.write((error.stack || error.message || String(error)) + "\n");
  process.exitCode = 1;
});
