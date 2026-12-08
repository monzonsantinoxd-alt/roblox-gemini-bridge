import { z } from "zod";
import {
  fetchImageFromUrl,
  generateImageFromPrompt,
  renderMapGridToPng,
} from "./imageProcessor.js";
import { parseObj } from "./objParser.js";
import { searchCreatorStore } from "./robloxCatalog.js";

function textResult(data) {
  return {
    content: [
      {
        type: "text",
        text: typeof data === "string" ? data : JSON.stringify(data, null, 2),
      },
    ],
  };
}

function errorResult(err) {
  return {
    isError: true,
    content: [
      {
        type: "text",
        text: `Error: ${err instanceof Error ? err.message : String(err)}`,
      },
    ],
  };
}

export function registerStudioTools(server, bridge) {
  async function runStudio(action, args = {}, timeoutMs = 25000) {
    return bridge.dispatch(action, args, timeoutMs);
  }

  server.tool(
    "studio_status",
    "Check whether the Roblox Studio plugin is connected, get place name/ID, current selection, and camera info.",
    {},
    async () => {
      try {
        const status = bridge.getStatus();
        if (!status.pluginConnected) {
          return textResult({
            ...status,
            hint: "Open Roblox Studio, enable Allow HTTP Requests, and click Connect in the Gemini Bridge plugin.",
          });
        }
        const studio = await runStudio("studio_status", {}, 10000);
        return textResult({ ...status, studio });
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "capture_map_view",
    "Render a real PNG image of the Roblox Studio map (camera perspective or top-down overhead view) via raycast sampling so you can visually inspect what is built.",
    {
      mode: z.enum(["camera", "topdown"]).default("camera").describe("Render from current camera or overhead top-down."),
      resolution: z.number().int().min(32).max(160).default(96).describe("Sample grid width/height (96 -> 384x384 PNG)."),
      centerX: z.number().optional().describe("Top-down center X stud coordinate."),
      centerZ: z.number().optional().describe("Top-down center Z stud coordinate."),
      rangeStuds: z.number().min(20).max(2000).default(200).describe("Top-down area width/depth in studs."),
    },
    async (args) => {
      try {
        const res = await runStudio("capture_map_view", args, 30000);
        const pngBase64 = renderMapGridToPng(res.width, res.height, res.rgbBase64, 4);
        return {
          content: [
            { type: "image", data: pngBase64, mimeType: "image/png" },
            {
              type: "text",
              text: JSON.stringify({
                mode: args.mode,
                resolution: `${res.width}x${res.height}`,
                camera: res.camera,
                bounds: res.bounds,
              }),
            },
          ],
        };
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "set_camera",
    "Move and aim the Roblox Studio CurrentCamera to a position/lookAt or focus on a specific instance path.",
    {
      position: z.array(z.number()).length(3).optional().describe("[x, y, z] camera position."),
      lookAt: z.array(z.number()).length(3).optional().describe("[x, y, z] target point to look at."),
      focusPath: z.string().optional().describe("Instance path (e.g. 'Workspace.SpawnLocation') to frame."),
      fov: z.number().min(10).max(120).optional().describe("Field of view in degrees."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("set_camera", args));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "raycast",
    "Perform a raycast in Roblox Workspace to find exact ground height, hit part, normal, and material.",
    {
      origin: z.array(z.number()).length(3).describe("[x, y, z] ray origin."),
      direction: z.array(z.number()).length(3).describe("[dx, dy, dz] ray direction & length."),
      ignorePaths: z.array(z.string()).optional().describe("Instance paths to exclude from raycast."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("raycast", args));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "get_tree",
    "List the Roblox Studio game hierarchy starting at a path (default 'game').",
    {
      path: z.string().default("game").describe("Root path like 'game', 'Workspace', 'ReplicatedStorage', 'StarterGui'."),
      depth: z.number().int().min(1).max(8).default(3).describe("Max traversal depth."),
      limit: z.number().int().min(10).max(500).default(200).describe("Max nodes to return."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("get_tree", args));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "inspect_instance",
    "Inspect full properties, attributes, tags, and children summary of any Roblox instance.",
    {
      path: z.string().describe("Dot-separated path, e.g. 'Workspace.Baseplate' or 'StarterGui.MainHUD'."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("inspect_instance", args));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "create_instance",
    "Create any Roblox Instance (or nested tree of instances) with properties, attributes, and automatic Undo waypoint.",
    {
      className: z.string().describe("Roblox ClassName, e.g. 'Part', 'Model', 'Folder', 'ScreenGui', 'PointLight', 'ParticleEmitter'."),
      parentPath: z.string().default("Workspace").describe("Parent instance path."),
      name: z.string().optional().describe("Instance Name."),
      properties: z.record(z.any()).optional().describe("Properties map (supports Vector3 [x,y,z], Color3 [r,g,b] 0-255, CFrame [x,y,z,rx,ry,rz], UDim2 [xs,xo,ys,yo], Enum 'Enum.Material.Neon')."),
      attributes: z.record(z.any()).optional().describe("Custom attributes to set."),
      children: z.array(z.any()).optional().describe("Optional nested child specs with { className, name, properties, attributes, children }."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("create_instance", args));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "set_properties",
    "Modify properties or attributes on an existing Roblox instance.",
    {
      path: z.string().describe("Target instance path."),
      properties: z.record(z.any()).optional().describe("Properties to update."),
      attributes: z.record(z.any()).optional().describe("Attributes to set."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("set_properties", args));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "delete_instance",
    "Delete an instance from Roblox Studio (with Undo support).",
    {
      path: z.string().describe("Instance path to destroy."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("delete_instance", args));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "clone_or_move",
    "Clone or move an existing instance to a new parent and optional new name/CFrame.",
    {
      path: z.string().describe("Source instance path."),
      newParentPath: z.string().describe("Destination parent path."),
      clone: z.boolean().default(false).describe("True to clone, false to move."),
      newName: z.string().optional().describe("Optional new name."),
      position: z.array(z.number()).length(3).optional().describe("Optional [x,y,z] position after move/clone."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("clone_or_move", args));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "terrain_edit",
    "Edit Workspace.Terrain using Roblox Voxel operations (fill_block, fill_ball, fill_cylinder, fill_wedge, clear, generate_heightmap).",
    {
      operation: z.enum(["fill_block", "fill_ball", "fill_cylinder", "fill_wedge", "clear", "generate_heightmap"]),
      material: z.string().default("Grass").describe("Terrain Enum.Material name (Grass, Rock, Sand, Water, Snow, Mud, Slate, Concrete, Air)."),
      position: z.array(z.number()).length(3).default([0, 0, 0]).describe("Center [x, y, z]."),
      size: z.array(z.number()).length(3).default([64, 16, 64]).describe("[sx, sy, sz] for block/wedge/heightmap."),
      radius: z.number().default(16).describe("Radius for ball/cylinder."),
      height: z.number().default(16).describe("Height for cylinder."),
      amplitude: z.number().default(24).describe("Max hill height for generate_heightmap."),
      seed: z.number().default(42).describe("Noise seed for generate_heightmap."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("terrain_edit", args, 30000));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "set_lighting",
    "Configure Roblox Lighting properties and post-processing effects (Atmosphere, Sky, Bloom, ColorCorrection, SunRays).",
    {
      lighting: z.record(z.any()).optional().describe("Properties on game.Lighting (ClockTime, Brightness, Ambient, FogEnd, etc.)."),
      atmosphere: z.record(z.any()).optional().describe("Properties for Lighting.Atmosphere (creates if missing)."),
      bloom: z.record(z.any()).optional().describe("Properties for Lighting.Bloom."),
      colorCorrection: z.record(z.any()).optional().describe("Properties for Lighting.ColorCorrection."),
      sky: z.record(z.any()).optional().describe("Properties for Lighting.Sky."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("set_lighting", args));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "script_read",
    "Read the full Luau source code of a Script, LocalScript, or ModuleScript.",
    {
      path: z.string().describe("Path to the script."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("script_read", args));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "script_write",
    "Create or overwrite a Script, LocalScript, or ModuleScript with full Luau source.",
    {
      path: z.string().optional().describe("Existing script path to overwrite."),
      parentPath: z.string().default("ServerScriptService").describe("Parent path when creating a new script."),
      name: z.string().optional().describe("Script name when creating."),
      className: z.enum(["Script", "LocalScript", "ModuleScript"]).default("Script"),
      source: z.string().describe("Full Luau source code."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("script_write", args));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "script_patch",
    "Replace an exact snippet inside an existing script without rewriting the whole file.",
    {
      path: z.string().describe("Path to the script."),
      target: z.string().describe("Exact text to find in script.Source."),
      replacement: z.string().describe("Replacement text."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("script_patch", args));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "script_search",
    "Search for text or Lua pattern across all scripts in the Roblox place.",
    {
      query: z.string().describe("Substring or pattern to search."),
      rootPath: z.string().default("game").describe("Root to search under."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("script_search", args));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "execute_luau",
    "Execute arbitrary Luau code directly inside Roblox Studio with full API access, capturing print/warn output and return values.",
    {
      code: z.string().describe("Luau code to run in Studio."),
      waypointName: z.string().default("Gemini Luau Execution").describe("Undo history label."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("execute_luau", args, 30000));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "get_console_logs",
    "Read recent Roblox Studio Output console messages (print, warn, error).",
    {
      limit: z.number().int().min(1).max(200).default(50),
      clear: z.boolean().default(false).describe("Clear the plugin log buffer after reading."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("get_console_logs", args));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "generate_and_load_image",
    "Generate an image/texture/photo from a text prompt and load it directly into Roblox Studio via EditableImage (no upload wait). Can apply to a Decal, Texture, MeshPart, ImageLabel, ImageButton, or create a new Part+Decal.",
    {
      prompt: z.string().describe("Visual description of the image/texture/photo to generate."),
      size: z.number().int().min(64).max(512).default(256).describe("Square pixel resolution (64-512)."),
      targetPath: z.string().optional().describe("Existing Decal, Texture, MeshPart, ImageLabel, ImageButton, or Part to apply onto. If omitted, creates a new Part with a Decal in Workspace."),
      face: z.enum(["Top", "Bottom", "Front", "Back", "Left", "Right"]).default("Front").describe("Face when creating/updating a Decal or Texture."),
      name: z.string().default("GeneratedImage").describe("Name for newly created Part/Decal."),
    },
    async (args) => {
      try {
        const img = await generateImageFromPrompt(args.prompt, args.size);
        const studioRes = await runStudio(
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
        return {
          content: [
            { type: "image", data: img.previewPngBase64, mimeType: "image/png" },
            {
              type: "text",
              text: JSON.stringify({ provider: img.provider, ...studioRes }, null, 2),
            },
          ],
        };
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "load_image_from_url",
    "Download a PNG/JPEG image from a URL and load it directly into Roblox Studio via EditableImage.",
    {
      url: z.string().url().describe("Public PNG/JPEG image URL."),
      size: z.number().int().min(64).max(512).default(256).describe("Target square size."),
      targetPath: z.string().optional().describe("Target instance path, or omit to spawn a new Part+Decal."),
      face: z.enum(["Top", "Bottom", "Front", "Back", "Left", "Right"]).default("Front"),
      name: z.string().default("LoadedImage"),
    },
    async (args) => {
      try {
        const img = await fetchImageFromUrl(args.url, args.size);
        const studioRes = await runStudio(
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
        return textResult(studioRes);
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "create_mesh_from_obj",
    "Build a 3D MeshPart directly inside Roblox Studio from Wavefront .obj text (or an .obj URL) using EditableMesh.",
    {
      objText: z.string().optional().describe("Raw Wavefront .obj content (v, vt, vn, f lines)."),
      objUrl: z.string().url().optional().describe("URL to a .obj file if not passing objText."),
      name: z.string().default("GeneratedMesh").describe("Name of the created MeshPart."),
      parentPath: z.string().default("Workspace").describe("Parent path in Studio."),
      position: z.array(z.number()).length(3).default([0, 5, 0]).describe("Spawn [x, y, z] position."),
      scale: z.number().default(1).describe("Uniform scale multiplier."),
      color: z.array(z.number()).length(3).optional().describe("Optional [r, g, b] 0-255 color."),
      material: z.string().optional().describe("Optional Material name, e.g. 'SmoothPlastic', 'Metal'."),
    },
    async (args) => {
      try {
        let rawObj = args.objText;
        if (!rawObj && args.objUrl) {
          const res = await fetch(args.objUrl, { signal: AbortSignal.timeout(15000) });
          if (!res.ok) throw new Error(`Failed to fetch OBJ (${res.status})`);
          rawObj = await res.text();
        }
        if (!rawObj) {
          throw new Error("Provide either objText or objUrl");
        }
        const parsed = parseObj(rawObj, args.scale);
        const studioRes = await runStudio(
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
        return textResult({ stats: parsed.stats, ...studioRes });
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "search_toolbox",
    "Search the Roblox Creator Store for models, meshes, audio SFX/music, decals, or plugins.",
    {
      query: z.string().describe("Search keywords."),
      assetType: z.enum(["Model", "Audio", "MeshPart", "Decal", "Plugin"]).default("Model"),
      limit: z.number().int().min(1).max(20).default(8),
    },
    async (args) => {
      try {
        const results = await searchCreatorStore(args.query, args.assetType, args.limit);
        return textResult(results);
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "insert_asset",
    "Insert a Roblox Creator Store asset by ID into Studio (Model, Mesh, Decal, Sound, etc.).",
    {
      assetId: z.number().int().positive().describe("Numeric Roblox Asset ID."),
      parentPath: z.string().default("Workspace"),
      position: z.array(z.number()).length(3).optional().describe("Optional [x, y, z] position for inserted models/parts."),
      name: z.string().optional(),
    },
    async (args) => {
      try {
        return textResult(await runStudio("insert_asset", args, 30000));
      } catch (err) {
        return errorResult(err);
      }
    }
  );

  server.tool(
    "batch",
    "Run several Studio actions in ONE round trip (much faster than separate calls). Steps run in order inside Studio; each step is { action, args } using the same args as the matching individual tool.",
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
      stopOnError: z.boolean().default(true).describe("Stop at the first failing step."),
    },
    async (args) => {
      try {
        return textResult(await runStudio("batch", args, 45000));
      } catch (err) {
        return errorResult(err);
      }
    }
  );
}
