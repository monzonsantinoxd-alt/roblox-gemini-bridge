import crypto from "node:crypto";
import express from "express";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import { registerStudioTools } from "./tools.js";
import { INSTRUCTIONS } from "./rules.js";

const PORT = parseInt(process.env.PORT || "3000", 10);
const BRIDGE_TOKEN = process.env.BRIDGE_TOKEN || "";
const REQUIRE_MCP_AUTH = process.env.REQUIRE_MCP_AUTH === "true";
const POLL_HOLD_MS = 15000;
const PLUGIN_STALE_MS = 40000;

process.on("unhandledRejection", (err) => console.error("unhandledRejection:", err));
process.on("uncaughtException", (err) => console.error("uncaughtException:", err));

class StudioBridge {
  constructor() {
    this.queue = [];
    this.pending = new Map();
    this.waiter = null;
    this.lastPluginSeen = 0;
    this.pluginMeta = {};
    this.stats = { dispatched: 0, completed: 0, failed: 0, timedOut: 0 };
  }

  isConnected() {
    return this.waiter !== null || Date.now() - this.lastPluginSeen < PLUGIN_STALE_MS;
  }

  getStatus() {
    return {
      pluginConnected: this.isConnected(),
      lastSeenSecondsAgo: this.lastPluginSeen
        ? Math.round((Date.now() - this.lastPluginSeen) / 1000)
        : null,
      queuedCommands: this.queue.length,
      inFlightCommands: this.pending.size,
      stats: this.stats,
      ...this.pluginMeta,
    };
  }

  touchPlugin(meta) {
    this.lastPluginSeen = Date.now();
    if (meta && typeof meta === "object") {
      this.pluginMeta = { ...this.pluginMeta, ...meta };
    }
  }

  dispatch(action, args = {}, timeoutMs = 25000) {
    if (!this.isConnected()) {
      return Promise.reject(
        new Error(
          "Roblox Studio plugin is not connected. Open Roblox Studio, enable Allow HTTP Requests and click Connect in the Gemini Bridge plugin."
        )
      );
    }

    const id = crypto.randomUUID();
    const cmd = { id, action, args };
    this.stats.dispatched++;

    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        const qi = this.queue.findIndex((c) => c.id === id);
        if (qi >= 0) this.queue.splice(qi, 1);
        this.stats.timedOut++;
        reject(
          new Error(
            `Studio command '${action}' timed out after ${Math.round(timeoutMs / 1000)}s (Studio may be busy or the plugin lost connection).`
          )
        );
      }, timeoutMs);

      this.pending.set(id, { resolve, reject, timer, action });
      this.queue.push(cmd);
      this.flush();
    });
  }

  flush() {
    if (this.waiter && this.queue.length > 0) {
      const w = this.waiter;
      this.waiter = null;
      clearTimeout(w.timer);
      w.resolve(this.queue.splice(0, 10));
    }
  }

  /** Long-poll. Returns { promise, cancel }. Only one plugin waiter is kept alive. */
  poll(timeoutMs = POLL_HOLD_MS) {
    this.touchPlugin();

    if (this.waiter) {
      const old = this.waiter;
      this.waiter = null;
      clearTimeout(old.timer);
      old.resolve([]);
    }

    this.queue = this.queue.filter((c) => this.pending.has(c.id));
    if (this.queue.length > 0) {
      return { promise: Promise.resolve(this.queue.splice(0, 10)), cancel() {} };
    }

    let waiter;
    const promise = new Promise((resolve) => {
      waiter = {
        resolve,
        timer: setTimeout(() => {
          if (this.waiter === waiter) this.waiter = null;
          this.touchPlugin();
          resolve([]);
        }, timeoutMs),
      };
      this.waiter = waiter;
    });

    const cancel = () => {
      if (this.waiter === waiter) {
        this.waiter = null;
        clearTimeout(waiter.timer);
        waiter.resolve([]);
      }
    };
    return { promise, cancel };
  }

  /** Put commands back at the front if the poll response never reached the plugin. */
  requeue(commands) {
    const alive = commands.filter((c) => this.pending.has(c.id));
    if (alive.length > 0) {
      this.queue.unshift(...alive);
    }
  }

  complete(id, ok, result, error) {
    this.touchPlugin();
    const entry = this.pending.get(id);
    if (!entry) return false;
    clearTimeout(entry.timer);
    this.pending.delete(id);
    if (ok) {
      this.stats.completed++;
      entry.resolve(result);
    } else {
      this.stats.failed++;
      entry.reject(new Error(error || "Studio plugin execution failed"));
    }
    return true;
  }
}

