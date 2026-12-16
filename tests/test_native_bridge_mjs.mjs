// tests/test_native_bridge_mjs.mjs — the Gemini hand-off seam, Node twin of test_native_bridge_sh.sh:
// native-bridge-install.mjs downloads the native bridge for the first time through a mock
// /api/v1/hooks/download, verifies it against the pin and installs it at ~/.rogue/bin/rogue-hook;
// hook.mjs, heartbeat.mjs and ship-logs.mjs then hand their job
// to it. A stub script stands in for the binary so this needs no Rust build.
//   node --test tests/test_native_bridge_mjs.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { spawn } from "node:child_process";
import { fileURLToPath, pathToFileURL } from "node:url";

const REPO = path.join(path.dirname(fileURLToPath(import.meta.url)), "..");
// Real path: the scripts derive their root from import.meta.url, which resolves symlinks.
const WORK = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "rogue-nb-mjs-")));
const PLUGIN = path.join(WORK, "plugin");
const HOME = path.join(WORK, "home");
const EMPTY = path.join(WORK, "empty");
const BIN_DIR = path.join(HOME, ".rogue", "bin");
const BIN = path.join(BIN_DIR, "rogue-hook");
const PLATFORM =
  process.platform === "darwin"
    ? "darwin-universal"
    : process.arch === "arm64"
      ? "linux-arm64"
      : "linux-amd64";
fs.cpSync(path.join(REPO, "plugins", "gemini"), PLUGIN, { recursive: true });
fs.rmSync(path.join(PLUGIN, "rogue-hook.json"), { force: true });
fs.mkdirSync(HOME, { recursive: true });
fs.mkdirSync(EMPTY, { recursive: true });

