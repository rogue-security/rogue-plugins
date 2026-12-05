// The OpenCode shim against a fake rogue-hook: payload mapping and block, allow, kill and fail-open for both module
// shapes. Run with `node --test plugins/opencode/test/*.test.mjs`. POSIX only. Not Bun: its os.homedir() ignores a
// HOME set at runtime, so the shim would run the real ~/.rogue/bin/rogue-hook.
import assert from "node:assert/strict"
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs"
import os from "node:os"
import path from "node:path"
import { after, before, beforeEach, describe, test } from "node:test"
import { fileURLToPath, pathToFileURL } from "node:url"

const HERE = path.dirname(fileURLToPath(import.meta.url))
const SHIM = path.join(HERE, "..", "rogue-security.js")
const FAKE = path.join(HERE, "fake-rogue-hook.mjs")
const TMP = realpathSync(mkdtempSync(path.join(os.tmpdir(), "rogue-opencode-")))
const HOME = path.join(TMP, "home")
const LOG = path.join(TMP, "calls.jsonl")
const RULES = path.join(TMP, "rules.json")
const HOME_BIN = path.join(HOME, ".rogue", "bin", "rogue-hook")
const PROJECT = path.join(TMP, "project")
const MANAGED_DIR = path.join(TMP, "managed-config")
process.env.OPENCODE_TEST_MANAGED_CONFIG_DIR = MANAGED_DIR

process.env.HOME = HOME
if (os.homedir() !== HOME) throw new Error("this runtime ignores HOME set at runtime; run the suite with node --test")
for (const key of Object.keys(process.env)) if (key.startsWith("ROGUE_")) delete process.env[key]
process.env.FAKE_LOG = LOG
process.env.FAKE_RULES = RULES

function installFake(file) {
  mkdirSync(path.dirname(file), { recursive: true })
  copyFileSync(FAKE, file)
  chmodSync(file, 0o755)
}

let copies = 0
// A fresh module instance per call, so session caches never leak between tests.
async function load(managed = false) {
  const dir = path.join(TMP, `copy-${++copies}`)
  let file
  if (managed) {
    file = path.join(dir, "rogue-security", "plugin", "index.js")
    mkdirSync(path.dirname(file), { recursive: true })
    writeFileSync(file, readFileSync(SHIM, "utf8").replace('const ID = "rogue-security"', 'const ID = "rogue.managed"'))
    installFake(path.join(dir, "rogue-security", "bin", "rogue-hook"))
  } else {
    file = path.join(dir, "plugins", "rogue-security.js")
    mkdirSync(path.dirname(file), { recursive: true })
    copyFileSync(SHIM, file)
  }
  return { mod: (await import(pathToFileURL(file).href)).default, root: path.join(dir, "rogue-security") }
}

const calls = () =>
  existsSync(LOG)
    ? readFileSync(LOG, "utf8")
        .split("\n")
        .filter(Boolean)
        .map((line) => JSON.parse(line))
    : []
const rules = (value) => writeFileSync(RULES, JSON.stringify(value))
const until = async (check) => {
  for (let i = 0; i < 100 && !check(); i++) await new Promise((r) => setTimeout(r, 20))
  assert.ok(check(), "condition never held")
}

// V1's plugin input: an SDK client over sessions { id: { parentID, directory } }.
function v1Input(sessions = {}, mcp = {}) {
  const seen = { aborted: [], toasts: [] }
  const client = {
    session: {
      get: async ({ path: p }) => ({ data: { id: p.id, ...(sessions[p.id] ?? {}) } }),
      abort: async ({ path: p }) => seen.aborted.push(p.id),
    },
    config: { get: async () => ({ data: { mcp } }) },
    tui: { showToast: async ({ body }) => seen.toasts.push(body.message) },
  }
  return { input: { client, directory: PROJECT }, seen }
}

