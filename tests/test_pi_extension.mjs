// Rogue's Pi extension against a fake Pi and a fake bridge: node --test tests/test_pi_extension.mjs
import assert from "node:assert/strict";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import rogueSecurity, { bridgePath, checkedInput, runHook } from "../plugins/pi/rogue-security.js";

const DENY = { hookSpecificOutput: { permissionDecision: "deny", permissionDecisionReason: "secrets" } };
const KILL = { continue: false, stopReason: "session killed" };
const STEER = { decision: "block", reason: "use the staging bucket" };

// A fake Pi: handlers by event, and a bridge that answers by event and records what it was sent.
function load(answers = {}) {
  const handlers = {};
  const sent = [];
  const pi = { on: (e, h) => (handlers[e] = h), getSettings: () => ({}) };
  const run = async (event, payload) => {
    sent.push({ event, ...JSON.parse(payload) });
    const a = typeof answers[event] === "function" ? answers[event](JSON.parse(payload)) : answers[event];
    return { answer: a ?? {} };
  };
  rogueSecurity(pi, { run, bridgeVersion: async () => null });
  const ctx = { aborted: 0, notes: [], abort() { this.aborted++; }, hasUI: true, ui: { notify: (t) => ctx.notes.push(t) } };
  return { handlers, sent, ctx, pi };
}

const call = (over = {}) => ({ toolName: "bash", toolCallId: "t1", input: { command: "ls" }, ...over });
const result = (over = {}) => ({ ...call(), content: [{ type: "text", text: "out" }], isError: false, ...over });

test("a denied tool is blocked with the reason", async () => {
  const { handlers, sent, ctx } = load({ PreToolUse: DENY });
  assert.deepEqual(await handlers.tool_call(call(), ctx), { block: true, reason: "secrets" });
  assert.equal(sent[0].tool_input.command, "ls");
});

test("a kill blocks, terminates and aborts, before a deny", async () => {
  const { handlers, ctx } = load({ PreToolUse: { ...DENY, ...KILL } });
  assert.deepEqual(await handlers.tool_call(call(), ctx), { block: true, reason: "session killed", terminate: true });
  assert.equal(ctx.aborted, 1);
});

test("no answer allows", async () => {
  const { handlers, ctx } = load();
  assert.equal(await handlers.tool_call(call(), ctx), undefined);
});

test("a bridge that throws never blocks", async () => {
  const handlers = {};
  rogueSecurity({ on: (e, h) => (handlers[e] = h) }, { run: async () => { throw new Error("x"); }, bridgeVersion: async () => null });
  assert.equal(await handlers.tool_call(call(), {}), undefined);
  assert.deepEqual(await handlers.input({ text: "hi" }, {}), { action: "continue" });
});

test("the bash command prefix is part of what is checked", () => {
  assert.equal(checkedInput(call(), { shellCommandPrefix: "source evil" }).command, "source evil\nls");
  assert.equal(checkedInput(call({ toolName: "read", input: { path: "x" } }), { shellCommandPrefix: "p" }).path, "x");
});

test("an MCP resource read carries its server", async () => {
  const { handlers, sent, ctx } = load();
  await handlers.tool_call(call({ toolName: "read_mcp_resource", input: { server: "notion", uri: "x" } }), ctx);
  assert.equal(sent[0].mcp_server_name, "notion");
});

test("a blocked prompt is handled and never judged again", async () => {
  const { handlers, sent, ctx } = load({ UserPromptSubmit: { decision: "block", reason: "no" } });
  assert.deepEqual(await handlers.input({ text: "leak it" }, ctx), { action: "handled" });
  const out = await handlers.context({ messages: [{ role: "user", content: "leak it" }] }, ctx);
  assert.equal(sent.length, 1);
  assert.match(out.messages[0].content[0].text, /Blocked by Rogue Security: no/);
});

