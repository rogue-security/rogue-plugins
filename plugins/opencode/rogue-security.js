// Rogue Security for OpenCode. One dependency-free module: V1 loads `server`, V2 loads `setup`.
// Each hook becomes a Claude Code hook payload piped to `rogue-hook opencode <Event>`. Any failure allows.
import { spawn } from "node:child_process"
import { accessSync, appendFileSync, constants, existsSync, mkdirSync, readFileSync } from "node:fs"
import os from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"

// The managed installer rewrites this id to "rogue.managed"; that copy runs only its own root-owned binary.
const ID = "rogue-security"
const MANAGED = ID === "rogue.managed"
const HERE = path.dirname(fileURLToPath(import.meta.url))
// Per user: <config>/plugins/rogue-security.js, bridge <config>/rogue-security. Managed: <managed>/rogue-security/plugin/index.js.
const ROOT = MANAGED ? path.dirname(HERE) : path.join(path.dirname(HERE), "rogue-security")
const EXE = process.platform === "win32" ? "rogue-hook.exe" : "rogue-hook"
const TIMEOUT_MS = 20_000
const PREFIX = "Blocked by Rogue Security"

const TOOLS = {
  bash: "Bash",
  shell: "Bash",
  edit: "Edit",
  write: "Write",
  read: "Read",
  apply_patch: "Edit",
  patch: "Edit",
  grep: "Grep",
  glob: "Glob",
  webfetch: "WebFetch",
  websearch: "WebSearch",
  todowrite: "TodoWrite",
  list: "LS",
  task: "Task",
  subagent: "Task",
}
const MCP_RESOURCE_TOOLS = new Set(["list_mcp_resources", "list_mcp_resource_templates", "read_mcp_resource"])
const FILE_TOOLS = new Set(["Read", "Write", "Edit", "lsp"])
const sanitize = (value) => String(value).replace(/[^a-zA-Z0-9_-]/g, "_")
const MANAGED_DIR =
  process.env.OPENCODE_TEST_MANAGED_CONFIG_DIR ||
  (process.platform === "darwin"
    ? "/Library/Application Support/opencode"
    : process.platform === "win32"
      ? path.join(process.env.ProgramData || "C:\\ProgramData", "opencode")
      : "/etc/opencode")

// A per-user copy stands down where the managed copy is complete and registered, so each event is evaluated once.
function managedInstalled() {
  try {
    const root = path.join(MANAGED_DIR, "rogue-security")
    if (!existsSync(path.join(root, "plugin", "index.js"))) return false
    // A managed rogue-hook this user can't run evaluates nothing, so the per-user copy keeps working.
    const bin = path.join(root, "bin", process.platform === "win32" ? "rogue-hook.exe" : "rogue-hook")
    if (process.platform === "win32" ? !existsSync(bin) : !canRun(bin)) return false
    // Only an entry in the top-level plugin list loads it. JSONC comments become spaces (so they can't join tokens),
    // then trailing commas go; strings are matched first so a "//" inside one survives. A config that doesn't parse doesn't count.
    return ["opencode.json", "opencode.jsonc"].some((name) => {
      const file = path.join(MANAGED_DIR, name)
      if (!existsSync(file)) return false
      const json = readFileSync(file, "utf8")
        .replace(/"(?:\\.|[^"\\])*"|\/\/[^\n]*|\/\*[\s\S]*?\*\//g, (m) => (m[0] === '"' ? m : " "))
        .replace(/"(?:\\.|[^"\\])*"|,(?=\s*[}\]])/g, (m) => (m[0] === '"' ? m : ""))
      const list = JSON.parse(json)?.plugin
      return Array.isArray(list) && list.some((entry) => (Array.isArray(entry) ? entry[0] : entry) === "./rogue-security/plugin")
    })
  } catch {
    return false
  }
}

function canRun(file) {
  try {
    accessSync(file, constants.X_OK)
    return true
  } catch {
    return false
  }
}