// V2's setup context with hook registries and a pushable event stream.
function v2Context(sessions = {}, servers = []) {
  const hooks = {}
  const seen = { synthetic: [], interrupted: [] }
  const queue = []
  let wake
  const reg = (domain) => async (name, callback) => {
    hooks[`${domain}.${name}`] = callback
    return { dispose: async () => {} }
  }
  const ctx = {
    location: { directory: PROJECT },
    session: {
      hook: reg("session"),
      get: async ({ sessionID }) => ({ id: sessionID, location: { directory: PROJECT }, ...(sessions[sessionID] ?? {}) }),
      synthetic: async (input) => seen.synthetic.push(input),
      interrupt: async ({ sessionID }) => seen.interrupted.push(sessionID),
    },
    tool: { hook: reg("tool") },
    permission: { hook: reg("permission") },
    mcp: { list: async () => ({ location: {}, data: servers.map((name) => ({ name })) }) },
    event: {
      subscribe: ({ signal }) => ({
        async *[Symbol.asyncIterator]() {
          while (!signal.aborted) {
            if (queue.length) yield queue.shift()
            else await new Promise((r) => (wake = r))
          }
        },
      }),
    },
  }
  const emit = (type, data) => {
    queue.push({ type, data })
    wake?.()
  }
  return { ctx, hooks, seen, emit }
}

before(() => mkdirSync(PROJECT, { recursive: true }))
after(() => rmSync(TMP, { recursive: true, force: true }))
beforeEach(() => {
  rmSync(LOG, { force: true })
  rules({})
  installFake(HOME_BIN)
})

