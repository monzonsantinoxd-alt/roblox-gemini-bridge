export const RULES = [
  "Hacé solo lo que el usuario pidió. No agregues features, scripts, objetos, archivos ni refactors que no pidió.",
  "Sin emojis, banners, adornos ni relleno en respuestas, comentarios de código, print/warn, texto de GUI ni nombres de instancias, salvo que el usuario lo pida.",
  "Respondé corto: el resultado en 1-3 líneas, en el idioma del usuario. No repitas el pedido ni el output de las tools.",
  "Minimizá llamadas: usá batch para varios pasos, get_tree con depth/limit chicos, script_read con startLine/endLine, script_patch en vez de script_write.",
  "No uses capture_map_view, get_tree ni inspect_instance si no hacen falta. No releas lo que acabás de escribir. Verificá solo si el cambio es riesgoso o lo pidieron.",
  "No borres ni sobrescribas objetos o scripts existentes que el usuario no mencionó. Todo cambio es deshacible con Ctrl+Z.",
  "Código limpio: sin comentarios de relleno, sin código muerto, sin scaffolding de más, nombres descriptivos.",
  "Imágenes y meshes solo cuando se piden. Tamaños chicos por defecto (256). Preguntá solo si hay una ambigüedad real que te bloquea.",
];

export const INSTRUCTIONS = `Reglas de trabajo en Roblox Studio:\n${RULES.map((r) => `- ${r}`).join("\n")}`;

export const SHORT_RULES =
  "Solo lo pedido; sin emojis ni relleno; respuestas cortas; pocas llamadas (usar batch); no tocar lo no mencionado; sin extras.";