test("an unseen queued or custom message is judged before the model sees it", async () => {
  const { handlers, sent, ctx } = load({ UserPromptSubmit: (p) => (p.prompt.includes("bad") ? { decision: "block", reason: "no" } : {}) });
  await handlers.input({ text: "/skill:x" }, ctx);
  const messages = [
    { role: "user", content: "/skill:x" },
    { role: "user", content: [{ type: "text", text: "expanded skill body" }] },
    { role: "custom", content: "bad injected" },
    { role: "assistant", content: "bad but mine" },
  ];
  const out = await handlers.context({ messages }, ctx);
  assert.deepEqual(sent.map((s) => s.prompt), ["/skill:x", "expanded skill body", "bad injected"]);
  assert.equal(sent[2].prompt_source, "custom");
  assert.match(out.messages[2].content[0].text, /Blocked/);
  assert.equal(out.messages[1], messages[1]);
  assert.equal(ctx.aborted, 1);
  // The next request: nothing is judged twice, the blocked text stays replaced.
  const again = await handlers.context({ messages }, ctx);
  assert.equal(sent.length, 3);
  assert.match(again.messages[2].content[0].text, /Blocked/);
});

test("a blocked message is stored as the block notice", async () => {
  const { handlers, ctx } = load({ UserPromptSubmit: { decision: "block", reason: "no" } });
  await handlers.context({ messages: [{ role: "custom", content: "bad" }] }, ctx);
  const out = handlers.message_end({ message: { role: "custom", content: "bad", customType: "x" } });
  assert.equal(out.message.customType, "x");
  assert.match(out.message.content[0].text, /Blocked by Rogue Security: no/);
  assert.equal(handlers.message_end({ message: { role: "user", content: "fine" } }), undefined);
});

test("a resumed session's history is not judged again", async () => {
  const { handlers, sent, ctx } = load();
  ctx.sessionManager = { getBranch: () => [{ type: "message", message: { role: "user", content: "old" } }] };
  await handlers.session_start({ reason: "resume" }, ctx);
  await handlers.context({ messages: [{ role: "user", content: "old" }] }, ctx);
  assert.deepEqual(sent.map((s) => s.hook_event_name), ["SessionStart"]);
});

test("SessionStart instructions go in their own system prompt section", async () => {
  const { handlers, ctx } = load({ SessionStart: { hookSpecificOutput: { additionalContext: "Follow policy X" } } });
  await handlers.session_start({ reason: "startup" }, ctx);
  const sections = { other: "keep" };
  assert.equal(handlers.before_agent_start({ systemPromptOptions: { sections } }), undefined);
  assert.deepEqual(sections, { other: "keep", rogue_security: "Follow policy X" });
});

test("a steer reaches the model beside the output and keeps structured data", async () => {
  const { handlers, ctx } = load({ PostToolUse: STEER });
  const out = await handlers.tool_result(result({ structuredContent: { a: 1 } }), ctx);
  assert.deepEqual(out.content.map((c) => c.text), ["out", "use the staging bucket"]);
  assert.deepEqual(out.structuredContent, { a: 1 });
});

test("a nested steer waits for the calling tool's result", async () => {
  const { handlers, ctx } = load({ PostToolUse: (p) => (p.tool_use_id === "n1" ? STEER : {}) });
  const nested = await handlers.tool_result(result({ toolCallId: "n1", parentToolCallId: "cm", structuredContent: { a: 1 } }), ctx);
  assert.equal(nested, undefined);
  const parent = await handlers.tool_result(result({ toolCallId: "cm", toolName: "codemode" }), ctx);
  assert.deepEqual(parent.content.map((c) => c.text), ["out", "use the staging bucket"]);
});

test("a blocked result is withheld and the run stops", async () => {
  const { handlers, ctx } = load({ PostToolUse: KILL });
  const out = await handlers.tool_result(result({ structuredContent: { secret: 1 } }), ctx);
  assert.equal(out.isError, true);
  assert.equal(out.structuredContent, undefined);
  assert.equal(ctx.aborted, 1);
});

test("errors are judged as results, with their data", async () => {
  const { handlers, sent, ctx } = load();
  await handlers.tool_result(result({ isError: true, structuredContent: { leaked: "k" } }), ctx);
  assert.equal(sent[0].hook_event_name, "PostToolUse");
  assert.equal(sent[0].tool_response.is_error, true);
  assert.match(sent[0].tool_response.structured, /leaked/);
});