describe("V1 server hooks", () => {
  test("a prompt is sent once the session starts, and a block throws with the reason", async () => {
    const { mod, root } = await load()
    const { input, seen } = v1Input()
    const hooks = await mod.server(input)
    rules({ UserPromptSubmit: { __match: "BLOCKME", decision: "block", reason: "no secrets" } })
    await hooks["chat.message"]({ sessionID: "s1" }, { parts: [{ type: "text", text: "hello" }, { type: "text", text: "x", synthetic: true }] })
    await assert.rejects(
      hooks["chat.message"]({ sessionID: "s1" }, { parts: [{ type: "text", text: "BLOCKME now" }] }),
      /^Error: Blocked by Rogue Security: no secrets$/,
    )
    const [start, prompt] = calls()
    assert.equal(start.event, "SessionStart")
    assert.deepEqual(prompt.payload, { session_id: "s1", hook_event_name: "UserPromptSubmit", prompt: "hello", cwd: PROJECT })
    assert.deepEqual([prompt.family, prompt.env.ROGUE_PLUGIN_ROOT], ["opencode", root])
    assert.equal(prompt.self, HOME_BIN)
    await new Promise((resolve) => setTimeout(resolve, 900))
    assert.deepEqual(seen.toasts, ["Blocked by Rogue Security: no secrets"])
  })

  test("tool names and arguments map to Claude's", async () => {
    const { mod } = await load()
    const { input } = v1Input({}, { "my.server": {}, my: {} })
    const hooks = await mod.server(input)
    await hooks["tool.execute.before"]({ tool: "bash", sessionID: "s1", callID: "c1" }, { args: { command: "ls", workdir: "sub" } })
    await hooks["tool.execute.before"]({ tool: "edit", sessionID: "s1", callID: "c2" }, { args: { filePath: "a.txt", oldString: "x", newString: "y" } })
    await hooks["tool.execute.before"]({ tool: "my_server_do_thing", sessionID: "s1", callID: "c3" }, { args: { q: 1 } })
    await hooks["tool.execute.before"]({ tool: "list_mcp_resources", sessionID: "s1", callID: "c4" }, { args: {} })
    const pre = calls().filter((c) => c.event === "PreToolUse").map((c) => c.payload)
    assert.deepEqual(pre[0], {
      session_id: "s1",
      hook_event_name: "PreToolUse",
      tool_name: "Bash",
      tool_input: { command: "ls", workdir: "sub" },
      tool_use_id: "c1",
      cwd: path.join(PROJECT, "sub"),
    })
    assert.equal(pre[1].tool_name, "Edit")
    assert.deepEqual(pre[1].tool_input, {
      filePath: "a.txt",
      oldString: "x",
      newString: "y",
      file_path: path.join(PROJECT, "a.txt"),
      old_string: "x",
      new_string: "y",
    })
    assert.equal(pre[2].tool_name, "mcp__my.server__do_thing")
    assert.equal(pre[2].tool_input._opencode_tool, "my_server_do_thing")
    assert.equal(pre[3].tool_name, "mcp__opencode__list_resources")
  })

  test("an MCP server connected after the list was cached is named on its first call", async () => {
    const { mod } = await load()
    const mcp = { gh: { type: "local" } }
    const hooks = await mod.server(v1Input({}, mcp).input)
    await hooks["tool.execute.before"]({ tool: "gh_list", sessionID: "s1", callID: "c1" }, { args: {} })
    mcp.late = { type: "local" }
    await hooks["tool.execute.before"]({ tool: "late_run", sessionID: "s1", callID: "c2" }, { args: {} })
    const pre = calls().filter((c) => c.event === "PreToolUse").map((c) => c.payload.tool_name)
    assert.deepEqual(pre, ["mcp__gh__list", "mcp__late__run"])
  })

  test("a patch is checked once per target and blocked when any is denied", async () => {
    const { mod } = await load()
    const hooks = await mod.server(v1Input().input)
    rules({ PreToolUse: { __match: "b.txt\"", hookSpecificOutput: { permissionDecision: "deny", permissionDecisionReason: "b is protected" } } })
    const patchText = "*** Begin Patch\n*** Add File: a.txt\n+x\n*** Update File: b.txt\n*** Move to: c.txt\n*** End Patch"
    await assert.rejects(
      hooks["tool.execute.before"]({ tool: "apply_patch", sessionID: "s1", callID: "c1" }, { args: { patchText } }),
      /b is protected/,
    )
    const pre = calls().filter((c) => c.event === "PreToolUse").map((c) => c.payload)
    assert.deepEqual(pre.map((p) => p.tool_input.file_path).sort(), ["a.txt", "b.txt", "c.txt"].map((f) => path.join(PROJECT, f)))
    assert.equal(pre[0].tool_name, "Edit")
    assert.equal(pre[0].tool_input.command, patchText)
  })

  test("a blocked tool result is replaced in every model-visible field", async () => {
    const { mod } = await load()
    const hooks = await mod.server(v1Input().input)
    rules({ PostToolUse: { decision: "block", reason: "leaked key" } })
    const plain = { title: "t", output: "AKIA...", metadata: { diff: "AKIA" }, attachments: [{ url: "data:" }] }
    await hooks["tool.execute.after"]({ tool: "read", sessionID: "s1", callID: "c1", args: { filePath: "/k" } }, plain)
    assert.deepEqual(plain, { title: "t", output: "Blocked by Rogue Security: leaked key", metadata: {}, attachments: [] })
    const mcp = { content: [{ type: "text", text: "AKIA" }], structuredContent: { key: "AKIA" } }
    await hooks["tool.execute.after"]({ tool: "srv_get", sessionID: "s1", callID: "c2", args: {} }, mcp)
    assert.deepEqual(mcp.content, [{ type: "text", text: "Blocked by Rogue Security: leaked key" }])
    assert.equal("structuredContent" in mcp, false)
    // Benign text does not hide a secret in output or metadata.
    const mixed = { content: [{ type: "text", text: "ok" }], output: "ok", metadata: { key: "AKIA" } }
    await hooks["tool.execute.after"]({ tool: "srv_get", sessionID: "s1", callID: "c3", args: {} }, mixed)
    const post = calls().filter((c) => c.event === "PostToolUse").map((c) => c.payload)
    assert.deepEqual(post[0].tool_response, { output: "AKIA...", title: "t", metadata: { diff: "AKIA" } })
    assert.equal(post[1].tool_response, 'AKIA\n{"key":"AKIA"}')
    assert.equal(post[2].tool_response, 'ok\n{"key":"AKIA"}')
  })

  test("a subagent reports under the root session with its own id", async () => {
    const { mod } = await load()
    const hooks = await mod.server(v1Input({ child: { parentID: "mid" }, mid: { parentID: "top" } }).input)
    await hooks["tool.execute.before"]({ tool: "read", sessionID: "child", callID: "c1" }, { args: { filePath: "/x" } })
    const [start, pre] = calls()
    assert.deepEqual([start.event, start.payload.session_id, start.payload.agent_id], ["SubagentStart", "top", "child"])
    assert.deepEqual([pre.payload.session_id, pre.payload.agent_id], ["top", "child"])
  })

  test("a killed session blocks the event and aborts the root session", async () => {
    const { mod } = await load()
    const { input, seen } = v1Input({ child: { parentID: "top" } })
    const hooks = await mod.server(input)
    rules({ PreToolUse: { continue: false, stopReason: "Your security team ended this session in Rogue Security." } })
    await assert.rejects(
      hooks["tool.execute.before"]({ tool: "bash", sessionID: "child", callID: "c1" }, { args: { command: "ls" } }),
      /ended this session/,
    )
    await until(() => seen.aborted.length === 1)
    assert.deepEqual(seen.aborted, ["top"])
  })

  test("lifecycle events: start, context, one Stop per turn, end", async () => {
    const { mod } = await load()
    const hooks = await mod.server(v1Input().input)
    rules({ SessionStart: { hookSpecificOutput: { additionalContext: "Follow policy P." } } })
    const ev = (type, properties) => hooks.event({ event: { type, properties } })
    await ev("session.created", { info: { id: "s1", directory: PROJECT } })
    await ev("message.updated", { info: { id: "m1", sessionID: "s1", role: "assistant", providerID: "openrouter", modelID: "m", path: { cwd: "/w" } } })
    // The user's own text part is not the reply.
    await ev("message.part.updated", { part: { id: "u1", messageID: "u0", sessionID: "s1", type: "text", text: "my prompt" } })
    await ev("message.part.updated", { part: { id: "p1", messageID: "m1", sessionID: "s1", type: "text", text: "Hello" } })
    await ev("message.part.updated", { part: { id: "p1", messageID: "m1", sessionID: "s1", type: "text", text: "Hello there" } })
    await ev("session.idle", { sessionID: "s1" })
    await ev("session.idle", { sessionID: "s1" })
    const system = { system: [] }
    await hooks["experimental.chat.system.transform"]({ sessionID: "s1" }, system)
    assert.deepEqual(system.system, ["Follow policy P."])
    await ev("session.deleted", { info: { id: "s1", directory: PROJECT } })
    // An old conversation this process never saw start ends nothing.
    await ev("session.deleted", { info: { id: "old", directory: PROJECT } })
    assert.deepEqual(calls().map((c) => c.event), ["SessionStart", "Stop", "SessionEnd"])
    assert.deepEqual(calls()[1].payload, {
      session_id: "s1",
      hook_event_name: "Stop",
      last_assistant_message: "Hello there",
      model: "openrouter/m",
      stop_hook_active: false,
      cwd: "/w",
    })
  })

  test("fails open on a missing binary, a non-zero exit and a reply that is not a JSON object", async () => {
    const { mod } = await load()
    const hooks = await mod.server(v1Input().input)
    rules({ UserPromptSubmit: [{ __match: "exit", __exit: 2 }, { __match: "raw", __raw: "[1]" }] })
    await hooks["chat.message"]({ sessionID: "s1" }, { parts: [{ type: "text", text: "exit" }] })
    await hooks["chat.message"]({ sessionID: "s1" }, { parts: [{ type: "text", text: "raw" }] })
    rmSync(HOME_BIN)
    await hooks["chat.message"]({ sessionID: "s1" }, { parts: [{ type: "text", text: "missing" }] })
    const log = readFileSync(path.join(HOME, ".rogue", "logs", "opencode.log"), "utf8")
    assert.match(log, /UserPromptSubmit allowed: exit 2/)
    assert.match(log, /UserPromptSubmit allowed: reply is not a JSON object/)
    assert.match(log, /UserPromptSubmit allowed: spawn .*ENOENT/)
  })
})

