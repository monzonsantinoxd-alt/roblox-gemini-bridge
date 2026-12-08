import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { parseObj } from "../src/objParser.js";
import { renderMapGridToPng } from "../src/imageProcessor.js";

// 1. Test OBJ parser
const cubeObj = `
v 0 0 0
v 1 0 0
v 1 1 0
v 0 1 0
f 1 2 3 4
`;
const parsed = parseObj(cubeObj, 2);
assert.equal(parsed.stats.vertexCount, 4);
assert.equal(parsed.stats.triangleCount, 2);
assert.deepEqual(parsed.vertices[1], [2, 0, 0]);
console.log("PASS: objParser");

// 2. Test map PNG renderer
const rgb = Buffer.from([255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255]).toString("base64");
const pngB64 = renderMapGridToPng(2, 2, rgb, 2);
const pngBuf = Buffer.from(pngB64, "base64");
assert.equal(pngBuf[0], 0x89);
assert.equal(pngBuf[1], 0x50);
console.log("PASS: renderMapGridToPng");

// 3. Test live server + MCP initialize + tools/list
const port = 3987;
const token = "test-secret-123";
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

try {
  const healthRes = await fetch(`http://127.0.0.1:${port}/health`);
  assert.equal(healthRes.status, 200);
  const health = await healthRes.json();
  assert.equal(health.ok, true);
  console.log("PASS: /health");

  const unauthRes = await fetch(`http://127.0.0.1:${port}/plugin/poll`);
  assert.equal(unauthRes.status, 401);
  console.log("PASS: /plugin/poll auth guard");

  const mcpRes = await fetch(`http://127.0.0.1:${port}/mcp`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Accept: "application/json, text/event-stream",
    },
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/list",
      params: {},
    }),
  });
  assert.equal(mcpRes.status, 200);
  const mcpText = await mcpRes.text();
  assert.ok(mcpText.includes("capture_map_view"), "Expected capture_map_view tool");
  assert.ok(mcpText.includes("create_mesh_from_obj"), "Expected create_mesh_from_obj tool");
  assert.ok(mcpText.includes("generate_and_load_image"), "Expected generate_and_load_image tool");
  assert.ok(mcpText.includes("execute_luau"), "Expected execute_luau tool");
  console.log("PASS: /mcp tools/list");
} finally {
  child.kill();
}
