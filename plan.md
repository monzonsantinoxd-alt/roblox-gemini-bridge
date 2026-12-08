# Plan Maestro: Roblox Studio ↔ Gemini Full-Access MCP Bridge (via Render)

## 1. Objetivo
Darle a **Gemini Web** acceso **total** a **Roblox Studio** mediante un servidor MCP público en **Render** (`https://<tu-app>.onrender.com/mcp`) y un **Plugin de Roblox Studio** que ejecuta comandos en vivo dentro del place abierto:

- **Ver el mapa y la cámara**: renderizado de vista cenital / vista de cámara por raycast en PNG real para que Gemini "vea" el mapa, más control total de cámara y consultas espaciales.
- **Generar y cargar fotos / texturas / íconos**: generación de imágenes en Render (IA / procedural / SVG→PNG) y carga instantánea en Studio vía `EditableImage` (sin esperar moderación ni gastar uploads), más soporte opcional de Open Cloud para subida permanente.
- **Generar y cargar Meshes 3D**: creación de geometría 3D desde cero o desde `.obj` vía `EditableMesh` en vivo, además de búsqueda e inserción directa desde el Creator Store / Toolbox.
- **Terreno, Iluminación, UI, Física y VFX**: control completo de `Terrain` (voxels/heightmaps), `Lighting`, `ScreenGui`/`BillboardGui`, `ParticleEmitter`, `Motor6D` y `Sound`.
- **Código y Playtest**: leer, crear, parchear y buscar scripts, ejecutar Luau arbitrario (`execute_luau`), leer consola (`Output`) y controlar playtests, todo con soporte de **Undo (`Ctrl+Z`)**.

```mermaid
flowchart LR
    G["Gemini Web\n(Conector MCP HTTPS)"] -- "Streamable HTTP MCP\nPOST /mcp" --> R["Render Web Service\n(Node.js + Express + MCP SDK\n+ Image/OBJ/Map Renderer)"]
    P["Roblox Studio Plugin\n(Luau + HttpService\n+ EditableMesh/EditableImage)"] -- "Long-Poll\nGET /plugin/poll" --> R
    P -- "Resultados / Capturas\nPOST /plugin/result" --> R
    R <-- "Opcional: Creator Store /\nOpen Cloud / Gen Imagen" --> EXT["APIs Externas\n(Roblox Catalog, Gen AI)"]
    P <-- "Acceso Total Studio API" --> S["Roblox Studio\n(Place Abierto)"]
```

---

## 2. Capacidades Completas (Tools MCP)

### A. Visión del Mapa y Cámara (para que Gemini vea lo que construye)
| Tool MCP | Qué hace |
|---|---|
| `capture_map_view` | Hace un muestreo por raycast desde la cámara actual o vista cenital (top-down) sobre el área pedida, envía la matriz de colores/alturas/materiales a Render y devuelve una **imagen PNG real** (content tipo `image` en MCP) para que Gemini vea el mapa. |
| `get_camera` / `set_camera` | Lee o mueve `workspace.CurrentCamera` (posición, `LookAt`, FOV) o enfoca una instancia específica. |
| `raycast` / `spatial_query` | Lanza raycasts o busca partes dentro de una caja/esfera (`GetPartBoundsInBox` / `InRadius`) para medir alturas del terreno y evitar objetos flotando o enterrados. |

### B. Fotos, Texturas e Imágenes (`EditableImage` + Generación)
| Tool MCP | Qué hace |
|---|---|
| `generate_and_load_image` | Genera una imagen (textura, foto, UI, cielo, logo) en el servidor Render (vía API de generación de imágenes / SVG / procedural), la decodifica a píxeles RGBA y la carga directo en Studio con `AssetService:CreateEditableImage` sobre un `Decal`, `Texture`, `MeshPart`, `ImageLabel` o `SurfaceGui`. |
| `load_image_from_url` | Descarga cualquier imagen (`.png`, `.jpg`, `.webp`) desde una URL en Render, la redimensiona si hace falta (máx. 1024×1024 para `EditableImage`) y la inyecta en Studio sin necesidad de subirla a Roblox. |
| `upload_asset_opencloud` | *(Opcional, si configurás `ROBLOX_OPEN_CLOUD_KEY`)* Sube una imagen o modelo permanentemente a tu cuenta de Roblox y devuelve el `rbxassetid://...` oficial. |

### C. Meshes 3D y Catálogo
| Tool MCP | Qué hace |
|---|---|
| `create_mesh_from_obj` | Recibe texto `.obj` (o lista de vértices, UVs, normales y triángulos), lo convierte en Render y construye un `MeshPart` real en Studio al instante usando `AssetService:CreateEditableMesh` + `CreateMeshPartAsync`. |
| `search_toolbox` | Busca modelos, meshes, audios, decals y plugins en el Creator Store público de Roblox por palabra clave. |
| `insert_asset` | Inserta en Studio cualquier `rbxassetid://` del Creator Store (`InsertService:LoadAsset` / `game:GetObjects`) y lo posiciona donde Gemini indique. |

