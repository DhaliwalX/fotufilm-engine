import { runtimeAssetUrl } from "./runtime-assets.js";
const assetUrl = (name) =>
  runtimeAssetUrl(
    name,
    import.meta.env.BASE_URL,
    globalThis.location.href,
    typeof __FOTUFILM_RUNTIME_REVISION__ === "string"
      ? __FOTUFILM_RUNTIME_REVISION__
      : "",
  );

export async function loadStockIndex() {
  const [response, mediaResponse, catalogueResponse] = await Promise.all([
    fetch(assetUrl("packs/index.json")),
    fetch(assetUrl("packs/media.json")),
    fetch(assetUrl("profile/catalogue.json")),
  ]);
  if (
    !response.ok ||
    !response.headers.get("content-type")?.includes("application/json")
  ) {
    throw new Error("The film library could not be loaded.");
  }
  if (!mediaResponse.ok)
    throw new Error(
      "Output media could not be loaded. Rebuild the browser packs.",
    );
  if (!catalogueResponse.ok)
    throw new Error("The film settings catalogue could not be loaded.");
  const [index, media, catalogue] = await Promise.all([
    response.json(),
    mediaResponse.json(),
    catalogueResponse.json(),
  ]);
  if (
    !Array.isArray(index) ||
    !index.length ||
    index.some((s) => !s.id || !s.name || !/^[a-z0-9_-]+$/i.test(s.id))
  )
    throw new Error("Invalid film library.");
  const slimMedium = (choice) => {
    const out = { id: choice.id, name: choice.name };
    if (choice.detail) out.detail = choice.detail;
    if (Array.isArray(choice.screenConversions)) {
      out.screenConversions = choice.screenConversions.map((c) => ({
        id: c.id,
        name: c.name,
        ...(c.detail ? { detail: c.detail } : {}),
      }));
    }
    return out;
  };
  return index.map((stock) => {
    if (!Array.isArray(catalogue[stock.id]?.available))
      throw new Error("Invalid film settings catalogue.");
    const entry = media.find((item) => item.id === stock.id);
    if (!entry || !Array.isArray(entry.choices) || !entry.choices.length)
      throw new Error("Invalid output-medium catalog.");
    return {
      ...stock,
      profile: catalogue[stock.id],
      available: catalogue[stock.id]?.available || [],
      nativeFormat: catalogue[stock.id]?.nativeFormat,
      readsNegative: catalogue[stock.id].readsNegative === true,
      media: entry.choices.map(slimMedium),
      defaultMedium: entry.default,
      // The browser's base pack is built on the film's own medium.
      filmMedium: entry.default,
    };
  });
}
