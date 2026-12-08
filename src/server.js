import crypto from "node:crypto";
import express from "express";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import { registerStudioTools } from "./tools.js";

const PORT = parseInt(process.env.PORT || "3000", 10);
const BRIDGE_TOKEN = process.env.BRIDGE_TOKEN || "";
const REQUIRE_MCP_AUTH = process.env.REQUIRE_MCP_AUTH === "true";

class StudioBridge {
  constructor() {
    this.commandQueue = [];
    this.pending = new Map();
    this.pollWaiters = [];
    this.lastPluginSeen = 0;
    this.pluginMeta = {};
  }

  getStatus() {
    const now = Date.now();
    return {
      pluginConnected: now - this.lastPluginSeen < 35000,
      lastSeenSecondsAgo: this.lastPluginSeen
        ? Math.round((now - this.lastPluginSeen) / 1000)
        : null,
      queuedCommands: this.commandQueue.length,
      inFlightCommands: this.pending.size,
      ...this.pluginMeta,
    };
  }

  touchPlugin(meta = {}) {
    this.lastPluginSeen = Date.now();
    if (meta && typeof meta === "object") {
      this.pluginMeta = { ...this.pluginMeta, ...meta };
    }
  }

  dispatch(action, args = {}, timeoutMs = 25000) {
    if (Date.now() - this.lastPluginSeen > 40000) {
      throw new Error(
        "Roblox Studio plugin is not connected. Open Roblox Studio and click Connect in Gemini Bridge."
      );
    }

    const id = crypto.randomUUID();
    const cmd = { id, action, args, createdAt: Date.now() };

    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`Studio command '${action}' timed out after ${timeoutMs}ms`));
      }, timeoutMs);

      this.pending.set(id, { resolve, reject, timer });

      if (this.pollWaiters.length > 0) {
        const waiter = this.pollWaiters.shift();
        clearTimeout(waiter.timer);
        waiter.resolve([cmd]);
      } else {
        this.commandQueue.push(cmd);
      }
    });
  }

  poll(timeoutMs = 20000) {
    this.touchPlugin();
    if (this.commandQueue.length > 0) {
      const batch = this.commandQueue.splice(0, 10);
      return Promise.resolve(batch);
    }

    return new Promise((resolve) => {
      const waiter = {
        resolve,
        timer: setTimeout(() => {
          const idx = this.pollWaiters.indexOf(waiter);
          if (idx !== -1) this.pollWaiters.splice(idx, 1);
          resolve([]);
        }, timeoutMs),
      };
      this.pollWaiters.push(waiter);
    });
  }

  complete(id, ok, result, error) {
    this.touchPlugin();
    const entry = this.pending.get(id);
    if (!entry) return false;
    clearTimeout(entry.timer);
    this.pending.delete(id);
    if (ok) {
      entry.resolve(result);
    } else {
      entry.reject(new Error(error || "Studio plugin execution failed"));
    }
    return true;
  }
}

const bridge = new StudioBridge();
const app = express();
app.use(express.json({ limit: "25mb" }));

app.use((req, res, next) => {
  res.setHeader("Access-Control-Allow-Origin", "*");
  res.setHeader("Access-Control-Allow-Methods", "GET,POST,DELETE,OPTIONS");
  res.setHeader("Access-Control-Allow-Headers", "Content-Type,Authorization,Mcp-Session-Id,X-Bridge-Token");
  if (req.method === "OPTIONS") return res.status(204).end();
  next();
});

function checkAuth(req, res, next) {
  if (!BRIDGE_TOKEN) return next();
  const headerToken =
    req.headers["x-bridge-token"] ||
    (req.headers.authorization?.startsWith("Bearer ")
      ? req.headers.authorization.slice(7)
      : "");
  const queryToken = typeof req.query.token === "string" ? req.query.token : "";
  if (headerToken === BRIDGE_TOKEN || queryToken === BRIDGE_TOKEN) {
    return next();
  }
  return res.status(401).json({ error: "Unauthorized: invalid bridge token" });
}

app.get("/", (_req, res) => {
  res.json({
    service: "roblox-gemini-bridge",
    mcpEndpoint: "/mcp",
    healthEndpoint: "/health",
    ...bridge.getStatus(),
  });
});

app.get("/health", (_req, res) => {
  res.json({ ok: true, ...bridge.getStatus() });
});

app.get("/plugin/poll", checkAuth, async (req, res) => {
  if (req.query.placeName || req.query.placeId) {
    bridge.touchPlugin({
      placeName: req.query.placeName,
      placeId: req.query.placeId,
    });
  }
  const commands = await bridge.poll(20000);
  res.json({ commands });
});

app.post("/plugin/result", checkAuth, (req, res) => {
  const { id, ok, result, error } = req.body ?? {};
  if (!id) return res.status(400).json({ error: "Missing command id" });
  const matched = bridge.complete(id, Boolean(ok), result, error);
  res.json({ acknowledged: matched });
});

async function handleMcpRequest(req, res) {
  if (REQUIRE_MCP_AUTH) {
    let authorized = false;
    checkAuth(req, res, () => {
      authorized = true;
    });
    if (!authorized) return;
  }

  const server = new McpServer({
    name: "roblox-studio-gemini-bridge",
    version: "1.0.0",
  });
  registerStudioTools(server, bridge);

  const transport = new StreamableHTTPServerTransport({
    sessionIdGenerator: undefined,
  });

  res.on("close", () => {
    transport.close().catch(() => {});
    server.close().catch(() => {});
  });

  try {
    await server.connect(transport);
    await transport.handleRequest(req, res, req.body);
  } catch (err) {
    console.error("MCP request error:", err);
    if (!res.headersSent) {
      res.status(500).json({
        jsonrpc: "2.0",
        error: { code: -32603, message: "Internal MCP server error" },
        id: null,
      });
    }
  }
}

app.post("/mcp", handleMcpRequest);
app.get("/mcp", handleMcpRequest);
app.delete("/mcp", handleMcpRequest);

app.listen(PORT, () => {
  console.log(`roblox-gemini-bridge listening on port ${PORT}`);
});
