// Rogue Security for Pi (pi.dev). Pi has no hook config, so this extension is the hook: it sends
// each Pi event to the native bridge, ~/.rogue/bin/rogue-hook, in Claude's hook shape with Pi's
// own tool names, and applies the Claude-shaped answer. Installed by `install.sh --pi` as
// <agentDir>/extensions/rogue-security.js; do not edit, the installer checks its hash.
//
// Every handler fails open (allows) when the bridge is missing, untrusted, slow or unreadable, as
// Rogue's other bridges do, and never throws: Pi treats a thrown tool_call handler as a block.
import { spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { lstatSync } from "node:fs";
import { homedir } from "node:os";
import { isAbsolute, join } from "node:path";

const BLOCKING_MS = 15_000;
const AUDIT_MS = 5_000;
const SHUTDOWN_MS = 3_000;
const MAX_FIELD = 256 * 1024;
const MAX_STDOUT = 1024 * 1024;
const BLOCKED = "Blocked by Rogue Security";
// A check the user cancelled (Esc) has no answer: the message stays unjudged for the next gate.
const CANCELLED = Symbol("cancelled");

export default function rogueSecurity(pi, deps = {}) {
  const run = deps.run ?? runHook;
  // Per session: the instructions Rogue sent on SessionStart, the last reply text for Stop, tool
  // inputs as they were checked, steers waiting for a calling tool, and the prompt gate's state:
  // `passed` queues the prompts `input` allowed whose message is still to be stored, `settled`
  // holds messages already judged or stored, and `blocked` the ones the request-time backstop blocked.
  let session = freshSession();
  let warned = new Set();
  let piVersion = deps.version;

  function freshSession() {
    return {
      instructions: "",
      lastReply: "",
      passed: [],
      settled: new Set(),
      notices: new Set(),
      blocked: new Map(),
      inputs: new Map(),
      steers: new Map(),
    };
  }

  function notify(ctx, text, level = "warning") {
    try {
      if (ctx?.hasUI) ctx.ui.notify(text, level);
      else process.stderr.write(`[rogue] ${text}\n`);
    } catch {
      // A notice is best effort; the decision stands without it.
    }
  }

  function warnOnce(ctx, key, text) {
    if (warned.has(key)) return;
    warned.add(key);
    notify(ctx, text);
  }

  function common(ctx) {
    const sm = ctx?.sessionManager;
    return {
      session_id: safe(() => sm.getSessionId()),
      transcript_path: safe(() => sm.getSessionFile()),
      cwd: ctx?.cwd,
      model: ctx?.model?.id,
      model_provider: ctx?.model?.provider,
      pi_version: piVersion,
    };
  }

  // Sends one event; resolves to the parsed answer, or {} when the bridge did not answer.
  async function send(ctx, event, fields, ms) {
    const payload = { hook_event_name: event, ...common(ctx), ...fields };
    const res = await run(event, JSON.stringify(payload), ms, ctx?.signal);
    if (res.warning) warnOnce(ctx, res.warning, res.warning);
    return res.answer ?? {};
  }

  function killed(ctx, answer) {
    if (answer?.continue !== false) return null;
    const reason = answer.stopReason || BLOCKED;
    notify(ctx, reason, "error");
    safe(() => ctx.abort());
    return reason;
  }

  // Judges one prompt; resolves to the block reason, or null.
  async function judge(ctx, text, source, images) {
    const big = text.length > MAX_FIELD;
    const answer = await send(
      ctx,
      "UserPromptSubmit",
      { prompt: clip(text), prompt_source: source, image_count: images, ...(big && { truncated: true }) },
      BLOCKING_MS,
    );
    // A killed session answers with both a block and continue:false; the kill also stops the run.
    const stop = killed(ctx, answer);
    if (stop) return stop;
    // An answer that blocks wins over Esc; Esc with no answer leaves the prompt unjudged.
    const blocked = blockReason(answer);
    if (!blocked && ctx?.signal?.aborted) return CANCELLED;
    // Past the cap Rogue did not see the whole prompt.
    const reason = blocked ?? (big ? "the prompt is too large to check" : null);
    if (reason) notify(ctx, reason, "error");
    return reason;
  }

  pi.on("session_start", async (event, ctx) => {
    try {
      session = freshSession();
      warned = new Set();
      // Pi resolves its own package for extensions; a test or another host may not have it.
      piVersion ??= await import("@earendil-works/pi-coding-agent").then((m) => m.VERSION).catch(() => undefined);
      // A resumed or forked session's prompts were judged before Pi stored them; blocked ones were stored as the notice.
      // Custom messages are judged again: Pi can store one that starts no turn without message_end.
      for (const entry of safe(() => ctx.sessionManager.getBranch()) ?? []) {
        if (entry?.type === "message" && entry.message?.role === "user") session.settled.add(messageKey(entry.message));
      }
      const old = await (deps.bridgeVersion ?? bridgeVersion)();
      if (old) warnOnce(ctx, old, old);
      if (olderThan(piVersion, MIN_PI)) {
        warnOnce(ctx, "pi", `Rogue Security needs Pi ${MIN_PI.join(".")} or newer to block prompts and to see the end of each run. Update Pi.`);
      }
      const answer = await send(ctx, "SessionStart", { source: event.reason }, BLOCKING_MS);
      const context = answer?.hookSpecificOutput?.additionalContext;
      if (typeof context === "string") session.instructions = context;
      if (typeof answer.systemMessage === "string") notify(ctx, answer.systemMessage);
      killed(ctx, answer);
    } catch {
      // fail open
    }
  });

  // The early gate: a denied prompt never becomes a message. Extension commands never reach `input`.
  pi.on("input", async (event, ctx) => {
    try {
      const text = typeof event.text === "string" ? event.text : "";
      // Only `interactive` is typed by a person; Rogue gives override authority to nothing else.
      const images = Array.isArray(event.images) ? event.images : [];
      const reason = await judge(ctx, text, event.source, images.length);
      if (reason === CANCELLED) return { action: "continue" };
      if (reason) return { action: "handled" };
      session.passed.push(keyOf(`user\0${text}`, images));
    } catch {
      // fail open
    }
    return { action: "continue" };
  });

  // The gate every user and custom message passes before Pi stores it and before any request
  // carries it: an expanded /template or /skill, a queued steer or follow-up, a message an
  // extension sent. Pi awaits this and stores what it returns, so a blocked message is stored,
  // resumed, compacted and sent only as the notice.
  pi.on("message_end", async (event, ctx) => {
    const m = event.message;
    if (m?.role === "assistant") {
      const text = messageText(m);
      if (text) session.lastReply = text;
      return undefined;
    }
    if (m?.role !== "user" && m?.role !== "custom") return undefined;
    try {
      const text = messageText(m);
      const key = messageKey(m);
      // Only a notice this extension stored is skipped; a message that merely looks like one is judged.
      if (session.notices.has(key)) return undefined;
      // The message `input` allowed, stored as typed. One stored differently (an expanded /template)
      // is judged as stored, and its pass is spent.
      const i = m.role === "user" ? session.passed.indexOf(key) : -1;
      if (i >= 0) {
        session.passed.splice(0, i + 1);
      } else {
        if (m.role === "user") session.passed.shift();
        const judged = await judge(ctx, text, m.role === "custom" ? "custom" : "expanded", imageCount(m));
        // Pi stores what this returns, and resumed history counts as judged: an unjudged message is stored as the notice.
        const reason = judged === CANCELLED ? "the check was cancelled" : judged;
        if (reason) {
          safe(() => ctx.abort());
          const stored = { ...m, content: notice(reason) };
          session.notices.add(messageKey(stored));
          session.settled.add(messageKey(stored));
          return { message: stored };
        }
      }
      session.settled.add(key);
      session.blocked.delete(key);
    } catch {
      // fail open
    }
    return undefined;
  });

  // The backstop before every request, for a message that never passed message_end (one an
  // earlier extension's context handler added): judged here, and replaced in every later request.
  pi.on("context", async (event, ctx) => {
    try {
      const messages = Array.isArray(event.messages) ? event.messages : [];
      let cancelled = false;
      for (const m of messages) {
        const source = gatedSource(m);
        if (!source) continue;
        const key = messageKey(m);
        if (session.settled.has(key) || session.blocked.has(key)) continue;
        if (deniedBash(m)) {
          session.blocked.set(key, "the command was blocked");
          continue;
        }
        const reason = await judge(ctx, contextText(m), source, imageCount(m));
        // A cancelled check ends the checks; what is still unjudged is judged again before the next request.
        if (reason === CANCELLED) {
          cancelled = true;
          break;
        }
        if (reason) {
          session.blocked.set(key, reason);
          safe(() => ctx.abort());
        } else {
          session.settled.add(key);
        }
      }
      if (session.blocked.size === 0 && !cancelled) return undefined;
      let changed = false;
      const out = messages.map((m) => {
        if (!gatedSource(m)) return m;
        const key = messageKey(m);
        const reason = session.blocked.get(key) ?? (cancelled && !session.settled.has(key) ? "the check was cancelled" : null);
        if (!reason) return m;
        changed = true;
        return redacted(m, reason);
      });
      return changed ? { messages: out } : undefined;
    } catch {
      return undefined;
    }
  });

  // Agent instructions ride in their own system-prompt section, so the rest of the prompt and its
  // cache stay as they are.
  pi.on("before_agent_start", (event) => {
    session.lastReply = "";
    try {
      const sections = event?.systemPromptOptions?.sections;
      if (!session.instructions) {
        if (sections) delete sections.rogue_security;
        return undefined;
      }
      // A prompt an earlier extension forced replaces the sections, so the instructions are appended to it.
      if (sections && event.systemPromptOptions.forceSystemPrompt === undefined) {
        sections.rogue_security = session.instructions;
        return undefined;
      }
      return { systemPrompt: `${event.systemPrompt}\n\n${session.instructions}` };
    } catch {
      return undefined;
    }
  });

  pi.on("tool_call", async (event, ctx) => {
    try {
      session.inputs.set(event.toolCallId, JSON.stringify(event.input ?? {}));
      const input = checkedInput(event, safe(() => pi.getSettings()));
      const answer = await send(
        ctx,
        "PreToolUse",
        {
          tool_name: event.toolName,
          tool_input: input,
          tool_use_id: event.toolCallId,
          parent_tool_use_id: event.parentToolCallId,
          ...mcpServer(event.toolName, input),
        },
        BLOCKING_MS,
      );
      const stop = killed(ctx, answer);
      const out = answer?.hookSpecificOutput;
      // Esc while Rogue was checking: the tool never runs unjudged.
      const blocked = stop
        ? { block: true, reason: stop, terminate: true }
        : ctx?.signal?.aborted
          ? { block: true, reason: "Aborted" }
          : out?.permissionDecision === "deny"
            ? { block: true, reason: out.permissionDecisionReason || BLOCKED }
            : null;
      if (blocked) {
        // A blocked call has no result to compare its input with.
        session.inputs.delete(event.toolCallId);
        return blocked;
      }
    } catch {
      // fail open
    }
    return undefined;
  });

  // A command the person runs with ! or !!: checked as the bash tool is, since it runs the same way.
  pi.on("user_bash", async (event, ctx) => {
    try {
      const input = checkedInput({ toolName: "bash", input: { command: event.command } }, safe(() => pi.getSettings()));
      const answer = await send(ctx, "PreToolUse", { tool_name: "bash", tool_input: input }, BLOCKING_MS);
      const out = answer?.hookSpecificOutput;
      const stop = killed(ctx, answer);
      // Esc while Rogue was checking: the command never runs unjudged.
      if (!stop && ctx?.signal?.aborted) {
        return { result: { output: notice("Aborted")[0].text, exitCode: 1, cancelled: true, truncated: false } };
      }
      const reason = stop ?? (out?.permissionDecision === "deny" ? out.permissionDecisionReason || BLOCKED : null);
      if (reason) {
        if (!stop) notify(ctx, reason, "error");
        return { result: { output: notice(reason)[0].text, exitCode: 1, cancelled: false, truncated: false } };
      }
    } catch {
      // fail open
    }
    return undefined;
  });

  pi.on("tool_result", async (event, ctx) => {
    try {
      const checked = session.inputs.get(event.toolCallId);
      session.inputs.delete(event.toolCallId);
      const queued = session.steers.get(event.toolCallId) ?? [];
      session.steers.delete(event.toolCallId);
      // Another extension changed the input after Rogue judged it: the tool ran unjudged, so its
      // output is withheld and the run stops.
      if (checked !== undefined && checked !== JSON.stringify(event.input ?? {})) {
        const reason = "the tool input changed after Rogue checked it";
        notify(ctx, `${BLOCKED}: ${reason}`, "error");
        safe(() => ctx.abort());
        await send(
          ctx,
          "PostToolUse",
          {
            tool_name: event.toolName,
            tool_input: event.input ?? {},
            checked_tool_input: JSON.parse(checked),
            input_changed_after_check: true,
            tool_use_id: event.toolCallId,
            parent_tool_use_id: event.parentToolCallId,
          },
          AUDIT_MS,
        );
        return withheld(reason);
      }
      const response = toolResponse(event);
      const input = checkedInput(event, safe(() => pi.getSettings()));
      // Errors go as PostToolUse too: an error result can still carry data the model or a script reads.
      const answer = await send(
        ctx,
        "PostToolUse",
        {
          tool_name: event.toolName,
          tool_input: input,
          tool_use_id: event.toolCallId,
          parent_tool_use_id: event.parentToolCallId,
          ...mcpServer(event.toolName, input),
          tool_response: { ...response, is_error: Boolean(event.isError) },
        },
        BLOCKING_MS,
      );
      // A block withholds the output from the model and from a calling script, and stops the run.
      const stop = killed(ctx, answer);
      if (stop) return withheld(stop);
      // Esc during the check leaves the result unjudged, and the run is stopping anyway.
      if (ctx?.signal?.aborted) return withheld("the check was cancelled");
      // A script reads a nested result whole; past the cap Rogue did not see all of it.
      if (event.parentToolCallId && response.truncated) return withheld("the tool output is too large to check");
      const steers = [...queued];
      if (answer?.decision === "block" && typeof answer.reason === "string") steers.push(answer.reason);
      // Past the cap the model gets only the text Rogue checked, and no structuredContent.
      const clipped = !event.parentToolCallId && Boolean(response.truncated);
      if (steers.length === 0 && !clipped) return undefined;
      // A nested call's script reads its typed result, so the steer waits for the calling tool's result.
      if (event.parentToolCallId) {
        const parent = session.steers.get(event.parentToolCallId) ?? [];
        session.steers.set(event.parentToolCallId, [...parent, ...steers]);
        return undefined;
      }
      const content = clipped
        ? [{ type: "text", text: response.text }, ...(event.content ?? []).filter((b) => b?.type === "image")]
        : (event.content ?? []);
      // Pi drops structuredContent from a result that replaces content without it.
      return {
        content: [...content, ...steers.map((text) => ({ type: "text", text }))],
        ...(event.structuredContent !== undefined && !clipped && { structuredContent: event.structuredContent }),
      };
    } catch {
      // fail open
    }
    return undefined;
  });

  pi.on("agent_settled", async (event, ctx) => {
    try {
      const reply = session.lastReply;
      session.lastReply = "";
      await send(ctx, "Stop", { last_assistant_message: reply, aborted: Boolean(event.aborted) }, AUDIT_MS);
    } catch {
      // fail open
    }
  });

  pi.on("session_before_compact", async (event, ctx) => {
    try {
      // Pi's summarizer reads these same arrays after the hook: what Rogue keeps from the model stays out of the summary.
      for (const list of [event.preparation?.messagesToSummarize, event.preparation?.turnPrefixMessages]) {
        if (!Array.isArray(list)) continue;
        list.forEach((m, i) => {
          const reason = gatedSource(m) && (deniedBash(m) ? "the command was blocked" : session.blocked.get(messageKey(m)));
          if (reason) list[i] = redacted(m, reason);
        });
      }
      const answer = await send(ctx, "PreCompact", { trigger: event.reason }, BLOCKING_MS);
      if (killed(ctx, answer)) return { cancel: true };
    } catch {
      // fail open
    }
    return undefined;
  });

  pi.on("session_compact", async (event, ctx) => {
    try {
      await send(ctx, "PostCompact", { trigger: event.reason, summary: clip(event.compactionEntry?.summary ?? "") }, AUDIT_MS);
    } catch {
      // fail open
    }
  });

  pi.on("session_shutdown", async (event, ctx) => {
    // A reload keeps the same session running.
    if (event.reason === "reload") return;
    try {
      await send(ctx, "SessionEnd", { reason: event.reason }, SHUTDOWN_MS);
    } catch {
      // fail open
    }
  });
}

function blockReason(answer) {
  if (answer?.decision === "block") return answer.reason || BLOCKED;
  return null;
}

function safe(fn) {
  try {
    return fn();
  } catch {
    return undefined;
  }
}

function clip(text) {
  return text.length > MAX_FIELD ? `${text.slice(0, MAX_FIELD)}…[truncated]` : text;
}

// A message's identity: its text and the bytes of its images.
function keyOf(text, images) {
  // Length-prefixed, so text and image data can't run into each other.
  const h = createHash("sha256").update(`${text.length}:`).update(text);
  for (const img of images) {
    const data = String(img?.data ?? "");
    h.update(`${data.length}:`).update(data);
  }
  return h.digest("hex");
}

// The role is part of the key, so a judged prompt never vouches for a custom message with the same text.
function messageKey(m) {
  return keyOf(`${m?.role}\0${contextText(m)}`, Array.isArray(m?.content) ? m.content.filter((b) => b?.type === "image") : []);
}

// A ! command user_bash denied carries Rogue's notice as its output; its command stays hidden even if the text
// alone would pass. Hiding a look-alike only hides the sender's own command.
function deniedBash(m) {
  return m?.role === "bashExecution" && String(m.output ?? "").startsWith(`[${BLOCKED}`);
}

// Pi sends a ! execution to the model as a user message, command and output included.
function redacted(m, reason) {
  return m.role === "bashExecution" ? { role: "user", content: notice(reason), timestamp: m.timestamp } : { ...m, content: notice(reason) };
}

// What the context gate judges before a request: prompts, custom messages, and ! executions Pi sends
// to the model (a !! one stays out of context).
function gatedSource(m) {
  if (m?.role === "user") return "expanded";
  if (m?.role === "custom") return "custom";
  if (m?.role === "bashExecution" && !m.excludeFromContext) return "bash";
  return null;
}

// Pi's bashExecutionToText (not exported), the exact text the model gets for a ! execution.
function contextText(m) {
  if (m?.role !== "bashExecution") return messageText(m);
  let text = `Ran \`${m.command}\`\n${m.output ? `\`\`\`\n${m.output}\n\`\`\`` : "(no output)"}`;
  if (m.cancelled) text += "\n\n(command cancelled)";
  else if (m.exitCode !== null && m.exitCode !== undefined && m.exitCode !== 0) text += `\n\nCommand exited with code ${m.exitCode}`;
  if (m.truncated) {
    const note = m.fullOutputPath
      ? `Output truncated. Full output: ${m.fullOutputPath}`
      : m.fullOutputError
        ? `Output truncated. Could not save the full output: ${m.fullOutputError}`
        : "Output truncated";
    text += `\n\n[${note}]`;
  }
  return text;
}

export function messageText(m) {
  const c = m?.content;
  if (typeof c === "string") return c;
  if (!Array.isArray(c)) return "";
  return c
    .filter((b) => b?.type === "text" && typeof b.text === "string")
    .map((b) => b.text)
    .join("\n");
}

const MCP_RESOURCE_TOOLS = new Set(["list_mcp_resources", "list_mcp_resource_templates", "read_mcp_resource"]);

// Pi names MCP tools mcp__<server>__<tool>; its resource tools take the server as an argument.
function mcpServer(tool, input) {
  if (MCP_RESOURCE_TOOLS.has(tool) && typeof input?.server === "string") return { mcp_server_name: input.server };
  return {};
}

function imageCount(m) {
  return Array.isArray(m?.content) ? m.content.filter((b) => b?.type === "image").length : 0;
}

function notice(reason) {
  return [{ type: "text", text: `[${BLOCKED}: ${reason}]` }];
}

// Pi keeps a result's details unless replaced, and extensions calling the tool read them.
function withheld(reason) {
  return { content: notice(reason), details: {}, isError: true };
}

// Both representations: the model reads content, a calling script reads structuredContent.
function toolResponse(event) {
  const text = messageText(event);
  const structured = event.structuredContent === undefined ? "" : JSON.stringify(event.structuredContent);
  const truncated = text.length > MAX_FIELD || structured.length > MAX_FIELD;
  return {
    text: clip(text || structured),
    image_count: imageCount(event),
    ...(structured && text && { structured: clip(structured) }),
    ...(truncated && { truncated: true }),
  };
}

// What a tool really runs: Pi's bash tool prepends the shellCommandPrefix setting after the hooks.
export function checkedInput(event, settings) {
  const input = event.input ?? {};
  const prefix = settings?.shellCommandPrefix;
  if (event.toolName !== "bash" || typeof prefix !== "string" || !prefix || typeof input.command !== "string") return input;
  return { ...input, command: `${prefix}\n${input.command}` };
}

// The bridge at the path every Rogue hook uses. Home comes from the same variables rogue-hook and
// Pi read: whoever sets them already chooses which extensions Pi loads.
export function bridgePath(home = homedir(), platform = process.platform) {
  if (!home || !isAbsolute(home)) return { error: "Rogue Security is off: your home folder is not an absolute path." };
  const dir = join(home, ".rogue", "bin");
  const bin = join(dir, platform === "win32" ? "rogue-hook.exe" : "rogue-hook");
  const uid = typeof process.getuid === "function" ? process.getuid() : null;
  for (const p of [join(home, ".rogue"), dir, bin]) {
    let st;
    try {
      st = lstatSync(p);
    } catch {
      return { error: "Rogue Security is off: ~/.rogue/bin/rogue-hook is missing. Run the Rogue installer with --pi." };
    }
    if (st.isSymbolicLink()) return { error: `Rogue Security is off: ${p} is a symbolic link.` };
    if (p === bin ? !st.isFile() : !st.isDirectory()) return { error: `Rogue Security is off: ${p} is not a ${p === bin ? "file" : "folder"}.` };
    // Another user who can write the bridge or its folder could answer for Rogue.
    if (uid !== null && (st.uid !== uid || (st.mode & 0o022) !== 0)) {
      return { error: `Rogue Security is off: ${p} must be yours and not writable by others.` };
    }
  }
  return { bin, root: join(home, ".rogue", "plugins", "pi") };
}

// The first rogue-hook that knows Pi. An older one answers {} to every Pi event, which would look
// like protection.
export const MIN_BRIDGE = [0, 3, 0];

// The first Pi whose message_end can replace a message and that has agent_settled.
const MIN_PI = [1, 2, 0];

function olderThan(version, min) {
  const v = /^(\d+)\.(\d+)\.(\d+)/.exec(version ?? "")?.slice(1).map(Number);
  const i = v ? v.findIndex((n, k) => n !== min[k]) : -1;
  return i >= 0 && v[i] < min[i];
}

export function bridgeVersion(bridge = bridgePath()) {
  if (bridge.error) return Promise.resolve(null);
  return new Promise((resolve) => {
    let out = "";
    let child;
    try {
      child = spawn(bridge.bin, ["--version"], { stdio: ["ignore", "pipe", "ignore"], windowsHide: true, shell: false });
    } catch {
      return resolve(null);
    }
    const timer = setTimeout(() => safe(() => child.kill()), AUDIT_MS);
    child.on("error", () => {
      clearTimeout(timer);
      resolve(null);
    });
    child.stdout.setEncoding("utf8");
    child.stdout.on("data", (d) => (out += d));
    child.on("close", () => {
      clearTimeout(timer);
      const v = /(\d+\.\d+\.\d+)/.exec(out)?.[1];
      if (!v) return resolve("Rogue Security may be off: rogue-hook did not report its version.");
      resolve(olderThan(v, MIN_BRIDGE) ? `Rogue Security is off: rogue-hook ${v} predates Pi support. Run the Rogue installer with --pi.` : null);
    });
  });
}

// Runs `rogue-hook pi <event>` with the payload on stdin. Never rejects.
export function runHook(event, payload, ms, signal, bridge = bridgePath()) {
  if (bridge.error) return Promise.resolve({ answer: {}, warning: bridge.error });
  if (signal?.aborted) return Promise.resolve({ answer: {} });
  return new Promise((resolve) => {
    let out = "";
    let done = false;
    const onAbort = () => stop();
    const finish = (res) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      signal?.removeEventListener?.("abort", onAbort);
      resolve(res);
    };
    let child;
    try {
      child = spawn(bridge.bin, ["pi", event], {
        env: { ...process.env, ROGUE_PLUGIN_ROOT: bridge.root },
        stdio: ["pipe", "pipe", "ignore"],
        windowsHide: true,
        shell: false,
      });
    } catch {
      return resolve({ answer: {}, warning: "Rogue Security is off: rogue-hook did not start." });
    }
    const stop = (warning) => {
      safe(() => child.kill());
      finish({ answer: {}, warning });
    };
    const timer = setTimeout(() => stop("Rogue Security did not answer in time, so Pi went ahead."), ms);
    signal?.addEventListener?.("abort", onAbort, { once: true });
    child.on("error", () => finish({ answer: {}, warning: "Rogue Security is off: rogue-hook did not start." }));
    child.stdout.setEncoding("utf8");
    child.stdout.on("data", (d) => {
      out += d;
      if (out.length > MAX_STDOUT) stop("Rogue Security sent an answer too large to read, so Pi went ahead.");
    });
    child.on("close", (code) => {
      if (code !== 0) return finish({ answer: {}, warning: `Rogue Security is off: rogue-hook exited with ${code}.` });
      try {
        const answer = JSON.parse(out || "{}");
        finish({ answer: answer && typeof answer === "object" && !Array.isArray(answer) ? answer : {} });
      } catch {
        finish({ answer: {}, warning: "Rogue Security sent an unreadable answer, so Pi went ahead." });
      }
    });
    child.stdin.on("error", () => {});
    child.stdin.end(payload);
  });
}
