/**
 * Parses Wavefront .obj text into compact indexed geometry for Roblox EditableMesh.
 * Triangulates quads/n-gons via fan triangulation and normalizes vertex indices.
 */
export function parseObj(objText, scale = 1) {
  const rawPositions = [];
  const rawUvs = [];
  const rawNormals = [];

  const vertices = [];
  const uvs = [];
  const normals = [];
  const triangles = [];
  const vertexMap = new Map();

  const lines = objText.split(/\r?\n/);
  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line || line.startsWith("#")) continue;

    const parts = line.split(/\s+/);
    const type = parts[0];

    if (type === "v" && parts.length >= 4) {
      rawPositions.push([
        parseFloat(parts[1]) * scale,
        parseFloat(parts[2]) * scale,
        parseFloat(parts[3]) * scale,
      ]);
    } else if (type === "vt" && parts.length >= 3) {
      rawUvs.push([parseFloat(parts[1]), 1 - parseFloat(parts[2])]);
    } else if (type === "vn" && parts.length >= 4) {
      rawNormals.push([
        parseFloat(parts[1]),
        parseFloat(parts[2]),
        parseFloat(parts[3]),
      ]);
    } else if (type === "f" && parts.length >= 4) {
      const faceIndices = [];
      for (let i = 1; i < parts.length; i++) {
        const token = parts[i];
        let idx = vertexMap.get(token);
        if (idx === undefined) {
          const [vStr, vtStr, vnStr] = token.split("/");
          const vIdx = resolveIndex(vStr, rawPositions.length);
          const vtIdx = vtStr ? resolveIndex(vtStr, rawUvs.length) : -1;
          const vnIdx = vnStr ? resolveIndex(vnStr, rawNormals.length) : -1;

          const pos = rawPositions[vIdx] ?? [0, 0, 0];
          const uv = vtIdx >= 0 ? rawUvs[vtIdx] ?? [0, 0] : [0, 0];
          const norm = vnIdx >= 0 ? rawNormals[vnIdx] ?? [0, 1, 0] : [0, 1, 0];

          idx = vertices.length;
          vertices.push(pos);
          uvs.push(uv);
          normals.push(norm);
          vertexMap.set(token, idx);
        }
        faceIndices.push(idx);
      }

      for (let i = 1; i + 1 < faceIndices.length; i++) {
        triangles.push([faceIndices[0], faceIndices[i], faceIndices[i + 1]]);
      }
    }
  }

  if (vertices.length === 0 || triangles.length === 0) {
    throw new Error("OBJ contains no valid vertices or faces");
  }

  return {
    vertices,
    uvs,
    normals,
    triangles,
    stats: {
      vertexCount: vertices.length,
      triangleCount: triangles.length,
    },
  };
}

function resolveIndex(str, length) {
  const n = parseInt(str, 10);
  if (Number.isNaN(n)) return -1;
  return n < 0 ? length + n : n - 1;
}
