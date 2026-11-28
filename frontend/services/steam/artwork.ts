import { ELibraryAssetType } from "millennium";
import * as appIds from "../../state/app-ids";
import { createStore } from "../../state/primitives";
import * as log from "../log";

// Art from Epic's catalog metadata, fetched here because Lua has no HTTP client
// and SetCustomArtworkForApp wants base64 anyway

// Bump the version to re-apply everything, e.g. after adding an asset type
const done = createStore<true>("epic-games:artwork-done:v2");

export function isDone(appName: string) {
  return done.get(appName) === true;
}
export const forget = done.remove;
export const forgetAll = done.clear;

// Steam draws icons at 16-32px; anything larger is bytes nobody sees
const ICON_SIZE = 256;

async function fetchBlob(url: string) {
  const response = await fetch(url);
  if (!response.ok) throw new Error(`${response.status} ${response.statusText}`);
  return response.blob();
}

// SetCustomArtworkForApp silently writes a broken asset when given a whole data: URL
function stripDataUrl(dataUrl: string) {
  return dataUrl.slice(dataUrl.indexOf(",") + 1);
}

async function fetchAsBase64(url: string) {
  const blob = await fetchBlob(url);
  const dataUrl = await new Promise<string>((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result as string);
    reader.onerror = () => reject(reader.error);
    reader.readAsDataURL(blob);
  });

  return {
    base64: stripDataUrl(dataUrl),
    type: blob.type === "image/png" ? "png" : "jpg",
  } as const;
}

// The 32-bit account id naming the userdata folder; only a hint for the backend
export function accountId() {
  const steamId = window.App?.m_CurrentUser?.strSteamID;
  if (!steamId) return undefined;

  try {
    // Low 32 bits, via BigInt since a SteamID64 exceeds a double's precision
    return Number(BigInt(steamId) & 0xffffffffn);
  } catch (e) {
    log.info("Could not read the current SteamID", e);
    return undefined;
  }
}

// Goes via a blob, since a cross-origin canvas is tainted
async function cropToIcon(url: string) {
  const bitmap = await createImageBitmap(await fetchBlob(url));

  try {
    const canvas = document.createElement("canvas");
    canvas.width = ICON_SIZE;
    canvas.height = ICON_SIZE;

    const context = canvas.getContext("2d");
    if (!context) throw new Error("no 2d context");

    // Centre crop, so 3:4 box art keeps its key art rather than squashing
    const side = Math.min(bitmap.width, bitmap.height);
    context.drawImage(
      bitmap,
      (bitmap.width - side) / 2,
      (bitmap.height - side) / 2,
      side,
      side,
      0,
      0,
      ICON_SIZE,
      ICON_SIZE,
    );

    return stripDataUrl(canvas.toDataURL("image/png"));
  } finally {
    bitmap.close();
  }
}

// Epic ships no icons, so one is cropped from box art and the backend writes it, as
// SetCustomArtworkForApp no longer takes Icon artwork
async function applyIcon(appId: number, game: EpicGame) {
  const source = game.art_portrait ?? game.art_hero;
  if (!source) return false;

  try {
    const base64 = await cropToIcon(source);
    // As strings: Millennium can wrap numbers past 2^31, and shortcut ids are
    const path = await backend.PlaceIcon(String(appId), String(accountId() ?? ""), base64);
    if (!path) return false;

    SteamClient.Apps.SetShortcutIcon(appId, path);
    return true;
  } catch (e) {
    log.info("Failed to apply an icon", { appName: game.app_name, error: String(e) });
    return false;
  }
}

// A 1×1 transparent PNG, so Steam draws an empty logo instead of the title as text
const BLANK_LOGO =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNgYGBgAAAABQABeqhXUAAAAABJRU5ErkJggg==";

// Games wearing our blank logo, so turning it off never clears one the user set
const blankLogos = createStore<true>("epic-games:blank-logos:v1");

// Steam keeps a jpg bit per asset type, then the png bits after Header's
function hasCustomLogo(appId: number) {
  const overview = appStore.GetAppOverviewByAppID(appId) as { custom_images_found?: number };
  const found = overview?.custom_images_found ?? 0;
  const { Logo, Header } = ELibraryAssetType;
  return (found & ((1 << Logo) | (1 << (Logo + Header + 1)))) !== 0;
}

async function setTitleHidden(appName: string, appId: number, hidden: boolean) {
  try {
    if (hidden && !hasCustomLogo(appId)) {
      await SteamClient.Apps.SetCustomArtworkForApp(
        appId,
        BLANK_LOGO,
        "png",
        ELibraryAssetType.Logo,
      );
      blankLogos.set(appName, true);
    } else if (!hidden && blankLogos.get(appName)) {
      await SteamClient.Apps.ClearCustomArtworkForApp(appId, ELibraryAssetType.Logo);
      blankLogos.remove(appName);
    }
  } catch (e) {
    log.info("Failed to change the logo", { appName, hidden, error: String(e) });
  }
}

export async function setTitlesHidden(hidden: boolean) {
  for (const [appName, appId] of Object.entries(appIds.getAll())) {
    await setTitleHidden(appName, appId, hidden);
  }
}

// Their files go with the shortcuts, so there's nothing left to take back
export const forgetBlankLogos = blankLogos.clear;

// Returns how many images landed; failures are per asset
export async function apply(appId: number, game: EpicGame) {
  // No Logo: Epic barely ships wordmarks, and Steam draws the title as text instead
  const assets: [string | null, ELibraryAssetType][] = [
    [game.art_portrait, ELibraryAssetType.Capsule],
    [game.art_hero, ELibraryAssetType.Hero],
    // Without a header the app page's is a grey placeholder
    [game.art_hero, ELibraryAssetType.Header],
  ];

  let applied = (await applyIcon(appId, game)) ? 1 : 0;

  for (const [url, assetType] of assets) {
    if (!url) continue;

    try {
      const { base64, type } = await fetchAsBase64(url);
      await SteamClient.Apps.SetCustomArtworkForApp(appId, base64, type, assetType);
      applied++;
    } catch (e) {
      log.info("Failed to apply artwork", { appName: game.app_name, assetType, error: e });
    }
  }

  // Only on a hit, so a game whose downloads all failed is retried next time
  if (applied > 0) done.set(game.app_name, true);

  return applied;
}
