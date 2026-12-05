import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  MODELS, options, workerConfig, chromiumArgs, backoffMs, treeRssMb, topAsPs, describe, refused,
  count, tallied, summary,
} from "../cli.mjs";

const tokenFile = () => {
  const f = join(mkdtempSync(join(tmpdir(), "glam-cli-")), "token");
  writeFileSync(f, "  secret-token\n");
  return f;
};

test("the token comes from --token, a file or the environment", () => {
  assert.equal(options(["--token", " t1 "], { GLAMSCRIBE_TOKEN: "t2" }).token, "t1");
  assert.equal(options([], { GLAMSCRIBE_TOKEN_FILE: tokenFile() }).token, "secret-token");
  assert.equal(options([], { GLAMSCRIBE_TOKEN: "t2" }).token, "t2");
  assert.throws(() => options([], {}), /no token/);
  assert.throws(() => options(["--token", ""], {}), /no token/);
  // (a token can start with "-": /contribute's command writes --token=)
  assert.equal(options(["--token=-abc"], {}).token, "-abc");
});

test("the profile: --profile, else GLAMSCRIBE_PROFILE (cli.sh's folder), else ~/.cache", () => {
  assert.equal(options(["--profile", "/p"], { GLAMSCRIBE_TOKEN: "t", GLAMSCRIBE_PROFILE: "/e" }).profile, "/p");
  assert.equal(options([], { GLAMSCRIBE_TOKEN: "t", GLAMSCRIBE_PROFILE: "/e" }).profile, "/e");
  assert.match(options([], { GLAMSCRIBE_TOKEN: "t" }).profile, /\.cache\/glamscribe-volunteer$/);
});

test("--models none only sorts pages", () => {
  assert.deepEqual(options(["--models", "none", "--token", "t"], {}).models, []);
});

test("models by short name; an unknown one is refused", () => {
  const o = options(["--models", "lighton-1b, kraken", "--institutions", "princeton.edu"], { GLAMSCRIBE_TOKEN: "t" });
  assert.deepEqual(o.models, [MODELS["lighton-1b"], MODELS.kraken]);
  assert.deepEqual(o.institutions, ["princeton.edu"]);
  assert.equal(o.server, "https://glamscribe.com");
  assert.throws(() => options(["--models", "gpt"], { GLAMSCRIBE_TOKEN: "t" }), /unknown model gpt/);
  assert.throws(() => options(["--max-rss-mb", "lots"], { GLAMSCRIBE_TOKEN: "t" }), /max-rss-mb/);
  assert.equal(options(["--help"], {}).help, true);
});

test("the worker gets what the /contribute hook gives it", () => {
  const o = options(["--server", "http://localhost:4000/contribute"], { GLAMSCRIBE_TOKEN: "t" });
  assert.deepEqual(workerConfig(o), {
    coordinator: "http://localhost:4000", token: "t", models: [MODELS["lighton-1b"]], institutions: [],
    device: "webgpu", maxSide: 1024, once: false,
  });
});

test("Linux gets WebGPU through Vulkan", () => {
  assert.deepEqual(chromiumArgs("darwin"), ["--enable-unsafe-webgpu"]);
  assert.ok(chromiumArgs("linux").includes("--enable-features=Vulkan"));
});

test("restarts back off like the worker's: 15 s doubling to 5 minutes", () => {
  assert.deepEqual([1, 2, 3, 6, 10].map(backoffMs), [15_000, 30_000, 60_000, 300_000, 300_000]);
});

test("the browser's memory is everything under this process", () => {
  const ps = `
    1     0  999999
    100   1  50000
    200 100  1024000
    201 200  2048000
    300   1  4096000
    abc`;
  assert.equal(treeRssMb(ps, 100), 3000);
  assert.equal(treeRssMb(ps, 999), 0);
});

test("on a Mac the browser's memory is top's footprint, the GPU process's WebGPU memory included", () => {
  const top = `Processes: 712 total
PID    PPID  MEM
41756  13254 117G
13272  13254 7859M+
13300  13254 512K-
13301  13254 0B
13254  1     212M
oops`;
  assert.equal(topAsPs(top), "41756 13254 122683392\n13272 13254 8047616\n13300 13254 512\n13301 13254 0\n13254 1 217088");
  // 117 GB + 7859 MB + 0.5 MB under the CLI's browser (13254)
  assert.equal(treeRssMb(topAsPs(top), 13254), 127668);
});

test("terminal lines: pages read always, chatter only without --quiet", () => {
  assert.match(describe({ type: "result", page_id: 7, status: 201, text: "Hello\n  world", timings: { elapsed_ms: 12345 } }),
    /^read page 7 in 12.3 s: Hello world$/);
  assert.match(describe({ type: "result", page_id: 7, status: 409 }), /sent \(HTTP 409\) page 7 in 0 s/);
  assert.equal(describe({ type: "routed", page_id: 3 }), "sorted page 3");
  assert.equal(describe({ type: "routed", page_id: 3 }, true), null);
  assert.equal(describe({ type: "log", msg: "loading model" }, true), null);
  assert.equal(describe({ type: "log", msg: "something went wrong (x)" }, true), "something went wrong (x)");
  assert.equal(describe({ type: "log", msg: "the server refused page 3: x" }, true), "the server refused page 3: x");
  assert.equal(describe({ type: "hosting", model: "m" }), "running m");
  assert.equal(describe({ type: "hosting", model: null }), null);
  assert.equal(describe({ type: "error", msg: "HTTP 401" }), "stopped: HTTP 401");
  assert.equal(describe({ type: "done" }), null);
});

test("a refused token is explained for a terminal, not a tab", () => {
  assert.equal(
    refused("the coordinator refused this browser's token (HTTP 401); reload the page to get a new one", "https://g.test"),
    "stopped: https://g.test refused the token (HTTP 401); get a new one at https://g.test/contribute");
  assert.equal(refused("no", "https://g.test"), "stopped: https://g.test refused the token; get a new one at https://g.test/contribute");
});

test("a running tally of this run's pages, on each page's line and at Ctrl-C", () => {
  const t = { read: 0, sorted: 0 };
  for (const m of [{ type: "routed" }, { type: "routed" }, { type: "result", status: 201 },
    { type: "result", status: 409 }, { type: "log", msg: "x" }]) count(t, m);
  assert.deepEqual(t, { read: 1, sorted: 2 });
  assert.equal(tallied("read page 7 in 9 s: Hi", { type: "result" }, t), "read page 7 in 9 s: Hi  [1 read, 2 sorted]");
  assert.equal(tallied("model ready in 2 s", { type: "log" }, t), "model ready in 2 s");
  assert.equal(tallied(null, { type: "routed" }, t), null); // --quiet hid it
  assert.equal(summary({ read: 1, sorted: 40 }, 0, 125 * 60000), "stopping: read 1 page and sorted 40 pages in 125 min");
});