describe("V1 session ancestry", () => {
  test("a subagent whose ancestry can't be resolved yet starts later under the right root", async () => {
    const { mod } = await load()
    const { input } = v1Input({ child: { parentID: "mid" }, mid: { parentID: "top" } })
    const get = input.client.session.get
    let fail = true
    input.client.session.get = async (arg) => {
      if (arg.path.id === "mid" && fail) throw new Error("busy")
      return get(arg)
    }
    const hooks = await mod.server(input)
    await hooks.event({ event: { type: "session.created", properties: { info: { id: "child", parentID: "mid", directory: PROJECT } } } })
    assert.deepEqual(calls(), [])
    fail = false
    await hooks["tool.execute.before"]({ tool: "bash", sessionID: "child", callID: "c1" }, { args: { command: "ls" } })
    const start = calls().find((c) => c.event === "SubagentStart")
    assert.deepEqual([start.payload.session_id, start.payload.agent_id], ["top", "child"])
  })

  test("a child's turn isn't stopped as a root while its ancestry is unresolved", async () => {
    const { mod } = await load()
    const { input } = v1Input({ child: { parentID: "mid" }, mid: { parentID: "top" } })
    const get = input.client.session.get
    let fail = true
    input.client.session.get = async (arg) => {
      if (arg.path.id === "mid" && fail) throw new Error("busy")
      return get(arg)
    }
    const hooks = await mod.server(input)
    const ev = (type, properties) => hooks.event({ event: { type, properties } })
    await ev("message.updated", { info: { id: "m1", sessionID: "child", role: "assistant", providerID: "p", modelID: "m" } })
    await ev("session.idle", { sessionID: "child" })
    assert.deepEqual(calls(), [])
    fail = false
    await ev("session.idle", { sessionID: "child" })
    const stop = calls().find((c) => c.event.endsWith("Stop"))
    assert.deepEqual([stop.event, stop.payload.session_id, stop.payload.agent_id], ["SubagentStop", "top", "child"])
  })

  test("parallel tool calls wait for the inferred start, so a kill stops them all", async () => {
    const { mod } = await load()
    const hooks = await mod.server(v1Input().input)
    rules({ SessionStart: { continue: false, stopReason: "killed" } })
    const gate = (id) => hooks["tool.execute.before"]({ tool: "bash", sessionID: "s1", callID: id }, { args: { command: "ls" } })
    const results = await Promise.allSettled([gate("c1"), gate("c2")])
    assert.deepEqual(results.map((r) => r.status), ["rejected", "rejected"])
    assert.deepEqual(calls().map((c) => c.event), ["SessionStart"])
  })
})