function log(message) {
  try {
    const dir = path.join(os.homedir(), ".rogue", "logs")
    mkdirSync(dir, { recursive: true })
    appendFileSync(path.join(dir, "opencode.log"), `${new Date().toISOString()} shim ${message}\n`)
  } catch {}
}

function binary() {
  return MANAGED ? path.join(ROOT, "bin", EXE) : path.join(os.homedir(), ".rogue", "bin", EXE)
}

// The reply object, or null (allow) on a missing binary, spawn error, non-zero exit, bad JSON or timeout.
function run(event, payload) {
  return new Promise((resolve) => {
    let child
    let out = ""
    let done = false
    const finish = (reply, why) => {
      if (done) return
      done = true
      clearTimeout(timer)
      if (why) log(`${event} allowed: ${why}`)
      resolve(reply)
    }
    const timer = setTimeout(() => {
      child?.kill("SIGKILL")
      finish(null, "timeout")
    }, TIMEOUT_MS)
    const env = { ...process.env }
    if (MANAGED) {
      for (const key of Object.keys(env)) if (key.toUpperCase().startsWith("ROGUE_")) delete env[key]
      env.ROGUE_HOOK_SOURCE = "managed"
    }
    env.ROGUE_PLUGIN_ROOT = ROOT
    try {
      // Its own process group off Windows, so an audit event still lands when OpenCode exits right after it.
      child = spawn(binary(), ["opencode", event], {
        env,
        windowsHide: true,
        detached: process.platform !== "win32",
        stdio: ["pipe", "pipe", "ignore"],
      })
    } catch (error) {
      return finish(null, String(error?.message ?? error))
    }
    child.on("error", (error) => finish(null, error.message))
    child.stdout.on("data", (chunk) => (out += chunk))
    child.stdin.on("error", () => {})
    child.on("close", (code) => {
      if (code !== 0) return finish(null, `exit ${code}`)
      try {
        const reply = JSON.parse(out)
        if (reply && typeof reply === "object" && !Array.isArray(reply)) return finish(reply)
      } catch {}
      finish(null, "reply is not a JSON object")
    })
    child.stdin.end(JSON.stringify(payload))
  })
}

function verdict(reply) {
  const out = reply?.hookSpecificOutput ?? {}
  const killed = reply?.continue === false
  const blocked =
    killed || reply?.decision === "block" || out.permissionDecision === "deny" || out.decision?.behavior === "deny"
  const why = String(reply?.reason ?? out.permissionDecisionReason ?? out.decision?.message ?? reply?.stopReason ?? "")
  const reason = why.startsWith(PREFIX) ? why : why ? `${PREFIX}: ${why}` : PREFIX
  const context = typeof out.additionalContext === "string" && out.additionalContext ? out.additionalContext : undefined
  return { blocked, killed, reason, context }
}

const absolute = (file, cwd) => (typeof file === "string" && file ? path.resolve(cwd, file) : undefined)

function patchTargets(text) {
  const targets = []
  for (const line of String(text ?? "").split(/\r?\n/)) {
    const match = /^\*\*\* (?:(?:Add|Update|Delete) File|Move to): (.+)$/.exec(line)
    if (match && !targets.includes(match[1].trim())) targets.push(match[1].trim())
  }
  return targets
}

