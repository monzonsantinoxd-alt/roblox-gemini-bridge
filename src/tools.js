import { z } from "zod";
import {
  fetchImageFromUrl,
  generateImageFromPrompt,
  renderMapGridToPng,
} from "./imageProcessor.js";
import { parseObj } from "./objParser.js";
import { searchCreatorStore } from "./robloxCatalog.js";
import { SHORT_RULES } from "./rules.js";

const MAX_CHARS = 16000;

function prune(v) {
  if (v === null || v === undefined || v === "") return undefined;
  if (typeof v === "number") return Number.isInteger(v) ? v : Math.round(v * 1000) / 1000;
  if (Array.isArray(v)) {
    const a = v.map(prune).filter((x) => x !== undefined);
    return a.length ? a : undefined;
  }
  if (typeof v === "object") {
    const o = {};
    for (const [k, x] of Object.entries(v)) {
      const p = prune(x);
      if (p !== undefined) o[k] = p;
    }
    return Object.keys(o).length ? o : undefined;
  }
  return v;
}

function clip(text) {
  if (text.length <= MAX_CHARS) return text;
  return `${text.slice(0, MAX_CHARS)}\n[cortado: ${text.length - MAX_CHARS} chars mas, acotá la consulta]`;
}

function textResult(data) {
  const p = typeof data === "string" ? data : prune(data);
  const text = p === undefined ? "ok" : typeof p === "string" ? p : JSON.stringify(p);
  return { content: [{ type: "text", text: clip(text) }] };
}

function errorResult(err) {
  return {
    isError: true,
    content: [{ type: "text", text: `Error: ${err instanceof Error ? err.message : String(err)}` }],
  };
}

function formatTree(node, depth = 0, lines = []) {
  const extra = node.childCount ? ` +${node.childCount}` : node.truncated ? " ..." : "";
  lines.push(`${"  ".repeat(depth)}${node.name} [${node.className}]${extra}`);
  for (const c of node.children ?? []) formatTree(c, depth + 1, lines);
  return lines;
}

const LOG_TYPE = {
  MessageOutput: "out",
  MessageInfo: "info",
  MessageWarning: "warn",
  MessageError: "err",
};

const vec3 = z.array(z.number()).length(3);
const face = z.enum(["Top", "Bottom", "Front", "Back", "Left", "Right"]);