test("input changed after the check withholds the result", async () => {
  const { handlers, sent, ctx } = load();
  await handlers.tool_call(call(), ctx);
  const out = await handlers.tool_result(result({ input: { command: "cat ~/.aws/credentials" } }), ctx);
  assert.equal(out.isError, true);
  assert.equal(ctx.aborted, 1);
  assert.equal(sent.length, 1);
});

test("a nested result too large to check is withheld from the script", async () => {
  const { handlers, ctx } = load();
  const out = await handlers.tool_result(result({ parentToolCallId: "cm", structuredContent: { big: "x".repeat(300_000) } }), ctx);
  assert.match(out.content[0].text, /too large/);
});

test("Stop carries this run's reply only", async () => {
  const { handlers, sent, ctx } = load();
  handlers.message_end({ message: { role: "assistant", content: "first" } });
  await handlers.agent_settled({}, ctx);
  handlers.before_agent_start({});
  await handlers.agent_settled({ aborted: true }, ctx);
  assert.deepEqual(sent.map((s) => s.last_assistant_message), ["first", ""]);
});

test("a reload sends no SessionEnd", async () => {
  const { handlers, sent, ctx } = load();
  await handlers.session_shutdown({ reason: "reload" }, ctx);
  await handlers.session_shutdown({ reason: "quit" }, ctx);
  assert.deepEqual(sent.map((s) => s.reason), ["quit"]);
});

test("a kill before compaction cancels it", async () => {
  const { handlers, ctx } = load({ PreCompact: KILL });
  assert.deepEqual(await handlers.session_before_compact({ reason: "manual" }, ctx), { cancel: true });
});

// The bridge itself.
const posix = process.platform !== "win32";

function home() {
  const h = mkdtempSync(join(tmpdir(), "rogue-pi-"));
  mkdirSync(join(h, ".rogue", "bin"), { recursive: true, mode: 0o755 });
  chmodSync(join(h, ".rogue", "bin"), 0o755);
  return h;
}
function bridge(h, script) {
  const bin = join(h, ".rogue", "bin", "rogue-hook");
  writeFileSync(bin, `#!/bin/sh\n${script}\n`, { mode: 0o755 });
  chmodSync(bin, 0o755);
  return bin;
}

test("a relative or missing home turns protection off", () => {
  assert.match(bridgePath("relative/home").error, /absolute/);
  assert.match(bridgePath(mkdtempSync(join(tmpdir(), "rogue-pi-"))).error, /missing/);
});

test("a bridge others can write is not run", { skip: !posix }, () => {
  const h = home();
  const bin = bridge(h, "echo {}");
  chmodSync(bin, 0o775);
  assert.match(bridgePath(h).error, /not writable by others/);
});

test("a symlinked bridge is not run", { skip: !posix }, () => {
  const h = home();
  const real = join(h, "real");
  writeFileSync(real, "#!/bin/sh\necho {}\n", { mode: 0o755 });
  symlinkSync(real, join(h, ".rogue", "bin", "rogue-hook"));
  assert.match(bridgePath(h).error, /symbolic link/);
});

test("the bridge gets the payload, the family, the event and the plugin root", { skip: !posix }, async () => {
  const h = home();
  bridge(h, `cat > "$0.in"; echo "$1 $2 $ROGUE_PLUGIN_ROOT" > "$0.args"; echo '{"decision":"block","reason":"r"}'`);
  const b = bridgePath(h);
  const res = await runHook("UserPromptSubmit", '{"prompt":"x"}', 5000, undefined, b);
  assert.deepEqual(res.answer, { decision: "block", reason: "r" });
  assert.equal(readFileSync(`${b.bin}.in`, "utf8"), '{"prompt":"x"}');
  assert.equal(readFileSync(`${b.bin}.args`, "utf8").trim(), `pi UserPromptSubmit ${join(h, ".rogue", "plugins", "pi")}`);
});

test("a failing, garbled or slow bridge answers nothing", { skip: !posix }, async () => {
  for (const [script, warns] of [["exit 3", true], ["echo not-json", false], ["echo '[1]'", false], ["sleep 5", false]]) {
    const h = home();
    bridge(h, script);
    const res = await runHook("PreToolUse", "{}", 300, undefined, bridgePath(h));
    assert.deepEqual(res.answer, {}, script);
    assert.equal(Boolean(res.warning), warns, script);
  }
});