### D. Construcción de Mundo, Terreno, UI y Efectos
| Tool MCP | Qué hace |
|---|---|
| `get_tree` / `inspect_instance` | Explora todo el árbol del juego (`Workspace`, `ReplicatedStorage`, `ServerScriptService`, `StarterGui`, `Lighting`, etc.) y lee propiedades, atributos y tags. |
| `create_instance` / `batch_create` | Crea instancias simples o jerarquías completas (ej. un edificio, un HUD completo, un rig con `Motor6D`, un `ParticleEmitter`) en una sola llamada. |
| `set_properties` / `delete_instance` / `clone_or_move` | Edita propiedades (`CFrame`, `Color`, `Material`, `Size`, atributos), clona, mueve o borra instancias. |
| `terrain_edit` | Operaciones completas de `workspace.Terrain`: `FillBlock`, `FillBall`, `FillCylinder`, `FillWedge`, `Clear`, o generación por heightmap/ruido (montañas, islas, caminos, agua). |
| `set_lighting` | Configura `Lighting`, `Atmosphere`, `Sky`, `BloomEffect`, `ColorCorrectionEffect`, `SunRaysEffect`. |

### E. Código, Luau Arbitrario y Playtest
| Tool MCP | Qué hace |
|---|---|
| `script_read` / `script_write` / `script_patch` / `script_search` | Lee, crea, sobrescribe, parchea líneas específicas y busca texto/regex en todos los `Script`, `LocalScript` y `ModuleScript` del juego. |
| `execute_luau` | Ejecuta cualquier código Luau directamente en Studio (`loadstring` + captura de `print`/`warn` + retorno de valores), envuelto en `ChangeHistoryService` para que puedas hacer `Ctrl+Z`. |
| `get_console_logs` | Devuelve los últimos mensajes del `Output` de Studio (`LogService.MessageOut`). |
| `studio_status` / `get_selection` | Verifica conexión, lugar abierto, instancias seleccionadas actualmente en Studio y memoria/FPS. |

---

## 3. Arquitectura del Proyecto
Directorio: `C:\Users\ppppp\.gemini\antigravity\scratch\roblox-gemini-bridge`

```text
roblox-gemini-bridge/
├── package.json                  # @modelcontextprotocol/sdk, express, zod, sharp/pngjs
├── render.yaml                   # Config para Render Web Service (Node.js)
├── .env.example                  # Variables: BRIDGE_TOKEN, GEMINI_API_KEY (opcional), ROBLOX_OPEN_CLOUD_KEY (opcional)
├── src/
│   ├── server.js                 # Express + MCP StreamableHTTP (/mcp) + cola Plugin (/plugin/poll, /plugin/result)
│   ├── tools.js                  # Registro completo de las ~20 tools MCP con validación Zod
│   ├── imageProcessor.js         # Generación de imágenes + conversión PNG/JPG/SVG -> RGBA buffer + render de mapa PNG
│   ├── objParser.js              # Parser .obj -> geometría compacta para EditableMesh
│   └── robloxCatalog.js          # Búsqueda en Creator Store API desde Render
└── plugin/
    └── GeminiBridge.server.lua   # Plugin todo-en-uno de Roblox Studio (UI dockable, poller, executors, EditableMesh/Image, raycast)
```

---

## 4. Cómo funciona la seguridad y el rendimiento
- **Autenticación (`BRIDGE_TOKEN`)**: El plugin y Render comparten un token secreto para que nadie más pueda enviar comandos a tu Studio.
- **Límites de Payload**:
  - `EditableImage` en Roblox Studio soporta hasta 1024×1024 px; para transferencias rápidas por HTTP sin trabar Studio, Render escala por defecto las imágenes generadas a 256×256 o 512×512 (configurable por parámetro) y las envía en Base64 comprimido o chunks.
  - `Undo / Redo`: Cada acción modificadora del plugin registra un waypoint en `ChangeHistoryService` (`TryBeginRecording` / `FinishRecording`).
- **Keep-Alive / Cold Start**: En Render Free, el Web Service se duerme tras 15 min sin tráfico; mientras el plugin de Studio esté conectado haciendo long-polling cada ~20s, el servidor se mantiene despierto automáticamente.

---

## 5. Pasos de Ejecución (cuando apruebes)
1. **Crear el Servidor MCP en Node.js (`src/*`, `package.json`, `render.yaml`)** e instalar dependencias (`@modelcontextprotocol/sdk`, `express`, `zod`, `pngjs`).
2. **Crear el Plugin completo (`plugin/GeminiBridge.server.lua`)** con UI, long-polling, `EditableMesh`, `EditableImage`, raycast mapper, terrain, scripts y `execute_luau`.
3. **Probar el servidor localmente** (healthcheck, parser `.obj`, procesador de imágenes y endpoints MCP).
4. **Subir a GitHub y desplegar en Render** usando tu API key (`rnd_bOdIZH...`) para obtener la URL final `https://<tu-app>.onrender.com/mcp`.
5. **Conectar**: Instalar el plugin en Roblox Studio (`Plugins Folder` + `Allow HTTP Requests`) y pegar la URL en Gemini Web → Conectores → `+ Personalizada`.

---

## 6. Puntos a confirmar antes de empezar
- **Generación de fotos con IA**: ¿Tenés una `GEMINI_API_KEY` (de Google AI Studio) para usar Imagen/Gemini Image Gen desde Render, o preferís que usemos un generador gratuito sin API key + generador SVG/procedural? (Podemos soportar ambos: usa `GEMINI_API_KEY` si está configurada, y fallback gratuito automático si no).
- **Nombre del repositorio en GitHub / Render**: ¿Querés que el repo se llame `roblox-gemini-bridge` en tu cuenta `monzonsantinoxd-alt`?