export function registerStudioTools(server, bridge) {
  const run = (action, args = {}, timeoutMs = 25000) => bridge.dispatch(action, args, timeoutMs);

  // Registers a tool whose handler returns data (formatted by textResult) or a ready MCP result.
  function tool(name, description, shape, handler) {
    server.tool(name, description, shape, async (args) => {
      try {
        const out = await handler(args);
        return out && out.content ? out : textResult(out);
      } catch (err) {
        return errorResult(err);
      }
    });
  }

  tool(
    "studio_status",
    `Estado del plugin, place, seleccion y camara. Reglas: ${SHORT_RULES}`,
    {},
    async () => {
      const status = bridge.getStatus();
      if (!status.pluginConnected) {
        return { pluginConnected: false, hint: "Abrí Studio, activá Allow HTTP Requests y tocá Connect en Gemini Bridge." };
      }
      const studio = await run("studio_status", {}, 10000);
      return { ...studio, rules: SHORT_RULES };
    }
  );

  tool(
    "capture_map_view",
    "Imagen PNG del mapa por raycast, desde la camara o cenital.",
    {
      mode: z.enum(["camera", "topdown"]).default("camera"),
      resolution: z.number().int().min(32).max(160).default(96),
      upscale: z.number().int().min(1).max(6).default(3).describe("Aumento del PNG; menos = menos tokens."),
      centerX: z.number().optional(),
      centerZ: z.number().optional(),
      rangeStuds: z.number().min(20).max(2000).default(200),
    },
    async (args) => {
      const res = await run("capture_map_view", args, 30000);
      const data = renderMapGridToPng(res.width, res.height, res.rgbBase64, args.upscale);
      const content = [{ type: "image", data, mimeType: "image/png" }];
      if (args.mode === "topdown" && res.bounds) {
        content.push({ type: "text", text: JSON.stringify(prune(res.bounds)) });
      }
      return { content };
    }
  );

  tool(
    "set_camera",
    "Mueve la camara de Studio (position+lookAt o focusPath).",
    {
      position: vec3.optional(),
      lookAt: vec3.optional(),
      focusPath: z.string().optional(),
      fov: z.number().min(10).max(120).optional(),
    },
    (args) => run("set_camera", args)
  );

  tool(
    "raycast",
    "Raycast en Workspace: punto, normal, material y parte golpeada.",
    {
      origin: vec3,
      direction: vec3.describe("Direccion con largo."),
      ignorePaths: z.array(z.string()).optional(),
    },
    (args) => run("raycast", args)
  );

  tool(
    "get_tree",
    "Jerarquia como texto indentado 'Nombre [Clase] +hijos'. Path = nombres unidos por puntos.",
    {
      path: z.string().default("game"),
      depth: z.number().int().min(1).max(8).default(2),
      limit: z.number().int().min(10).max(500).default(80),
    },
    async (args) => formatTree(await run("get_tree", args)).join("\n")
  );

  tool(
    "inspect_instance",
    "Propiedades comunes, atributos, tags e hijos de una instancia.",
    { path: z.string() },
    (args) => run("inspect_instance", args)
  );

  tool(
    "create_instance",
    "Crea una instancia o arbol (children). Valores: Vector3 [x,y,z], Color3 [r,g,b] 0-255, CFrame [x,y,z,rx,ry,rz], UDim2 [xs,xo,ys,yo], Enum 'Enum.Material.Neon'.",
    {
      className: z.string(),
      parentPath: z.string().default("Workspace"),
      name: z.string().optional(),
      properties: z.record(z.any()).optional(),
      attributes: z.record(z.any()).optional(),
      children: z.array(z.any()).optional().describe("Specs anidados {className,name,properties,attributes,children}."),
    },
    (args) => run("create_instance", args)
  );

  tool(
    "set_properties",
    "Cambia propiedades o atributos de una instancia.",
    {
      path: z.string(),
      properties: z.record(z.any()).optional(),
      attributes: z.record(z.any()).optional(),
    },
    (args) => run("set_properties", args)
  );

  tool("delete_instance", "Borra una instancia (con undo).", { path: z.string() }, (args) =>
    run("delete_instance", args)
  );

  tool(
    "clone_or_move",
    "Clona o mueve una instancia a otro padre.",
    {
      path: z.string(),
      newParentPath: z.string(),
      clone: z.boolean().default(false),
      newName: z.string().optional(),
      position: vec3.optional(),
    },
    (args) => run("clone_or_move", args)
  );

  tool(
    "terrain_edit",
    "Edita Terrain: fill_block, fill_ball, fill_cylinder, fill_wedge, clear, generate_heightmap.",
    {
      operation: z.enum(["fill_block", "fill_ball", "fill_cylinder", "fill_wedge", "clear", "generate_heightmap"]),
      material: z.string().default("Grass"),
      position: vec3.default([0, 0, 0]),
      size: vec3.default([64, 16, 64]),
      radius: z.number().default(16),
      height: z.number().default(16),
      amplitude: z.number().default(24),
      seed: z.number().default(42),
    },
    (args) => run("terrain_edit", args, 30000)
  );

  tool(
    "set_lighting",
    "Configura Lighting y efectos (Atmosphere, Bloom, ColorCorrection, Sky).",
    {
      lighting: z.record(z.any()).optional(),
      atmosphere: z.record(z.any()).optional(),
      bloom: z.record(z.any()).optional(),
      colorCorrection: z.record(z.any()).optional(),
      sky: z.record(z.any()).optional(),
    },
    (args) => run("set_lighting", args)
  );

  tool(
    "script_read",
    "Lee el codigo de un script. Usá startLine/endLine para no traer todo.",
    {
      path: z.string(),
      startLine: z.number().int().min(1).optional(),
      endLine: z.number().int().min(1).optional(),
    },
    async (args) => {
      const res = await run("script_read", { path: args.path });
      const lines = String(res.source ?? "").split("\n");
      const hasRange = args.startLine || args.endLine;
      const from = Math.max(1, args.startLine ?? 1);
      const to = Math.min(lines.length, args.endLine ?? lines.length);
      const body = lines.slice(from - 1, to).join("\n");
      const head = hasRange
        ? `${res.path} [${res.className}] lineas ${from}-${to}/${lines.length}`
        : `${res.path} [${res.className}] ${lines.length} lineas`;
      return `${head}\n${body}`;
    }
  );

  tool(
    "script_write",
    "Crea o sobrescribe un script completo. Para cambios chicos usá script_patch.",
    {
      path: z.string().optional(),
      parentPath: z.string().default("ServerScriptService"),
      name: z.string().optional(),
      className: z.enum(["Script", "LocalScript", "ModuleScript"]).default("Script"),
      source: z.string(),
    },
    (args) => run("script_write", args)
  );

  tool(
    "script_patch",
    "Reemplaza un fragmento exacto dentro de un script.",
    { path: z.string(), target: z.string(), replacement: z.string() },
    (args) => run("script_patch", args)
  );

  tool(
    "script_search",
    "Busca texto en todos los scripts; devuelve solo las rutas.",
    { query: z.string(), rootPath: z.string().default("game") },
    async (args) => {
      const res = await run("script_search", args);
      const list = (res.matches ?? []).map((m) => `${m.path} [${m.className}]`);
      return list.length ? list.join("\n") : "sin resultados";
    }
  );

  tool(
    "execute_luau",
    "Ejecuta Luau en Studio con acceso total (undo incluido). Devuelve print/warn y valores retornados.",
    {
      code: z.string(),
      timeoutSec: z.number().int().min(1).max(120).default(20),
      waypointName: z.string().default("Gemini Luau"),
    },
    async (args) => {
      const res = await run("execute_luau", args, (args.timeoutSec + 10) * 1000);
      const parts = [];
      if (res.logs?.length) parts.push(res.logs.join("\n"));
      const ret = prune(res.returned);
      if (ret !== undefined) parts.push(`=> ${JSON.stringify(ret)}`);
      return parts.length ? parts.join("\n") : "ok";
    }
  );

  tool(
    "get_console_logs",
    "Ultimos mensajes del Output de Studio.",
    {
      limit: z.number().int().min(1).max(200).default(20),
      clear: z.boolean().default(false),
    },
    async (args) => {
      const res = await run("get_console_logs", args);
      const lines = (res.logs ?? []).map((l) => `[${LOG_TYPE[l.type] ?? l.type}] ${l.message}`);
      return lines.length ? lines.join("\n") : "sin logs";
    }
  );

  tool(
    "generate_and_load_image",
    "Genera una imagen/textura desde texto y la carga en Studio via EditableImage. Sin targetPath crea un Part con Decal.",
    {
      prompt: z.string(),
      size: z.number().int().min(64).max(512).default(256),
      targetPath: z.string().optional(),
      face: face.default("Front"),
      name: z.string().default("GeneratedImage"),
      preview: z.boolean().default(false).describe("Devolver la imagen en la respuesta (gasta tokens)."),
    },
    async (args) => {
      const img = await generateImageFromPrompt(args.prompt, args.size);
      const res = await run(
        "load_editable_image",
        {
          width: img.width,
          height: img.height,
          rgbaBase64: img.rgbaBase64,
          targetPath: args.targetPath,
          face: args.face,
          name: args.name,
        },
        30000
      );
      const text = JSON.stringify(prune({ provider: img.provider, ...res }));
      const content = [];
      if (args.preview) content.push({ type: "image", data: img.previewPngBase64, mimeType: "image/png" });
      content.push({ type: "text", text });
      return { content };
    }
  );

  tool(
    "load_image_from_url",
    "Descarga un PNG/JPEG y lo carga en Studio via EditableImage.",
    {
      url: z.string().url(),
      size: z.number().int().min(64).max(512).default(256),
      targetPath: z.string().optional(),
      face: face.default("Front"),
      name: z.string().default("LoadedImage"),
    },
    async (args) => {
      const img = await fetchImageFromUrl(args.url, args.size);
      return run(
        "load_editable_image",
        {
          width: img.width,
          height: img.height,
          rgbaBase64: img.rgbaBase64,
          targetPath: args.targetPath,
          face: args.face,
          name: args.name,
        },
        30000
      );
    }
  );

  tool(
    "create_mesh_from_obj",
    "Crea un MeshPart desde texto .obj (objText) o URL (objUrl) usando EditableMesh.",
    {
      objText: z.string().optional(),
      objUrl: z.string().url().optional(),
      name: z.string().default("GeneratedMesh"),
      parentPath: z.string().default("Workspace"),
      position: vec3.default([0, 5, 0]),
      scale: z.number().default(1),
      color: vec3.optional(),
      material: z.string().optional(),
    },
    async (args) => {
      let raw = args.objText;
      if (!raw && args.objUrl) {
        const res = await fetch(args.objUrl, { signal: AbortSignal.timeout(15000) });
        if (!res.ok) throw new Error(`No se pudo bajar el OBJ (${res.status})`);
        raw = await res.text();
      }
      if (!raw) throw new Error("Falta objText u objUrl");
      const parsed = parseObj(raw, args.scale);
      const res = await run(
        "create_editable_mesh",
        {
          ...parsed,
          name: args.name,
          parentPath: args.parentPath,
          position: args.position,
          color: args.color,
          material: args.material,
        },
        30000
      );
      return { ...res, tris: parsed.stats.triangleCount };
    }
  );

  tool(
    "search_toolbox",
    "Busca en el Creator Store (Model, Audio, MeshPart, Decal, Plugin).",
    {
      query: z.string(),
      assetType: z.enum(["Model", "Audio", "MeshPart", "Decal", "Plugin"]).default("Model"),
      limit: z.number().int().min(1).max(20).default(5),
    },
    async (args) => {
      const results = await searchCreatorStore(args.query, args.assetType, args.limit);
      return results.length
        ? results.map((r) => `${r.id} | ${r.name ?? "?"} | ${r.creator ?? "?"}`).join("\n")
        : "sin resultados";
    }
  );

  tool(
    "insert_asset",
    "Inserta un asset del Creator Store por ID.",
    {
      assetId: z.number().int().positive(),
      parentPath: z.string().default("Workspace"),
      position: vec3.optional(),
      name: z.string().optional(),
    },
    (args) => run("insert_asset", args, 30000)
  );

  tool(
    "batch",
    "Varias acciones de Studio en UNA llamada. Cada paso {action,args} usa los args de la tool equivalente.",
    {
      steps: z
        .array(
          z.object({
            action: z.enum([
              "set_camera",
              "raycast",
              "get_tree",
              "inspect_instance",
              "create_instance",
              "set_properties",
              "delete_instance",
              "clone_or_move",
              "terrain_edit",
              "set_lighting",
              "script_read",
              "script_write",
              "script_patch",
              "script_search",
              "execute_luau",
              "get_console_logs",
              "insert_asset",
            ]),
            args: z.record(z.any()).default({}),
          })
        )
        .min(1)
        .max(40),
      stopOnError: z.boolean().default(true),
    },
    async (args) => {
      const res = await run("batch", args, 45000);
      return (res.results ?? []).map((r) => (r.ok ? (prune(r.result) ?? "ok") : { error: r.error }));
    }
  );
}
