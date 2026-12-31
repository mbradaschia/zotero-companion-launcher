// Offline tests for the bridge's handshake file: written at start, written again on a timer
// (macOS deletes $TMPDIR files nobody read for three days), removed on stop. bridge.js runs in a
// VM with an in-memory IOUtils and a hand-driven setTimeout.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const TOKEN = "ab".repeat(32);
const DIR = "/var/folders/x/T/oma-zotero";
const FILE = DIR + "/bridge.json";

function loadBridge() {
  const files = new Map(); // path -> { text, mode }
  const dirs = new Map(); // path -> mode
  const timers = [];
  const errors = [];
  const IOUtils = {
    async makeDirectory(p) { if (!dirs.has(p)) dirs.set(p, 0o755); },
    async setPermissions(p, mode) {
      if (files.has(p)) files.get(p).mode = mode;
      else if (dirs.has(p)) dirs.set(p, mode);
      else throw new Error("no such file " + p);
    },
    async writeUTF8(p, text, opts) {
      assert.equal(opts.tmpPath, p + ".tmp", "written by rename, never in place");
      files.set(p, { text, mode: 0o644 });
    },
    async remove(p) { files.delete(p); },
  };
  const sandbox = {
    Zotero: { debug() {}, logError: (e) => errors.push(e), Server: { Endpoints: {} }, Prefs: { get: () => 23119 }, version: "10.0" },
    Services: { prefs: { getBoolPref: () => false, getIntPref: (p, d) => d, getStringPref: () => TOKEN }, env: { get: () => "" }, appinfo: { processID: 42 } },
    IOUtils,
    PathUtils: { tempDir: "/var/folders/x/T", join: (...parts) => parts.join("/") },
    setTimeout: (fn, ms) => { const t = { fn, ms, cleared: false }; timers.push(t); return t; },
    clearTimeout: (t) => { if (t) t.cleared = true; },
    OmaCollections: { stopObserving() {} },
    OmaTags: { stopObserving() {} },
    console,
  };
  vm.createContext(sandbox);
  vm.runInContext(fs.readFileSync(path.join(__dirname, "../zotero-bridge/lib/bridge.js"), "utf8"), sandbox);
  const bridge = new sandbox.OmaBridge({ id: "test@x", version: "0.2.8", rootURI: "file:///" });
  bridge.token = TOKEN;
  bridge.active = true;
  const pending = () => timers.filter((t) => !t.cleared && !t.ran);
  const tick = async () => {
    const [t] = pending();
    assert.ok(t, "a timer is waiting");
    t.ran = true;
    await t.fn();
  };
  return { bridge, files, dirs, timers, errors, pending, tick };
}

test("the handshake: port and token in a 0600 file, in a 0700 folder of the temporary directory", async () => {
  const { bridge, files, dirs } = loadBridge();
  await bridge._writeHandshake();
  assert.equal(dirs.get(DIR), 0o700);
  assert.equal(files.get(FILE).mode, 0o600);
  const data = JSON.parse(files.get(FILE).text);
  assert.equal(data.port, 23119);
  assert.equal(data.token, TOKEN);
  assert.equal(data.bridgeVersion, "0.2.8");
  assert.equal(bridge.handshakePath, FILE);
});

test("the handshake is written again every ten minutes, and comes back when macOS deleted it", async () => {
  const { bridge, files, pending, tick } = loadBridge();
  await bridge._writeHandshake();
  const first = files.get(FILE).text;
  bridge._keepHandshake();
  assert.equal(pending().length, 1);
  assert.equal(pending()[0].ms, 10 * 60 * 1000);
  files.delete(FILE); // dirhelper: not read for three days
  await tick();
  assert.equal(files.get(FILE).text, first, "the same file: same token, same start time");
  assert.equal(files.get(FILE).mode, 0o600);
  assert.equal(pending().length, 1, "and the next write is scheduled");
  await tick();
  assert.equal(pending().length, 1);
});

test("a failed write is logged and the timer keeps going", async () => {
  const { bridge, files, errors, pending, tick } = loadBridge();
  await bridge._writeHandshake();
  bridge._keepHandshake();
  files.delete(FILE);
  const write = bridge._writeHandshake;
  bridge._writeHandshake = async () => { throw new Error("disk full"); };
  await tick();
  assert.equal(errors.length, 1);
  assert.equal(pending().length, 1, "still scheduled");
  bridge._writeHandshake = write;
  await tick();
  assert.ok(files.has(FILE), "back on the next round");
});

test("stop: the timer is cleared and the file removed", async () => {
  const { bridge, files, pending } = loadBridge();
  await bridge._writeHandshake();
  bridge._keepHandshake();
  await bridge.stop();
  assert.equal(pending().length, 0);
  assert.equal(files.has(FILE), false);
});

test("stop during the timer's write: the file doesn't come back", async () => {
  const { bridge, files, pending } = loadBridge();
  await bridge._writeHandshake();
  bridge._keepHandshake();
  const [t] = pending();
  t.ran = true;
  const writing = t.fn(); // the write is under way...
  await bridge.stop(); // ...when Zotero disables the plugin
  await writing;
  assert.equal(files.has(FILE), false);
  assert.equal(pending().length, 0, "nothing scheduled after stop");
});

test("a stopped bridge schedules nothing", async () => {
  const { bridge, pending } = loadBridge();
  bridge.active = false;
  bridge._keepHandshake();
  assert.equal(pending().length, 0);
});