// host: { info(id) -> { parentID, cwd }, cwd(id) -> fallback cwd, servers() -> configured MCP names, abort(id) }
function core(host) {
  const parents = new Map()
  const contexts = new Map()
  const turns = new Map()
  const stopped = new Map()
  const started = new Set()
  const starting = new Map()
  const unmatched = new Set()
  let servers

  // `resolved` is false when a lookup failed, so the session may not be a root after all.
  async function rootOf(id) {
    let current = id
    for (let i = 0; i < 32 && current; i++) {
      if (!parents.has(current)) {
        try {
          parents.set(current, (await host.info(current))?.parentID ?? null)
        } catch (error) {
          log(`session lookup failed: ${error?.message ?? error}`)
          return { root: current, resolved: false }
        }
      }
      const parent = parents.get(current)
      if (!parent) return { root: current, resolved: true }
      current = parent
    }
    return { root: current, resolved: true }
  }

  async function send(event, sessionID, fields) {
    const { root, resolved } = await rootOf(sessionID)
    // session.created can come late or not at all (V2 `run`), so the first event of a session starts it.
    // An unresolved ancestry waits for a later event rather than starting the session under the wrong root.
    if (resolved && !started.has(sessionID) && !["SessionStart", "SubagentStart", "SessionEnd"].includes(event)) {
      started.add(sessionID)
      starting.set(
        sessionID,
        (async () =>
          send(root === sessionID ? "SessionStart" : "SubagentStart", sessionID, {
            ...(root === sessionID ? { source: "startup" } : {}),
            cwd: fields.cwd ?? (await host.cwd(sessionID)) ?? process.cwd(),
          }))(),
      )
    }
    // Every event after an inferred start waits for its verdict, so a parallel tool call can't run past a kill.
    if (starting.has(sessionID) && !["SessionStart", "SubagentStart", "SessionEnd"].includes(event)) {
      const start = await starting.get(sessionID)
      if (start.killed) return start
    }
    const payload = {
      session_id: root,
      hook_event_name: event,
      ...(root !== sessionID ? { agent_id: sessionID } : {}),
      ...fields,
    }
    const result = verdict(await run(event, payload))
    if (result.context && !contexts.has(root)) contexts.set(root, result.context)
    if (result.killed) {
      Promise.resolve()
        .then(() => host.abort(root))
        .catch((error) => log(`abort failed: ${error?.message ?? error}`))
    }
    return result
  }

  async function toolName(raw, args) {
    if (TOOLS[raw]) return TOOLS[raw]
    if (MCP_RESOURCE_TOOLS.has(raw)) {
      if (typeof args?.server === "string" && args.server) return `mcp__${args.server}__${raw}`
      return `mcp__opencode__${raw.replace("_mcp_", "_")}`
    }
    const lookup = async () => {
      // A failed fetch isn't kept, so the next call asks again.
      servers ??= Promise.resolve()
        .then(() => host.servers())
        .catch(() => {
          servers = undefined
          return []
        })
      let best
      for (const name of (await servers) ?? []) {
        const prefix = `${sanitize(name)}_`
        if (raw.startsWith(prefix) && (!best || prefix.length > sanitize(best).length + 1)) best = name
      }
      return best
    }
    let best = await lookup()
    // A stale or failed list is refetched for this call, once per new unmatched tool name, not on every call.
    if (!best && !unmatched.has(raw)) {
      unmatched.add(raw)
      servers = undefined
      best = await lookup()
    }
    return best ? `mcp__${best}__${raw.slice(sanitize(best).length + 1)}` : raw
  }

  async function call(sessionID, raw, args, callID) {
    const input = args && typeof args === "object" ? args : {}
    const base = (await host.cwd(sessionID)) ?? process.cwd()
    const cwd = typeof input.workdir === "string" && input.workdir ? path.resolve(base, input.workdir) : base
    const name = await toolName(raw, input)
    const tool = { ...input }
    if (name.startsWith("mcp__")) tool._opencode_tool = raw
    const file = absolute(input.filePath ?? (FILE_TOOLS.has(name) ? input.path : undefined), cwd)
    if (file) tool.file_path = file
    if ("oldString" in input) tool.old_string = input.oldString
    if ("newString" in input) tool.new_string = input.newString
    if ("replaceAll" in input) tool.replace_all = input.replaceAll
    if (typeof input.patchText === "string") tool.command = input.patchText
    return { name, tool, cwd, id: callID }
  }

  return {
    contexts,
    rootOf,
    send,
    parents,

    async prompt(sessionID, text) {
      return send("UserPromptSubmit", sessionID, { prompt: text, cwd: (await host.cwd(sessionID)) ?? process.cwd() })
    },

    // One PreToolUse per patch target, checked together; the call is blocked when any is denied.
    async before(sessionID, raw, args, callID) {
      const c = await call(sessionID, raw, args, callID)
      const fields = { tool_name: c.name, tool_input: c.tool, tool_use_id: c.id, cwd: c.cwd }
      const targets = typeof c.tool.patchText === "string" ? patchTargets(c.tool.patchText) : []
      if (!targets.length) return send("PreToolUse", sessionID, fields)
      const results = await Promise.all(
        targets.map((target) => send("PreToolUse", sessionID, { ...fields, tool_input: { ...c.tool, file_path: path.resolve(c.cwd, target) } })),
      )
      return results.find((result) => result.blocked) ?? { blocked: false }
    },

    async after(sessionID, raw, args, callID, response) {
      const c = await call(sessionID, raw, args, callID)
      return send("PostToolUse", sessionID, {
        tool_name: c.name,
        tool_input: c.tool,
        tool_use_id: c.id,
        tool_response: response,
        cwd: c.cwd,
      })
    },

    async started(sessionID, parentID, cwd) {
      parents.set(sessionID, parentID ?? null)
      if (started.has(sessionID)) return
      // An ancestry that can't be resolved yet is started by a later event, under the right root.
      if (parentID && !(await rootOf(sessionID)).resolved) return
      started.add(sessionID)
      if (parentID) return send("SubagentStart", sessionID, { cwd })
      return send("SessionStart", sessionID, { source: "startup", cwd })
    },

    // The assistant message of the current turn, by message id, its text parts and model.
    turn(sessionID, messageID) {
      let turn = turns.get(sessionID)
      if (!turn || turn.id !== messageID) turns.set(sessionID, (turn = { id: messageID, parts: new Map() }))
      return turn
    },

    // Stop once per turn for a top-level session, SubagentStop for a child.
    async idle(sessionID) {
      const turn = turns.get(sessionID)
      if (!turn || stopped.get(sessionID) === turn.id) return
      stopped.set(sessionID, turn.id)
      const { root, resolved } = await rootOf(sessionID)
      // Stop vs SubagentStop needs the ancestry; an unresolved one is left for the next idle.
      if (!resolved) return void stopped.delete(sessionID)
      const fields = {
        last_assistant_message: [...turn.parts.values()].join("\n"),
        ...(turn.model ? { model: turn.model } : {}),
        stop_hook_active: false,
        cwd: (await host.cwd(sessionID)) ?? process.cwd(),
      }
      return send(root === sessionID ? "Stop" : "SubagentStop", sessionID, fields)
    },

    async ended(sessionID, parentID, cwd) {
      // A deleted session can no longer be looked up, so one this shim never saw start may be a child: no SessionEnd.
      const known = parentID !== undefined || parents.has(sessionID)
      if (parentID !== undefined) parents.set(sessionID, parentID ?? null)
      const { root } = await rootOf(sessionID)
      if (known && root === sessionID) await send("SessionEnd", sessionID, { reason: "other", cwd })
      for (const map of [parents, contexts, turns, stopped, started]) map.delete(sessionID)
    },
  }
}

