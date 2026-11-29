// Build tests/Fixtures/search_html.json from the REAL search HTML page (trimmed but real
// renderer nodes). Reproducible: run again to refresh the shapes.
import fs from "node:fs";
import path from "node:path";

const UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";
const OUT = path.resolve("tests/Fixtures/search_html.json");

function extractJSONObject(text, marker) {
  const start = text.indexOf(marker);
  if (start < 0) return null;
  const open = text.indexOf("{", start + marker.length);
  let depth = 0, inString = false, escaped = false;
  for (let i = open; i < text.length; i++) {
    const ch = text[i];
    if (inString) { if (escaped) escaped = false; else if (ch === "\\") escaped = true; else if (ch === '"') inString = false; continue; }
    if (ch === '"') { inString = true; continue; }
    if (ch === "{") depth++;
    else if (ch === "}") { depth--; if (depth === 0) return JSON.parse(text.slice(open, i + 1)); }
  }
  return null;
}

function findAll(node, key, out = [], depth = 0) {
  if (!node || typeof node !== "object" || depth > 40) return out;
  if (Array.isArray(node)) { for (const v of node) findAll(v, key, out, depth + 1); return out; }
  if (node[key]) out.push(node[key]);
  for (const v of Object.values(node)) findAll(v, key, out, depth + 1);
  return out;
}

const html = await (await fetch("https://www.youtube.com/results?search_query=lofi&hl=en&gl=US", {
  headers: { "User-Agent": UA, "Accept-Language": "en-US,en;q=0.9", Cookie: "SOCS=CAI" },
})).text();
const data = extractJSONObject(html, "var ytInitialData = ");
if (!data) { console.error("no ytInitialData"); process.exit(1); }

const videos = findAll(data, "videoRenderer").slice(0, 3);
const shorts = findAll(data, "shortsLockupViewModel").slice(0, 3);
const lockups = findAll(data, "lockupViewModel").slice(0, 1);

function sanitize(node) {
  // Drop signed/absolute googlevideo urls and tracking blobs so nothing IP-bound is committed.
  const text = JSON.stringify(node, (key, value) => {
    if (typeof value === "string" && /googlevideo\.com|youtube\.com\/watch|ytimg\.com/.test(value)) return "https://example.invalid/media";
    if (["trackingParams", "clickTrackingParams", "loggingContext", "menuButton", "menu"].includes(key)) return undefined;
    return value;
  });
  return JSON.parse(text);
}

const payload = {
  __fixture: {
    source: "https://www.youtube.com/results?search_query=lofi (HTML ytInitialData)",
    captured: new Date().toISOString().slice(0, 10),
    note: "true renderer shapes from the HTML fallback path; ids/titles are real, media urls sanitized",
  },
  contents: {
    results: [
      ...videos.map((v) => ({ videoRenderer: sanitize(v) })),
      { reelShelfRenderer: { items: shorts.map((s) => ({ shortsLockupViewModel: sanitize(s) })) } },
      ...lockups.map((l) => ({ lockupViewModel: sanitize(l) })),
    ],
  },
};

fs.writeFileSync(OUT, JSON.stringify(payload, null, 1));
const plain = JSON.stringify(payload);
const ids = [...new Set([...plain.matchAll(/"videoId":"([A-Za-z0-9_-]{11})"/g)].map((m) => m[1]))];
const entityIds = [...new Set([...plain.matchAll(/"entityId":"shorts-shelf-item-([A-Za-z0-9_-]{11})"/g)].map((m) => m[1]))];
console.log(`written ${OUT} bytes=${fs.statSync(OUT).size}`);
console.log(`videoRenderer=${videos.length} shortsLockupViewModel=${shorts.length} lockupViewModel=${lockups.length}`);
console.log(`videoIds(${ids.length}): ${ids.join(",")}`);
console.log(`entityIds(${entityIds.length}): ${entityIds.join(",")}`);
console.log(`sanitized: googlevideo hits=${(plain.match(/googlevideo/g) || []).length} ytimg hits=${(plain.match(/ytimg/g) || []).length}`);
