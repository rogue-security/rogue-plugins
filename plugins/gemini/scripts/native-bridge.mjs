// Rogue Security — hand-off from the Gemini script bridge to the native bridge (rogue-hook).
// Node twin of scripts/shared/native-bridge.sh; read that file for the contract.
//
//   nativeHandoff(EXT_ROOT, "gemini", ["gemini", EVENT], { settings, budgetMs, failOpen });
//
// The binary lives at one fixed path, ~/.rogue/bin/rogue-hook[.exe], and updates itself there.
// When it is installed, it does the caller's whole job: it reads this process's stdin, and when it
// exits 0 its stdout and stderr are relayed byte for byte. When the system refuses or kills it, or
// it crashes, the caller does the job instead. When it is not installed, and the plugin ships
// <root>/rogue-hook.json (the first download's version and sha256), native-bridge-install.mjs is
// started detached to download it, and the caller carries on.
//
// Managed hooks, a relative plugin root, a kill switch or a binary (or any directory above it)
// that another user could replace all mean: stay on the script. The last never starts the
// installer.
//   ROGUE_NATIVE_BRIDGE=0         every family stays on its script bridge
//   ROGUE_NATIVE_BRIDGE_GEMINI=0  Gemini does
//   ROGUE_NATIVE_BRIDGE_DIR       directory instead of ~/.rogue/bin (tests); a binary there does
//                                 not update itself

import fs from "node:fs";
import path from "node:path";
import { spawn, spawnSync } from "node:child_process";
import { HOME, IS_WIN, isProtected, nativePathIsProtected } from "./shared.mjs";

export function pinnedVersion(root) {
  try {
    const pin = fs.readFileSync(path.join(root, "rogue-hook.json"), "utf8");
    return pin.match(/^\s*"version"\s*:\s*"([0-9][0-9A-Za-z.-]*)"/m)?.[1] || "";
  } catch {
    return "";
  }
}

export function nativeDir(settings = {}) {
  return (
    settings.ROGUE_NATIVE_BRIDGE_DIR ||
    process.env.ROGUE_NATIVE_BRIDGE_DIR ||
    path.join(HOME, ".rogue", "bin")
  );
}

export const EXE = IS_WIN ? "rogue-hook.exe" : "rogue-hook";

export const ATTEMPT_STAMP = path.join(HOME, ".rogue", ".native-bridge-attempt");

// True while the last install attempt (the stamp holds its epoch second) is younger than
// ROGUE_NATIVE_BRIDGE_RETRY seconds (default 900; a numeric zero lets every attempt run).
export function attemptIsRecent() {
  const raw = process.env.ROGUE_NATIVE_BRIDGE_RETRY ?? "900";
  const retry = /^[0-9]{1,9}$/.test(raw) ? Number(raw) : 900;
  if (retry <= 0) return false;
  try {
    const last = fs.readFileSync(ATTEMPT_STAMP, "utf8").split("\n")[0].trim();
    const now = Math.floor(Date.now() / 1000);
    return /^[0-9]{1,18}$/.test(last) && Number(last) <= now && now - Number(last) < retry;
  } catch {
    return false; // no stamp yet
  }
}

function runnable(file) {
  try {
    if (!fs.statSync(file).isFile()) return false;
    if (!IS_WIN) fs.accessSync(file, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

function protectedBinary(file) {
  try {
    return isProtected(fs.statSync(file));
  } catch {
    return false;
  }
}

// Writes all of `buf` to a file descriptor, waiting out a full non-blocking pipe.
function writeAll(fd, buf) {
  let off = 0;
  while (off < buf.length) {
    try {
      off += fs.writeSync(fd, buf, off);
    } catch (e) {
      if (e.code !== "EAGAIN") return;
    }
  }
}

// Returns only when the script bridge should keep the job; otherwise exits with the binary's answer.
// `settings` is the merged env (process env plus the env file in use), so the kill switches work from
// an env file. `budgetMs` sits below the agent's hook timeout: a stuck binary is killed and the
// caller's `failOpen` answer is written instead.
export function nativeHandoff(root, family, args, { settings = {}, budgetMs = 18000, failOpen = "{}" } = {}) {
  const setting = (k) => settings[k] ?? process.env[k] ?? "";
  if (process.env.ROGUE_HOOK_SOURCE === "managed") return;
  if (setting("ROGUE_NATIVE_BRIDGE") === "0") return;
  if (setting(`ROGUE_NATIVE_BRIDGE_${family.toUpperCase()}`) === "0") return;
  // A relative root resolves against the agent's working directory - a repository could plant its
  // own pin and binary there.
  if (!root || !path.isAbsolute(root)) return;
  const bin = path.join(nativeDir(settings), EXE);
  // The binary gets the payload and the API key: it runs, or is installed, only where no other user
  // can replace it or any directory above it (on Windows: only under the per-user default root).
  if (!nativePathIsProtected(bin)) return;

  if (!runnable(bin)) {
    const installer = path.join(root, "scripts", "native-bridge-install.mjs");
    // Inside the retry interval the installer would stand down at once: do not start a Node for it.
    if (pinnedVersion(root) && fs.existsSync(installer) && !attemptIsRecent()) {
      try {
        spawn(process.execPath, [installer, root], {
          detached: true,
          stdio: "ignore",
          windowsHide: true,
        }).unref();
      } catch {
        /* the next event tries again */
      }
    }
    return;
  }
  if (!protectedBinary(bin)) return;

  // stdin is inherited, so the binary reads the agent's payload bytes untouched. The answer is
  // captured rather than inherited so a killed binary can be replaced by the fail-open answer.
  const r = spawnSync(bin, args, {
    env: { ...process.env, ROGUE_PLUGIN_ROOT: root },
    stdio: ["inherit", "pipe", "pipe"],
    timeout: budgetMs,
    killSignal: "SIGKILL",
    maxBuffer: 64 * 1024 * 1024,
    windowsHide: true,
  });
  // Never ran (vanished or not executable since the check): the script keeps the job.
  if (r.error && !r.pid) return;
  // Anything but a clean exit that the budget below did not cause (that sets r.error) leaves the job
  // to the script, as in native-bridge.sh: the system killed the binary at launch (anti-tamper or
  // macOS), or it crashed. rogue-hook exits 0 on purpose for every Gemini event.
  if (!r.error && r.status !== 0) return;
  if (r.error) {
    writeAll(1, Buffer.from(failOpen));
    process.exit(0);
  }
  writeAll(1, r.stdout);
  writeAll(2, r.stderr);
  process.exit(0);
}