// The mock: the download route answers a presigned URL to /blob, which serves the stub binary, and
// the release's signature when one is set.
let blob = Buffer.alloc(0);
let signature = "";
let notFound = "";
let requests = [];
const server = http.createServer((req, res) => {
  req.resume();
  if (req.method === "POST") return res.end("{}");
  requests.push(`${req.url} key=${req.headers["x-rogue-api-key"]}`);
  if (req.url.startsWith("/api/v1/hooks/download?") && notFound) {
    res.statusCode = 404;
    return res.end(JSON.stringify({ error: notFound }));
  }
  if (req.url.startsWith("/api/v1/hooks/download?")) {
    const url = `http://127.0.0.1:${server.address().port}/blob?X-Amz-Signature=abc&X-Amz-Expires=300`;
    return res.end(JSON.stringify(signature ? { url, signature } : { url }));
  }
  res.end(blob);
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const BASE = `http://127.0.0.1:${server.address().port}`;
fs.writeFileSync(
  path.join(HOME, ".rogue-env"),
  `export ROGUE_API_KEY=test-key\nexport ROGUE_BASE_URL=${BASE}\n`,
  { mode: 0o600 },
);

// Stub binary: answers --version, echoes its arguments, the plugin root and stdin as the answer, and
// exits with STUB_EXIT after writing "stub-stderr" when that is set. STUB_KILL kills it at launch,
// as anti-tamper does; STUB_SEGV crashes it after it read the input and wrote its answer.
function stub(version) {
  blob = Buffer.from(
    `#!/bin/sh\n[ "$1" = --version ] && { echo "rogue-hook ${version}"; exit 0; }\n` +
      `[ -n "$STUB_KILL" ] && kill -9 $$\n` +
      `[ -n "$STUB_SLEEP" ] && sleep "$STUB_SLEEP"\n` +
      `printf '{"native":"%s root=%s","stdin":%s}' "$*" "$ROGUE_PLUGIN_ROOT" "$(cat)"\n` +
      `[ -n "$STUB_SEGV" ] && kill -SEGV $$\n` +
      `[ -n "$STUB_EXIT" ] && { printf stub-stderr >&2; exit "$STUB_EXIT"; }\nexit 0\n`,
  );
}
const sha = (buf) => crypto.createHash("sha256").update(buf).digest("hex");
function pin(version, digest) {
  fs.writeFileSync(
    path.join(PLUGIN, "rogue-hook.json"),
    `{\n  "version": "${version}",\n  "sha256": {\n    "${PLATFORM}": "${digest}"\n  }\n}\n`,
  );
}
const EXE_NAME = process.platform === "win32" ? "rogue-hook.exe" : "rogue-hook";
const installed = () => fs.existsSync(BIN);
const staged = () => (fs.existsSync(path.join(HOME, ".rogue", "updates")) ? fs.readdirSync(path.join(HOME, ".rogue", "updates")) : []);
const binaryLog = () => {
  try {
    return fs.readFileSync(path.join(HOME, ".rogue", "hook-binary.log"), "utf8");
  } catch {
    return "";
  }
};

// Runs node <args> with a scrubbed env; async, so the in-process mock keeps answering.
function run(args, { env = {}, stdin = "", cwd = WORK } = {}) {
  return new Promise((resolve) => {
    const child = spawn(process.execPath, args, {
      cwd,
      env: { PATH: process.env.PATH, HOME, USERPROFILE: HOME, ...env },
    });
    let out = "";
    let err = "";
    child.stdout.on("data", (c) => (out += c));
    child.stderr.on("data", (c) => (err += c));
    child.on("close", (code) => resolve({ out, err, code }));
    child.stdin.end(stdin);
  });
}
const script = (name) => path.join(PLUGIN, "scripts", name);
async function install(env = {}) {
  requests = [];
  await run([script("native-bridge-install.mjs"), PLUGIN], {
    env: { ROGUE_NATIVE_BRIDGE_RETRY: "0", ...env },
  });
}
const hook = (event, payload, env = {}) =>
  run([script("hook.mjs"), event], {
    stdin: payload,
    env: { ROGUE_BASE_URL: "http://127.0.0.1:9", ...env },
  });
async function until(fn, ms = 10000) {
  for (const end = Date.now() + ms; Date.now() < end; ) {
    if (fn()) return true;
    await new Promise((r) => setTimeout(r, 100));
  }
  return fn();
}

test.after(() => {
  server.close();
  fs.rmSync(WORK, { recursive: true, force: true });
});

const posix = { skip: process.platform === "win32" && "the stub binary is a shell script" };

test("no pin: nothing installed, no download, the script keeps the event", posix, async () => {
  stub("0.1.0");
  await install();
  assert.deepEqual(requests, []);
  assert.equal((await hook("BeforeTool", "{}", { ROGUE_API_KEY: "", HOME: EMPTY })).out, "{}");
});

test("pin, binary missing: hook.mjs answers itself and starts the download", posix, async () => {
  pin("0.1.0", sha(blob));
  requests = [];
  const r = await hook("BeforeTool", "{}", { ROGUE_API_KEY: "", ROGUE_NATIVE_BRIDGE_RETRY: "0" });
  assert.equal(r.out, "{}");
  // The log line follows the rename, so wait for both.
  assert.ok(
    await until(() => installed() && binaryLog().includes("installed")),
    "the detached download installed it",
  );
  assert.match(binaryLog(), /rogue-hook 0\.1\.0: installed/);
  assert.match(requests[0], /^\/api\/v1\/hooks\/download\?version=0\.1\.0&os=/);
  assert.match(requests[0], /key=test-key$/);
  assert.match(requests[1], /^\/blob\?X-Amz-Signature=abc&X-Amz-Expires=300 /);
  assert.equal(fs.statSync(BIN).mode & 0o111, 0o111);
});

test("an installed binary gets the event with no pin", posix, async () => {
  fs.rmSync(path.join(PLUGIN, "rogue-hook.json"));
  try {
    assert.equal((await hook("BeforeTool", "{}")).out, `{"native":"gemini BeforeTool root=${PLUGIN}","stdin":{}}`);
  } finally {
    pin("0.1.0", sha(blob));
  }
});

test("binary present: every script hands its job, payload and plugin root to it", posix, async () => {
  const r = await hook("BeforeTool", '{"tool_name":"run_shell_command"}');
  assert.equal(
    r.out,
    `{"native":"gemini BeforeTool root=${PLUGIN}","stdin":{"tool_name":"run_shell_command"}}`,
  );
  assert.equal(r.code, 0);
  const hb = await run([script("heartbeat.mjs"), "AfterAgent"]);
  assert.equal(hb.out, `{"native":"heartbeat gemini AfterAgent root=${PLUGIN}","stdin":}`);
  const ship = await run([script("ship-logs.mjs"), PLUGIN, "gemini", "1.2.3", "gemini"]);
  assert.equal(ship.out, `{"native":"ship-logs gemini 1.2.3 root=${PLUGIN}","stdin":}`);
});

test("stdout and stderr are relayed as the binary wrote them", posix, async () => {
  const r = await hook("BeforeTool", "{}", { STUB_EXIT: "0" });
  assert.equal(r.out, `{"native":"gemini BeforeTool root=${PLUGIN}","stdin":{}}`);
  assert.equal(r.err, "stub-stderr");
  assert.equal(r.code, 0);
});

test("a binary that outlives the budget is killed and the fail-open answer written", posix, async () => {
  const code = `import { nativeHandoff } from ${JSON.stringify(script("native-bridge.mjs"))};
    nativeHandoff(${JSON.stringify(PLUGIN)}, "gemini", ["gemini", "BeforeTool"], { budgetMs: 300, failOpen: "{}" });
    process.stdout.write("script kept the job");`;
  const started = Date.now();
  const r = await run(["--input-type=module", "-e", code], { env: { STUB_SLEEP: "5" } });
  assert.equal(r.out, "{}");
  assert.equal(r.code, 0);
  assert.ok(Date.now() - started < 4000, "the budget bounds the wait");
});

test("a binary the system kills or refuses at launch, or that crashes, leaves the job to the script", posix, async () => {
  const code = `import { nativeHandoff } from ${JSON.stringify(script("native-bridge.mjs"))};
    nativeHandoff(${JSON.stringify(PLUGIN)}, "gemini", ["gemini", "BeforeTool"], { failOpen: "{}" });
    process.stdout.write("script kept the job");`;
  for (const env of [{ STUB_KILL: "1" }, { STUB_EXIT: "126" }, { STUB_EXIT: "127" }, { STUB_EXIT: "3" }, { STUB_SEGV: "1" }]) {
    const r = await run(["--input-type=module", "-e", code], { env });
    assert.equal(r.out, "script kept the job", JSON.stringify(env));
    assert.equal(r.code, 0);
  }
});

test("a binary another user could replace never runs", posix, async () => {
  const bin = BIN;
  const native = `{"native":"gemini BeforeTool root=${PLUGIN}","stdin":{}}`;
  fs.chmodSync(bin, 0o757);
  assert.equal((await hook("BeforeTool", "{}", { ROGUE_API_KEY: "" })).out, "{}");
  fs.chmodSync(bin, 0o755);
  fs.chmodSync(path.dirname(bin), 0o775);
  assert.equal((await hook("BeforeTool", "{}", { ROGUE_API_KEY: "" })).out, "{}");
  fs.chmodSync(path.dirname(bin), 0o755);
  assert.equal((await hook("BeforeTool", "{}")).out, native);
});

test("an install root with a directory above it another user could replace: no exec, no installer", posix, async () => {
  const above = path.join(HOME, ".rogue");
  const saved = path.join(WORK, "saved-bin");
  fs.chmodSync(above, 0o775);
  try {
    assert.equal((await hook("BeforeTool", "{}", { ROGUE_API_KEY: "" })).out, "{}");
    fs.renameSync(BIN, saved);
    requests = [];
    const r = await hook("BeforeTool", "{}", { ROGUE_API_KEY: "", ROGUE_NATIVE_BRIDGE_RETRY: "0" });
    assert.equal(r.out, "{}", "a missing binary there keeps the script");
    await new Promise((res) => setTimeout(res, 2000));
    assert.deepEqual(requests, [], "no installer was started");
    await install();
    assert.deepEqual(requests, [], "the installer refuses it too");
    assert.ok(binaryLog().includes(`0.1.0: ${BIN_DIR} is not protected from other users`));
    assert.equal(installed(), false, "nothing written");
  } finally {
    fs.chmodSync(above, 0o755);
    fs.renameSync(saved, BIN);
  }
});

test("an install root reached through a symlink: only root's own link is followed", posix, async () => {
  const link = path.join(WORK, "link");
  fs.symlinkSync(BIN_DIR, link);
  try {
    const viaLink = { ROGUE_NATIVE_BRIDGE_DIR: link, ROGUE_API_KEY: "", ROGUE_NATIVE_BRIDGE_RETRY: "0" };
    assert.equal((await hook("BeforeTool", "{}", viaLink)).out, "{}", "our own symlink keeps the script");
    const emptyBin = path.join(WORK, "empty-bin");
    const emptyLink = path.join(WORK, "empty-link");
    fs.mkdirSync(emptyBin, { recursive: true });
    fs.symlinkSync(emptyBin, emptyLink);
    requests = [];
    assert.equal(
      (await hook("BeforeTool", "{}", { ...viaLink, ROGUE_NATIVE_BRIDGE_DIR: emptyLink })).out,
      "{}",
      "a missing binary under it too",
    );
    await new Promise((res) => setTimeout(res, 2000));
    assert.deepEqual(requests, [], "and starts no installer");
    assert.deepEqual(fs.readdirSync(emptyBin), [], "nothing written");
    // Only root can chown a link: report root as this one's owner to the rule itself.
    const { dirChainIsProtected } = await import(pathToFileURL(path.join(PLUGIN, "scripts", "shared.mjs")).href);
    const lstat = fs.lstatSync;
    fs.lstatSync = (p, ...rest) => {
      const st = lstat(p, ...rest);
      return p === link ? Object.assign(Object.create(Object.getPrototypeOf(st)), st, { uid: 0 }) : st;
    };
    try {
      assert.equal(dirChainIsProtected(link), true, "a root-owned symlink is followed");
    } finally {
      fs.lstatSync = lstat;
    }
    assert.equal(dirChainIsProtected(link), false);
    // macOS keeps /var as a link root owns: the real thing, end to end.
    if (process.platform === "darwin" && BIN_DIR.startsWith("/private/var/")) {
      const viaVar = BIN_DIR.slice("/private".length);
      pin("0.1.0", sha(blob));
      assert.equal(
        (await hook("BeforeTool", "{}", { ROGUE_NATIVE_BRIDGE_DIR: viaVar })).out,
        `{"native":"gemini BeforeTool root=${PLUGIN}","stdin":{}}`,
        "through /var",
      );
    }
  } finally {
    fs.rmSync(link);
    pin("0.1.0", sha(blob));
  }
});

test("managed hooks, kill switches and a relative root keep the script", posix, async () => {
  const off = { ROGUE_API_KEY: "", HOME: EMPTY, ROGUE_NATIVE_BRIDGE_DIR: BIN_DIR };
  assert.equal((await hook("BeforeTool", "{}", { ...off, ROGUE_HOOK_SOURCE: "managed" })).out, "{}");
  assert.equal((await hook("BeforeTool", "{}", { ...off, ROGUE_NATIVE_BRIDGE: "0" })).out, "{}");
  assert.equal((await hook("BeforeTool", "{}", { ...off, ROGUE_NATIVE_BRIDGE_GEMINI: "0" })).out, "{}");
  // The shipper takes its root as an argument, so it is the script that can be handed a relative one.
  const rel = await run([script("ship-logs.mjs"), "plugin", "gemini", "1.2.3", "gemini"], {
    env: { ROGUE_API_KEY: "", HOME: EMPTY, ROGUE_NATIVE_BRIDGE_DIR: BIN_DIR },
  });
  assert.equal(rel.out, "");
  // The env file in use can turn the bridge off too.
  const kill = path.join(WORK, "kill-home");
  fs.mkdirSync(kill, { recursive: true });
  fs.writeFileSync(
    path.join(kill, ".rogue-env"),
    "export ROGUE_NATIVE_BRIDGE=0\nexport ROGUE_API_KEY=test-key\nexport ROGUE_BASE_URL=http://127.0.0.1:9\n",
    { mode: 0o600 },
  );
  assert.equal(
    (await hook("BeforeTool", "{}", { HOME: kill, ROGUE_NATIVE_BRIDGE_DIR: BIN_DIR })).out,
    "{}",
  );
});

test("already installed: no download, and a binary that updated itself is never replaced", posix, async () => {
  const before = fs.readFileSync(BIN);
  fs.writeFileSync(BIN, '#!/bin/sh\necho "rogue-hook 9.9.9"\n', { mode: 0o755 });
  try {
    await install();
    assert.deepEqual(requests, []);
    assert.match(fs.readFileSync(BIN, "utf8"), /9\.9\.9/, "the newer binary stays");
  } finally {
    fs.writeFileSync(BIN, before, { mode: 0o755 });
  }
});

test("an update lock held by the binary: the installer leaves the work to it", posix, async () => {
  fs.rmSync(BIN);
  const lock = path.join(HOME, ".rogue", ".self-update.lock");
  const holder = spawn(
    "perl",
    ["-MFcntl=:flock", "-e", '$| = 1; open(my $l, ">>", shift) or die; flock($l, LOCK_EX) or die; print "held\n"; sleep 30', lock],
    { stdio: ["ignore", "pipe", "ignore"] },
  );
  const closed = new Promise((res) => holder.once("close", res));
  await new Promise((res) => holder.stdout.once("data", res));
  try {
    await install();
    assert.deepEqual(requests, [], "no request while it is held");
    assert.equal(installed(), false);
  } finally {
    holder.kill("SIGKILL");
    await closed;
  }
  await install();
  assert.equal(installed(), true, "installed once it is free");
});

test("a download that does not match the pin is never installed", posix, async () => {
  fs.rmSync(BIN, { force: true });
  stub("0.2.0");
  pin("0.2.0", "0".repeat(64));
  await install();
  assert.equal(installed(), false);
  assert.match(binaryLog(), /sha256 mismatch/);
  assert.deepEqual(staged(), [], "no temp file left");
  const r = await hook("BeforeTool", "{}", {
    ROGUE_API_KEY: "",
    HOME: EMPTY,
    ROGUE_NATIVE_BRIDGE_DIR: BIN_DIR,
    ROGUE_NATIVE_BRIDGE_RETRY: "999999",
  });
  assert.equal(r.out, "{}", "the event stays on the script");
});

test("a binary that reports another version is not installed", posix, async () => {
  pin("0.3.0", sha(blob));
  await install();
  assert.equal(installed(), false);
  assert.match(binaryLog(), /0\.3\.0: downloaded binary does not run here/);
});

test("a failed attempt is not retried inside the retry interval", posix, async () => {
  await install({ ROGUE_NATIVE_BRIDGE_RETRY: "900" });
  assert.deepEqual(requests, []);
});

test("the hand-off starts no installer inside the retry interval", posix, async () => {
  fs.rmSync(BIN, { force: true });
  pin("0.1.0", sha(blob));
  const installer = script("native-bridge-install.mjs");
  const original = fs.readFileSync(installer);
  const marker = path.join(WORK, "installer-started");
  fs.writeFileSync(installer, `import fs from "node:fs"; fs.writeFileSync(${JSON.stringify(marker)}, "");\n`);
  try {
    fs.writeFileSync(path.join(HOME, ".rogue", ".native-bridge-attempt"), `${Math.floor(Date.now() / 1000)}\n`);
    assert.equal((await hook("BeforeTool", "{}", { ROGUE_API_KEY: "", ROGUE_NATIVE_BRIDGE_RETRY: "900" })).out, "{}");
    await new Promise((r) => setTimeout(r, 500));
    assert.equal(fs.existsSync(marker), false, "no installer inside the interval");
    await hook("BeforeTool", "{}", { ROGUE_API_KEY: "", ROGUE_NATIVE_BRIDGE_RETRY: "0" });
    assert.ok(await until(() => fs.existsSync(marker)), "an installer outside it");
  } finally {
    fs.writeFileSync(installer, original);
    fs.rmSync(marker, { force: true });
  }
});

test("the route's two 404s: an organization it does not serve, and a release it does not have", posix, async () => {
  fs.rmSync(BIN, { force: true });
  stub("0.5.0");
  pin("0.5.0", sha(blob));
  const outcome = path.join(WORK, "outcome");
  try {
    notFound = "No hook binary for this organization";
    await install({ ROGUE_NATIVE_BRIDGE_OUTCOME: outcome });
    assert.equal(installed(), false);
    assert.equal(fs.readFileSync(outcome, "utf8"), "not served to this organization; the script bridge handles events\n");
    notFound = "No hook binary for this version and platform";
    await install({ ROGUE_NATIVE_BRIDGE_OUTCOME: outcome });
    assert.equal(installed(), false);
    assert.match(fs.readFileSync(outcome, "utf8"), new RegExp(`^release 0\\.5\\.0 not found for ${PLATFORM};`));
  } finally {
    notFound = "";
  }
});

test("a staging directory another user could write: nothing downloaded, probed or installed", posix, async () => {
  fs.rmSync(BIN, { force: true });
  const probed = path.join(WORK, "probed");
  blob = Buffer.from(`#!/bin/sh\n[ "$1" = --version ] && { touch '${probed}'; echo "rogue-hook 0.8.0"; }\n`);
  pin("0.8.0", sha(blob));
  const stage = path.join(HOME, ".rogue", "updates");
  fs.mkdirSync(stage, { recursive: true });
  fs.chmodSync(stage, 0o777);
  try {
    await install();
    assert.equal(installed(), false);
    assert.equal(fs.existsSync(probed), false, "the staged file never ran");
    assert.equal(requests.some((r) => r.startsWith("/blob")), false, "nothing downloaded");
    assert.match(binaryLog(), new RegExp(`0\\.8\\.0: ${stage.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")} is not protected from other users`));
  } finally {
    fs.chmodSync(stage, 0o755);
  }
  await install();
  assert.equal(installed(), true, "a protected staging directory installs it");
  assert.equal(fs.existsSync(probed), true);
  fs.rmSync(BIN, { force: true });
});

test("no API key installs nothing", posix, async () => {
  stub("0.4.0");
  pin("0.4.0", sha(blob));
  await install({ HOME: EMPTY });
  assert.equal(installed(), false);
  assert.deepEqual(requests, []);
});

// Stands in for the macOS endpoint's extension: every rename onto the hook fails with EPERM, and the
// extension writes the source itself only when <source>.sig holds the release's signature.
const SYSEXT = path.join(WORK, "sysext.mjs");
fs.writeFileSync(
  SYSEXT,
  `import fs from "node:fs";
import path from "node:path";
const rename = fs.renameSync;
fs.renameSync = (src, dest) => {
  if (path.resolve(String(dest)) !== process.env.SYSEXT_HOOK) return rename(src, dest);
  let sig = "";
  try { sig = fs.readFileSync(src + ".sig", "utf8"); } catch {}
  if (sig === process.env.SYSEXT_SIG) { fs.copyFileSync(src, dest); fs.chmodSync(dest, 0o755); }
  throw Object.assign(new Error("EPERM: operation not permitted, rename"), { code: "EPERM" });
};
`,
);

test("a protected Mac: the extension denies the rename and installs the binary from its .sig", posix, async () => {
  const sysext = {
    NODE_OPTIONS: `--import ${pathToFileURL(SYSEXT).href}`,
    SYSEXT_HOOK: BIN,
    SYSEXT_SIG: "dW50cnVzdGVk+IGNvbW1lbnQ6/c2lnbmF0dXJl=",
  };
  stub("0.1.0");
  pin("0.1.0", sha(blob));
  fs.rmSync(BIN, { force: true });
  signature = sysext.SYSEXT_SIG;
  try {
    await install(sysext);
    assert.equal(installed(), true, "the extension installed it");
    assert.match(binaryLog().trimEnd().split("\n").at(-1), /rogue-hook 0\.1\.0: installed/);
    assert.deepEqual(staged(), [], "no temp file or signature left");
    fs.rmSync(BIN, { force: true });
    signature = "";
    await install(sysext);
    assert.equal(installed(), false, "no signature from the route: nothing installed");
    assert.match(binaryLog().trimEnd().split("\n").at(-1), /cannot install /);
    assert.deepEqual(staged(), [], "no temp file left");
  } finally {
    signature = "";
  }
});

// On Windows the hand-off accepts a binary only under the per-user default root (Node reads no ACL);
// the decision is platform-neutral, so it runs here with this platform's paths.
test("Windows rule: only the per-user default root, with no link along the way", async () => {
  const { inUserRoot } = await import(pathToFileURL(path.join(PLUGIN, "scripts", "shared.mjs")).href);
  const home = path.join(WORK, "win-home");
  const root = path.join(home, ".rogue", "bin");
  assert.equal(inUserRoot(path.join(root, EXE_NAME), home), true, "not installed yet");
  fs.mkdirSync(root, { recursive: true });
  fs.writeFileSync(path.join(root, EXE_NAME), "");
  assert.equal(inUserRoot(path.join(root, EXE_NAME), home), true, "installed binary");
  assert.equal(inUserRoot(path.join(home, ".ROGUE", "bin", EXE_NAME), home), true, "compared case-insensitively");
  assert.equal(inUserRoot(path.join(root, EXE_NAME), ""), false, "no user profile");
  assert.equal(inUserRoot(path.join(WORK, "custom", EXE_NAME), home), false, "custom root");
  assert.equal(inUserRoot(path.join(`${root}-other`, EXE_NAME), home), false, "a sibling that only shares the prefix");
  const stage = path.join(home, ".rogue", "updates", `rogue-hook.first.1${EXE_NAME.slice(10)}`);
  assert.equal(inUserRoot(stage, home, "updates"), true, "the staging directory");
  assert.equal(inUserRoot(stage, home), false, "the staging directory is not the binary's");
  if (process.platform !== "win32") {
    const linked = path.join(WORK, "linked-home");
    fs.mkdirSync(path.join(WORK, "elsewhere"), { recursive: true });
    fs.mkdirSync(path.join(linked, ".rogue"), { recursive: true });
    fs.symlinkSync(path.join(WORK, "elsewhere"), path.join(linked, ".rogue", "bin"));
    assert.equal(inUserRoot(path.join(linked, ".rogue", "bin", EXE_NAME), linked), false, "a link along the way");
  }
});

test("under umask 002 the installer still creates directories the hand-off accepts", posix, async () => {
  stub("0.1.0");
  pin("0.1.0", sha(blob));
  const home = path.join(WORK, "umask-home");
  fs.mkdirSync(home, { recursive: true, mode: 0o755 });
  fs.writeFileSync(path.join(home, ".rogue-env"), `export ROGUE_API_KEY=test-key\nexport ROGUE_BASE_URL=${BASE}\n`, {
    mode: 0o600,
  });
  const env = { PATH: process.env.PATH, HOME: home, USERPROFILE: home, ROGUE_NATIVE_BRIDGE_RETRY: "0" };
  await new Promise((resolve) => {
    const child = spawn("/bin/sh", ["-c", 'umask 002; exec "$0" "$@"', process.execPath, script("native-bridge-install.mjs"), PLUGIN], { env });
    child.on("close", resolve);
  });
  const bin = path.join(home, ".rogue", "bin", "rogue-hook");
  assert.ok(fs.existsSync(bin), "installed");
  for (let d = path.dirname(bin); d !== home; d = path.dirname(d)) {
    assert.equal(fs.statSync(d).mode & 0o022, 0, `${d} is writable by group or other`);
  }
  const r = await hook("BeforeTool", "{}", { HOME: home, USERPROFILE: home });
  assert.equal(r.out, `{"native":"gemini BeforeTool root=${PLUGIN}","stdin":{}}`);
});
