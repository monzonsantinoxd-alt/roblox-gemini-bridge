const ASSET_TYPE_MAP = {
  Model: 10,
  Audio: 3,
  MeshPart: 40,
  Decal: 13,
  Plugin: 38,
};

/**
 * Searches Roblox Creator Store public toolbox endpoints.
 */
export async function searchCreatorStore(query, assetType = "Model", limit = 10) {
  const typeId = ASSET_TYPE_MAP[assetType] ?? 10;
  const url = `https://apis.roblox.com/toolbox-service/v1/marketplace/${typeId}?keyword=${encodeURIComponent(
    query
  )}&num=${Math.min(25, Math.max(1, limit))}`;

  const res = await fetch(url, {
    headers: { Accept: "application/json" },
    signal: AbortSignal.timeout(15000),
  });

  if (!res.ok) {
    throw new Error(`Toolbox search failed (${res.status})`);
  }

  const data = await res.json();
  const ids = (data.data ?? []).map((item) => item.id).filter(Boolean);
  if (ids.length === 0) return [];

  const detailsUrl = `https://apis.roblox.com/toolbox-service/v1/items/details?assetIds=${ids.join(",")}`;
  const detailsRes = await fetch(detailsUrl, {
    headers: { Accept: "application/json" },
    signal: AbortSignal.timeout(15000),
  });

  if (!detailsRes.ok) {
    return ids.map((id) => ({ id, assetType }));
  }

  const details = await detailsRes.json();
  return (details.data ?? []).map((entry) => ({
    id: entry.asset?.id,
    name: entry.asset?.name,
    description: entry.asset?.description?.slice(0, 160) ?? "",
    creator: entry.creator?.name ?? "Unknown",
    verified: Boolean(entry.creator?.isVerifiedCreator),
    assetType,
  }));
}