const bridge = new StudioBridge();
const app = express();
app.disable("x-powered-by");
app.set("etag", false);
app.use(express.json({ limit: "25mb" }));

app.use((req, res, next) => {
  res.setHeader("Access-Control-Allow-Origin", "*");
  res.setHeader("Access-Control-Allow-Methods", "GET,POST,DELETE,OPTIONS");
  res.setHeader(
    "Access-Control-Allow-Headers",
    "Content-Type,Authorization,Mcp-Session-Id,Mcp-Protocol-Version,X-Bridge-Token"
  );
  res.setHeader("Access-Control-Expose-Headers", "Mcp-Session-Id");
  if (req.method === "OPTIONS") return res.status(204).end();
  next();
});

function tokenFrom(req) {
  const header =
    req.headers["x-bridge-token"] ||
    (req.headers.authorization?.startsWith("Bearer ") ? req.headers.authorization.slice(7) : "");
  return header || (typeof req.query.token === "string" ? req.query.token : "");
}

function checkAuth(req, res, next) {
  if (!BRIDGE_TOKEN || tokenFrom(req) === BRIDGE_TOKEN) return next();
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
  res.json({ ok: true, uptimeSeconds: Math.round(process.uptime()), ...bridge.getStatus() });
});

app.get("/plugin/poll", checkAuth, async (req, res) => {
  if (req.query.placeName || req.query.placeId) {
    bridge.touchPlugin({
      placeName: String(req.query.placeName ?? ""),
      placeId: String(req.query.placeId ?? ""),
    });
  }

  const { promise, cancel } = bridge.poll(POLL_HOLD_MS);
  let delivered = [];
  res.on("close", () => {
    if (!res.writableFinished) {
      cancel();
      if (delivered.length > 0) bridge.requeue(delivered);
    }
  });

  delivered = await promise;
  if (res.writableEnded || res.destroyed) {
    if (delivered.length > 0) bridge.requeue(delivered);
    return;
  }
  res.json({ commands: delivered });
});

app.post("/plugin/result", checkAuth, (req, res) => {
  const { id, ok, result, error } = req.body ?? {};
  if (!id) return res.status(400).json({ error: "Missing command id" });
  res.json({ acknowledged: bridge.complete(id, Boolean(ok), result, error) });
});

function mcpMethodNotAllowed(_req, res) {
  res.setHeader("Allow", "POST");
  res.status(405).json({
    jsonrpc: "2.0",
    error: { code: -32000, message: "Method not allowed. Use POST." },
    id: null,
  });
}

async function handleMcpPost(req, res) {
  if (REQUIRE_MCP_AUTH && BRIDGE_TOKEN && tokenFrom(req) !== BRIDGE_TOKEN) {
    return res.status(401).json({
      jsonrpc: "2.0",
      error: { code: -32001, message: "Unauthorized" },
      id: null,
    });
  }

  const server = new McpServer(
    { name: "roblox-studio-gemini-bridge", version: "1.2.0" },
    { instructions: INSTRUCTIONS }
  );
  registerStudioTools(server, bridge);

  const transport = new StreamableHTTPServerTransport({
    sessionIdGenerator: undefined,
    enableJsonResponse: true,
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

for (const route of ["/mcp", "/mcp/", "/"]) {
  app.post(route, handleMcpPost);
}
for (const route of ["/mcp", "/mcp/"]) {
  app.get(route, mcpMethodNotAllowed);
  app.delete(route, mcpMethodNotAllowed);
}

const httpServer = app.listen(PORT, () => {
  console.log(`roblox-gemini-bridge listening on port ${PORT}`);
});
httpServer.keepAliveTimeout = 65000;
httpServer.headersTimeout = 66000;