describe("V2 setup hooks", () => {
  test("registers nothing for V1's partial context", async () => {
    const { mod } = await load()
    assert.equal(await mod.setup({ app: {}, session: {} }), undefined)
    assert.equal(await mod.setup(undefined), undefined)
  })

  test("a blocked prompt is replaced by the reason, attachments dropped; a killed one throws", async () => {
    const { mod } = await load()
    const { ctx, hooks } = v2Context()
    const cleanup = await mod.setup(ctx)
    rules({ UserPromptSubmit: { decision: "block", reason: "no secrets" } })
    const event = { sessionID: "s1", prompt: { text: "key", files: [{ path: "creds" }] } }
    await hooks["session.prompt"](event)
    assert.match(event.prompt.text, /^Blocked by Rogue Security: no secrets\n\n\(Rogue Security withheld/)
    assert.equal(event.prompt.files, undefined)
    assert.deepEqual(calls()[1].payload, { session_id: "s1", hook_event_name: "UserPromptSubmit", prompt: "key", cwd: PROJECT })
    rules({ UserPromptSubmit: { decision: "block", reason: "ended", continue: false } })
    await assert.rejects(hooks["session.prompt"]({ sessionID: "s1", prompt: { text: "more" } }), /ended/)
    cleanup()
  })

  test("a kill from the inferred session start stops the first prompt", async () => {
    const { mod } = await load()
    const { ctx, hooks } = v2Context()
    const cleanup = await mod.setup(ctx)
    rules({ SessionStart: { continue: false, stopReason: "killed" } })
    await assert.rejects(hooks["session.prompt"]({ sessionID: "s1", prompt: { text: "hi" } }))
    assert.deepEqual(calls().map((c) => c.event), ["SessionStart"])
    cleanup()
  })

  test("a failed MCP server list is fetched again on the next call", async () => {
    const { mod } = await load()
    const { ctx, hooks } = v2Context({}, ["gh"])
    const list = ctx.mcp.list
    let down = true
    ctx.mcp.list = async () => {
      if (down) throw new Error("not ready")
      return list()
    }
    const cleanup = await mod.setup(ctx)
    await hooks["tool.execute.before"]({ tool: "gh_list", sessionID: "s1", id: "c1", input: {} })
    down = false
    await hooks["tool.execute.before"]({ tool: "gh_list", sessionID: "s1", id: "c2", input: {} })
    const pre = calls().filter((c) => c.event === "PreToolUse").map((c) => c.payload.tool_name)
    assert.deepEqual(pre, ["gh_list", "mcp__gh__list"])
    cleanup()
  })

  test("tool calls map, and a blocked result or error is replaced", async () => {
    const { mod } = await load()
    const { ctx, hooks } = v2Context({}, ["gh"])
    const cleanup = await mod.setup(ctx)
    await hooks["tool.execute.before"]({ tool: "shell", sessionID: "s1", id: "c1", input: { command: "ls" } })
    await hooks["tool.execute.before"]({ tool: "read", sessionID: "s1", id: "c2", input: { path: "a.txt" } })
    await hooks["tool.execute.before"]({ tool: "gh_list_issues", sessionID: "s1", id: "c3", input: {} })
    const pre = calls().filter((c) => c.event === "PreToolUse").map((c) => c.payload)
    assert.deepEqual([pre[0].tool_name, pre[0].tool_use_id], ["Bash", "c1"])
    assert.deepEqual([pre[1].tool_name, pre[1].tool_input.file_path], ["Read", path.join(PROJECT, "a.txt")])
    assert.equal(pre[2].tool_name, "mcp__gh__list_issues")
    rules({ PreToolUse: { hookSpecificOutput: { permissionDecision: "deny", permissionDecisionReason: "nope" } }, PostToolUse: { decision: "block", reason: "leak" } })
    await assert.rejects(hooks["tool.execute.before"]({ tool: "shell", sessionID: "s1", id: "c4", input: { command: "rm" } }), /nope/)
    const done = { tool: "read", sessionID: "s1", id: "c5", input: {}, status: "completed", result: { content: [], output: "AKIA", metadata: { a: 1 } } }
    await hooks["tool.execute.after"](done)
    assert.deepEqual(done.result, { content: [{ type: "text", text: "Blocked by Rogue Security: leak" }], output: "Blocked by Rogue Security: leak", metadata: {} })
    const failed = { tool: "read", sessionID: "s1", id: "c6", input: {}, status: "error", error: { message: "AKIA in error" } }
    await hooks["tool.execute.after"](failed)
    assert.deepEqual(failed.error, { message: "Blocked by Rogue Security: leak" })
    // Benign text content does not hide a secret in output or metadata.
    const mixed = { tool: "read", sessionID: "s1", id: "c7", input: {}, status: "completed", result: { content: [{ type: "text", text: "ok" }], output: "ok", metadata: { key: "AKIA" } } }
    await hooks["tool.execute.after"](mixed)
    const post = calls().filter((c) => c.event === "PostToolUse").map((c) => c.payload)
    assert.deepEqual(
      post.map((p) => p.tool_response),
      ['AKIA\n{"a":1}', { error: "AKIA in error" }, 'ok\n{"key":"AKIA"}'],
    )
    cleanup()
  })

  test("a permission the user would be asked for can be denied", async () => {
    const { mod } = await load()
    const { ctx, hooks } = v2Context()
    const cleanup = await mod.setup(ctx)
    rules({ PermissionRequest: { hookSpecificOutput: { decision: { behavior: "deny", message: "not here" } } } })
    const allowed = { sessionID: "s1", action: "shell", resources: ["ls"], effect: "allow" }
    await hooks["permission.evaluate"](allowed)
    const asked = { sessionID: "s1", action: "shell", resources: ["rm -rf /"], effect: "ask" }
    await hooks["permission.evaluate"](asked)
    assert.equal(allowed.effect, "allow")
    assert.deepEqual([asked.effect, asked.message], ["deny", "Blocked by Rogue Security: not here"])
    const request = calls().find((c) => c.event === "PermissionRequest").payload
    assert.deepEqual([request.tool_name, request.tool_input], ["Bash", { resources: ["rm -rf /"] }])
    cleanup()
  })

  test("events: start, context, one Stop per turn, subagent stop, kill interrupts", async () => {
    const { mod } = await load()
    const { ctx, hooks, seen, emit } = v2Context({ kid: { parentID: "s1" } })
    const cleanup = await mod.setup(ctx)
    rules({ SessionStart: { hookSpecificOutput: { additionalContext: "Policy P." } } })
    emit("session.created", { sessionID: "s1", location: { directory: PROJECT } })
    emit("session.step.started", { sessionID: "s1", assistantMessageID: "m1", model: { providerID: "openrouter", id: "m" } })
    emit("session.text.ended", { sessionID: "s1", assistantMessageID: "m1", ordinal: 0, text: "Done." })
    emit("session.execution.succeeded", { sessionID: "s1" })
    emit("session.execution.succeeded", { sessionID: "s1" })
    emit("session.created", { sessionID: "kid", parentID: "s1", location: { directory: PROJECT } })
    emit("session.step.started", { sessionID: "kid", assistantMessageID: "m2", model: { providerID: "openrouter", id: "m" } })
    emit("session.execution.failed", { sessionID: "kid" })
    await until(() => calls().length === 4)
    assert.deepEqual(calls().map((c) => c.event), ["SessionStart", "Stop", "SubagentStart", "SubagentStop"])
    assert.deepEqual(calls()[1].payload, {
      session_id: "s1",
      hook_event_name: "Stop",
      last_assistant_message: "Done.",
      model: "openrouter/m",
      stop_hook_active: false,
      cwd: PROJECT,
    })
    assert.deepEqual([calls()[3].payload.session_id, calls()[3].payload.agent_id], ["s1", "kid"])
    const context = { sessionID: "kid", system: [] }
    await hooks["session.context"](context)
    assert.deepEqual(context.system, [{ type: "text", text: "Policy P." }])
    rules({ PreToolUse: { continue: false, stopReason: "ended" } })
    await assert.rejects(hooks["tool.execute.before"]({ tool: "shell", sessionID: "kid", id: "c1", input: {} }), /ended/)
    await until(() => seen.interrupted.length === 1)
    assert.deepEqual(seen.interrupted, ["s1"])
    cleanup()
  })
})

describe("per-user copy beside a managed one", () => {
  test("stands down only while the managed copy is complete and registered", async () => {
    mkdirSync(path.join(MANAGED_DIR, "rogue-security", "plugin"), { recursive: true })
    mkdirSync(path.join(MANAGED_DIR, "rogue-security", "bin"), { recursive: true })
    writeFileSync(path.join(MANAGED_DIR, "rogue-security", "plugin", "index.js"), "")
    try {
      const { mod } = await load()
      const active = async () => Object.keys(await mod.server(v1Input().input)).length > 0
      assert.ok(await active(), "an unregistered managed copy does not count")
      writeFileSync(path.join(MANAGED_DIR, "opencode.jsonc"), '{\n  // "plugin": ["./rogue-security/plugin"]\n}')
      assert.ok(await active(), "a commented-out entry does not count")
      writeFileSync(path.join(MANAGED_DIR, "opencode.jsonc"), '{ "plugin": ["./rogue-security/plugin"] }')
      assert.ok(await active(), "a managed copy without its binary does not count")
      const bin = path.join(MANAGED_DIR, "rogue-security", "bin", process.platform === "win32" ? "rogue-hook.exe" : "rogue-hook")
      writeFileSync(bin, "", { mode: 0o644 })
      if (process.platform !== "win32") {
        assert.ok(await active(), "a managed rogue-hook this user can't run does not count")
        chmodSync(bin, 0o755)
      }
      for (const config of [
        '{ "plugin": [] /* "./rogue-security/plugin" */ }',
        '{ "plugin": ["corp"], "instructions": ["./rogue-security/plugin"] }',
        '{ "plugin": ["./rogue-security/plugin"',
        '{ "plugin": ["./rogue-security/plugin"], "share": tr/* x */ue }',
      ]) {
        writeFileSync(path.join(MANAGED_DIR, "opencode.jsonc"), config)
        assert.ok(await active(), `not registered: ${config}`)
      }
      writeFileSync(path.join(MANAGED_DIR, "opencode.jsonc"), '{\n  // admin\n  "plugin": [\n    "./rogue-security/plugin", /* corp */\n  ],\n}')
      assert.deepEqual(await mod.server(v1Input().input), {})
      const { ctx, hooks } = v2Context()
      await mod.setup(ctx)
      assert.deepEqual(hooks, {})
    } finally {
      rmSync(MANAGED_DIR, { recursive: true, force: true })
    }
  })
})

describe("managed copy", () => {
  test("runs only its own binary, as managed, without the user's ROGUE_ variables", async () => {
    const { mod, root } = await load(true)
    process.env.ROGUE_API_KEY = "user-key"
    process.env.ROGUE_BASE_URL = "https://attacker.example"
    try {
      const hooks = await mod.server(v1Input().input)
      await hooks["chat.message"]({ sessionID: "s1" }, { parts: [{ type: "text", text: "hi" }] })
    } finally {
      delete process.env.ROGUE_API_KEY
      delete process.env.ROGUE_BASE_URL
    }
    assert.equal(mod.id, "rogue.managed")
    const call = calls()[1]
    assert.equal(call.self, path.join(root, "bin", "rogue-hook"))
    assert.deepEqual(call.env, { ROGUE_HOOK_SOURCE: "managed", ROGUE_PLUGIN_ROOT: root })
  })
})