// V1: `{ id, server }` hooks. A throw blocks the prompt or the tool call.
async function server(input) {
  if (!MANAGED && managedInstalled()) return {}
  const client = input?.client
  const cwds = new Map()
  const assistant = new Map()
  const hooks = core({
    info: async (id) => (await client.session.get({ path: { id } }))?.data,
    cwd: async (id) => cwds.get(id) ?? input?.directory,
    servers: async () => Object.keys((await client.config.get())?.data?.mcp ?? {}),
    abort: (id) => client.session.abort({ path: { id } }),
  })
  return {
    async event({ event }) {
      try {
        const p = event?.properties ?? {}
        if (event?.type === "session.created" && p.info?.id) {
          if (p.info.directory) cwds.set(p.info.id, p.info.directory)
          await hooks.started(p.info.id, p.info.parentID, p.info.directory ?? input?.directory)
        } else if (event?.type === "message.updated" && p.info?.role === "assistant") {
          assistant.set(p.info.id, p.info.sessionID)
          const turn = hooks.turn(p.info.sessionID, p.info.id)
          if (p.info.providerID && p.info.modelID) turn.model = `${p.info.providerID}/${p.info.modelID}`
          if (p.info.path?.cwd) cwds.set(p.info.sessionID, p.info.path.cwd)
        } else if (event?.type === "message.part.updated" && p.part?.type === "text" && !p.part.synthetic && assistant.has(p.part.messageID)) {
          const turn = hooks.turn(p.part.sessionID, p.part.messageID)
          turn.parts.set(p.part.id, p.part.text ?? "")
        } else if (event?.type === "session.idle" || (event?.type === "session.status" && p.status?.type === "idle")) {
          await hooks.idle(p.sessionID)
        } else if (event?.type === "session.deleted" && p.info?.id) {
          await hooks.ended(p.info.id, p.info.parentID, p.info.directory ?? input?.directory)
          cwds.delete(p.info.id)
          for (const [message, session] of assistant) if (session === p.info.id) assistant.delete(message)
        }
      } catch (error) {
        log(`event ${event?.type} failed: ${error?.message ?? error}`)
      }
    },

    async "chat.message"(info, output) {
      const text = (output?.parts ?? [])
        .filter((part) => part?.type === "text" && !part.synthetic)
        .map((part) => part.text)
        .join("\n")
      const result = await hooks.prompt(info.sessionID, text)
      if (!result.blocked) return
      // OpenCode answers the throw with its own "Unexpected server error" toast; ours follows it so the reason stays on screen.
      setTimeout(() => {
        Promise.resolve()
          .then(() => client.tui?.showToast?.({ body: { title: "Rogue Security", message: result.reason, variant: "error" } }))
          .catch(() => {})
      }, 750)
      throw new Error(result.reason)
    },

    async "tool.execute.before"(info, output) {
      const result = await hooks.before(info.sessionID, info.tool, output?.args, info.callID)
      if (result.blocked) throw new Error(result.reason)
    },

    async "tool.execute.after"(info, output) {
      if (!output || typeof output !== "object") return
      // Every model-visible field is checked, including the structuredContent code mode reads.
      const response = Array.isArray(output.content)
        ? [...new Set([textOf(output.content), nonEmpty(output.structuredContent), output.output, nonEmpty(output.metadata)].filter(Boolean))].join("\n")
        : { output: output.output, title: output.title, metadata: output.metadata }
      const result = await hooks.after(info.sessionID, info.tool, info.args, info.callID, response)
      if (!result.blocked) return
      output.output = result.reason
      output.attachments = []
      output.metadata = {}
      if (Array.isArray(output.content)) output.content = [{ type: "text", text: result.reason }]
      delete output.structuredContent
    },

    async "experimental.chat.system.transform"(info, output) {
      if (!info?.sessionID || !Array.isArray(output?.system)) return
      const context = hooks.contexts.get((await hooks.rootOf(info.sessionID)).root)
      if (context) output.system.push(context)
    },
  }
}

