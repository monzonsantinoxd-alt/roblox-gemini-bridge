import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { parseObj } from "../src/objParser.js";
import { renderMapGridToPng } from "../src/imageProcessor.js";

// 1. OBJ parser
const parsed = parseObj("v 0 0 0\nv 1 0 0\nv 1 1 0\nv 0 1 0\nf 1 2 3 4\n", 2);
assert.equal(parsed.stats.vertexCount, 4);
assert.equal(parsed.stats.triangleCount, 2);
assert.deepEqual(parsed.vertices[1], [2, 0, 0]);
console.log("PASS: objParser");

// 2. Map PNG renderer
const rgb = Buffer.from([255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255]).toString("base64");
const pngBuf = Buffer.from(renderMapGridToPng(2, 2, rgb, 2), "base64");
assert.equal(pngBuf[0], 0x89);
assert.equal(pngBuf[1], 0x50);
console.log("PASS: renderMapGridToPng");

// 3. Live server
const port = 3987;
const token = "test-secret-123";
const base = `http://127.0.0.1:${port}`;
const child = spawn(process.execPath, ["src/server.js"], {
  env: { ...process.env, PORT: String(port), BRIDGE_TOKEN: token },
  stdio: ["ignore", "pipe", "pipe"],
});

await new Promise((resolve, reject) => {
  const timer = setTimeout(() => reject(new Error("Server startup timeout")), 5000);
  child.stdout.on("data", (d) => {
    if (d.toString().includes("listening")) {
      clearTimeout(timer);
      resolve();
    }
  });
  child.stderr.on("data", (d) => process.stderr.write(d));
});

const mcpHeaders = {
  "Content-Type": "application/json",
  Accept: "application/json, text/event-stream",
};
const rpc = (id, method, params = {}) =>
  fetch(`${base}/mcp`, {
    method: "POST",
    headers: mcpHeaders,
    body: JSON.stringify({ jsonrpc: "2.0", id, method, params }),
  });
const poll = (signal) =>
  fetch(`${base}/plugin/poll`, { headers: { "X-Bridge-Token": token }, signal });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

try {
  const health = await (await fetch(`${base}/health`)).json();
  assert.equal(health.ok, true);
  console.log("PASS: /health");

  assert.equal((await fetch(`${base}/plugin/poll`)).status, 401);
  console.log("PASS: /plugin/poll auth guard");

  const listRes = await rpc(1, "tools/list");
  assert.equal(listRes.status, 200);
  assert.ok((listRes.headers.get("content-type") || "").includes("application/json"));
  const listText = await listRes.text();
  for (const t of ["capture_map_view", "create_mesh_from_obj", "generate_and_load_image", "execute_luau", "batch"]) {
    assert.ok(listText.includes(t), `Expected tool ${t}`);
  }
  console.log("PASS: /mcp tools/list (plain JSON response)");
  console.log(`INFO: tools/list payload = ${listText.length} chars`);
  assert.ok(listText.length < 14000, "tools/list payload should stay compact");

  const initRes = await rpc(10, "initialize", {
    protocolVersion: "2025-03-26",
    capabilities: {},
    clientInfo: { name: "test", version: "1" },
  });
  const initText = await initRes.text();
  assert.ok(initText.includes("instructions"), "initialize must carry instructions");
  assert.ok(initText.includes("emojis"), "instructions must contain the no-emoji rule");
  console.log("PASS: server instructions delivered on initialize");

  const aliasRes = await fetch(`${base}/`, {
    method: "POST",
    headers: mcpHeaders,
    body: JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/list", params: {} }),
  });
  assert.equal(aliasRes.status, 200);
  assert.ok((await aliasRes.text()).includes("execute_luau"));
  console.log("PASS: POST / alias serves MCP");

  assert.equal((await fetch(`${base}/mcp`)).status, 405);
  console.log("PASS: GET /mcp returns 405 (no hanging SSE stream)");

  // Not connected -> fast error, no hang
  const t0 = Date.now();
  const offline = await (await rpc(3, "tools/call", { name: "get_tree", arguments: {} })).json();
  assert.ok(offline.result.isError, "Expected isError when plugin offline");
  assert.ok(Date.now() - t0 < 2000, "Offline error must be immediate");
  console.log("PASS: offline call fails fast");

  // Stale waiter: first poll aborted, second poll must receive the command
  const abortA = new AbortController();
  const pollA = poll(abortA.signal).catch(() => null);
  await sleep(150);
  abortA.abort();
  await pollA;
  await sleep(100);
  const pollB = poll();
  await sleep(150);

  const callPromise = rpc(4, "tools/call", { name: "get_tree", arguments: { path: "Workspace", depth: 1 } });
  const polled = await (await pollB).json();
  assert.equal(polled.commands.length, 1);
  assert.equal(polled.commands[0].action, "get_tree");
  console.log("PASS: command delivered after aborted poll (no lost commands)");

  const resultRes = await fetch(`${base}/plugin/result`, {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-Bridge-Token": token },
    body: JSON.stringify({ id: polled.commands[0].id, ok: true, result: { name: "Workspace" } }),
  });
  assert.equal((await resultRes.json()).acknowledged, true);
  const call = await (await callPromise).json();
  assert.ok(JSON.stringify(call).includes("Workspace"));
  console.log("PASS: full MCP -> plugin -> MCP round trip");

  // batch round trip
  const pollC = poll();
  await sleep(150);
  const batchPromise = rpc(5, "tools/call", {
    name: "batch",
    arguments: { steps: [{ action: "get_tree", args: {} }, { action: "get_console_logs", args: {} }] },
  });
  const batchCmd = (await (await pollC).json()).commands[0];
  assert.equal(batchCmd.action, "batch");
  assert.equal(batchCmd.args.steps.length, 2);
  await fetch(`${base}/plugin/result`, {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-Bridge-Token": token },
    body: JSON.stringify({ id: batchCmd.id, ok: true, result: { results: [{ ok: true }, { ok: true }] } }),
  });
  const batchOut = await (await batchPromise).json();
  assert.equal(batchOut.result.content[0].text, '["ok","ok"]');
  console.log("PASS: batch tool round trip");
} finally {
  child.kill();
}
