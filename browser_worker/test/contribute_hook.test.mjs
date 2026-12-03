// The /contribute page's .VolunteerWorker hook, loaded from its colocated
// <script> in contribute_live.ex, with fake Web Locks, Worker and
// localStorage: two tabs in one browser must not both run the models.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const src = readFileSync(new URL("../../lib/glam_scribe_web/live/contribute_live.ex", import.meta.url), "utf8");
const body = src.split('name=".VolunteerWorker">')[1].split("</script>")[0].replace("export default", "return");

// the Web Locks API's exclusive mode: one holder per name, the rest queued
function fakeLocks() {
  const held = new Map(); // name -> queue of waiters
  const run = (name, cb) => {
    held.set(name, held.get(name) || []);
    return Promise.resolve(cb({ name })).finally(() => {
      const next = held.get(name).shift();
      if (next) next(); else held.delete(name);
    });
  };
  return {
    request(name, opts, cb) {
      if (!held.has(name)) return run(name, cb);
      if (opts.ifAvailable) return Promise.resolve(cb(null));
      return new Promise((resolve, reject) => {
        const go = () => run(name, cb).then(resolve, reject);
        held.get(name).push(go);
        opts.signal?.addEventListener("abort", () => {
          const q = held.get(name) || [];
          const i = q.indexOf(go);
          if (i >= 0) { q.splice(i, 1); reject(new Error("AbortError")); }
        });
      });
    },
  };
}

// one browser: shared storage, locks and a count of workers started
function browser({ locks = fakeLocks() } = {}) {
  const store = new Map();
  const localStorage = {
    getItem: (k) => (store.has(k) ? store.get(k) : null),
    setItem: (k, v) => store.set(k, String(v)),
    removeItem: (k) => store.delete(k),
  };
  const workers = [];
  class Worker {
    constructor() { this.alive = true; workers.push(this); }
    postMessage(cfg) { this.cfg = cfg; }
    terminate() { this.alive = false; }
  }
  const navigator = { locks, userAgent: "test", gpu: {} };
  const tab = () => {
    const hook = new Function("localStorage", "navigator", "Worker", "location", body)(
      localStorage, navigator, Worker, { origin: "https://example.test" });
    const handlers = {};
    const sent = [];
    Object.assign(hook, {
      el: { addEventListener() {} },
      liveSocket: { isConnected: () => true },
      handleEvent: (name, f) => { handlers[name] = f; },
      pushEvent: (event, payload) => sent.push({ event, payload }),
    });
    hook.mounted();
    return { hook, sent, fire: (name, payload = {}) => handlers[name](payload) };
  };
  return { tab, workers, running: () => workers.filter((w) => w.alive) };
}

const tick = () => new Promise((r) => setTimeout(r, 0));
const START = { token: "t", models: ["m"], institutions: [] };

test("a second tab waits instead of running the models again", async () => {
  const b = browser();
  const one = b.tab(), two = b.tab();
  one.fire("start", START);
  await tick();
  two.fire("start", START);
  await tick();
  assert.equal(b.running().length, 1);
  assert.ok(two.sent.some((s) => s.payload?.msg?.includes("another tab")));
});

test("the waiting tab takes over when the reading tab closes", async () => {
  const b = browser();
  const one = b.tab(), two = b.tab();
  one.fire("start", START);
  await tick();
  two.fire("start", START);
  await tick();
  const first = b.running()[0];
  one.hook.destroyed();
  await tick();
  assert.equal(first.alive, false);
  assert.equal(b.running().length, 1);
  assert.equal(b.running()[0].cfg.token, "t");
});

test("Stop in the reading tab stops the waiting tab too, not hands over", async () => {
  const b = browser();
  const one = b.tab(), two = b.tab();
  one.fire("start", START);
  await tick();
  two.fire("start", START);
  await tick();
  one.fire("stop");
  await tick();
  assert.equal(b.running().length, 0);
  assert.ok(two.sent.some((s) => s.event === "stop"));
});

test("Stop in the waiting tab gives up its place in line", async () => {
  const b = browser();
  const one = b.tab(), two = b.tab();
  one.fire("start", START);
  await tick();
  two.fire("start", START);
  await tick();
  two.fire("stop");
  await tick();
  // (Stop cleared the shared run, so start the first tab's again)
  one.fire("start", START);
  one.hook.destroyed();
  await tick();
  assert.equal(b.running().length, 0);
});

test("a reconnect in the waiting tab doesn't queue it twice", async () => {
  const b = browser();
  const one = b.tab(), two = b.tab();
  one.fire("start", START);
  await tick();
  two.fire("start", START);
  two.fire("start", START);
  await tick();
  one.hook.destroyed();
  await tick();
  await tick();
  assert.equal(b.running().length, 1);
});

test("new settings in the reading tab restart its worker, keeping the lock", async () => {
  const b = browser();
  const one = b.tab(), two = b.tab();
  one.fire("start", START);
  await tick();
  one.fire("start", { ...START, models: ["other"] });
  two.fire("start", START);
  await tick();
  assert.equal(b.running().length, 1);
  assert.deepEqual(b.running()[0].cfg.models, ["other"]);
});

test("without Web Locks a tab just runs", async () => {
  const b = browser({ locks: undefined });
  b.tab().fire("start", START);
  await tick();
  assert.equal(b.running().length, 1);
});