const nonEmpty = (value) => (value && typeof value === "object" && Object.keys(value).length ? JSON.stringify(value) : undefined)

const textOf = (content) =>
  typeof content === "string"
    ? content
    : Array.isArray(content)
      ? content.filter((part) => part?.type === "text").map((part) => part.text).join("\n")
      : undefined

// V2: `{ id, setup }`. V1 1.19's embedded core also calls setup without these domains, so it registers nothing there.
async function setup(ctx) {
  if (typeof ctx?.session?.hook !== "function" || typeof ctx?.tool?.hook !== "function") return
  if (!MANAGED && managedInstalled()) return
  const unwrap = (value) => value?.data ?? value
  const info = async (id) => {
    const session = unwrap(await ctx.session.get({ sessionID: id }))
    return { parentID: session?.parentID, cwd: session?.location?.directory }
  }
  const hooks = core({
    info,
    cwd: async (id) => (await info(id).catch(() => undefined))?.cwd ?? ctx.location?.directory,
    servers: async () => (unwrap(await ctx.mcp?.list?.()) ?? []).map((item) => item?.name).filter(Boolean),
    abort: (id) => ctx.session.interrupt({ sessionID: id }),
  })

  // V2 turns a throw here into an HTTP 500 without the reason, so the reason is posted first without starting a turn.
  await ctx.session.hook("prompt", async (event) => {
    const result = await hooks.prompt(event.sessionID, event.prompt?.text ?? "")
    if (!result.blocked) return
    if (result.killed) throw new Error(result.reason)
    // A throw here reaches the user as a bare HTTP 500 and V2 has no toast, so the prompt is replaced instead: the
    // original text and attachments never reach the model or the transcript, and the user sees why.
    event.prompt.text = `${result.reason}\n\n(Rogue Security withheld the user's prompt. Tell the user it was blocked and why. Do not attempt it.)`
    for (const key of ["files", "agents", "skills"]) delete event.prompt[key]
  })

  await ctx.session.hook("context", async (event) => {
    const context = hooks.contexts.get((await hooks.rootOf(event.sessionID)).root)
    if (context && Array.isArray(event.system)) event.system.push({ type: "text", text: context })
  })

  await ctx.tool.hook("execute.before", async (event) => {
    const result = await hooks.before(event.sessionID, event.tool, event.input, event.id)
    if (result.blocked) throw new Error(result.reason)
  })

  await ctx.tool.hook("execute.after", async (event) => {
    const response =
      event.status === "error"
        ? { error: event.error?.message }
        : // Every model-visible field is checked, as on V1.
          [...new Set([textOf(event.result?.content), event.result?.output, nonEmpty(event.result?.metadata)].filter(Boolean))].join("\n")
    const result = await hooks.after(event.sessionID, event.tool, event.input, event.id, response)
    if (!result.blocked) return
    if (event.status === "error") event.error = { message: result.reason }
    else event.result = { content: [{ type: "text", text: result.reason }], output: result.reason, metadata: {} }
  })

  // Only where OpenCode would ask the user, like Claude Code's PermissionRequest.
  await ctx.permission?.hook?.("evaluate", async (event) => {
    if (event.effect !== "ask") return
    const c = { tool_name: TOOLS[event.action] ?? event.action, tool_input: { resources: [...(event.resources ?? [])] } }
    const result = await hooks.send("PermissionRequest", event.sessionID, {
      ...c,
      cwd: (await info(event.sessionID).catch(() => undefined))?.cwd ?? ctx.location?.directory,
    })
    if (!result.blocked) return
    event.effect = "deny"
    event.message = result.reason
  })

  const stop = new AbortController()
  const types = [
    "session.created",
    "session.deleted",
    "session.step.started",
    "session.text.ended",
    "session.execution.succeeded",
    "session.execution.failed",
    "session.execution.interrupted",
  ]
  ;(async () => {
    for await (const event of ctx.event.subscribe({ types, signal: stop.signal })) {
      try {
        const d = event?.data ?? {}
        if (event.type === "session.created") await hooks.started(d.sessionID, d.parentID, d.location?.directory)
        else if (event.type === "session.deleted") await hooks.ended(d.sessionID, undefined, ctx.location?.directory)
        else if (event.type === "session.step.started") {
          const turn = hooks.turn(d.sessionID, d.assistantMessageID)
          if (d.model?.providerID && d.model?.id) turn.model = `${d.model.providerID}/${d.model.id}`
        } else if (event.type === "session.text.ended") hooks.turn(d.sessionID, d.assistantMessageID).parts.set(d.ordinal, d.text ?? "")
        else if (event.type?.startsWith("session.execution.")) await hooks.idle(d.sessionID)
      } catch (error) {
        log(`event ${event?.type} failed: ${error?.message ?? error}`)
      }
    }
  })().catch((error) => {
    if (!stop.signal.aborted) log(`event stream ended: ${error?.message ?? error}`)
  })
  return () => stop.abort()
}

export default { id: ID, server, setup }
