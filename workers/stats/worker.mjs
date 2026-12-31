// Vamp site counters: aggregate page views + download clicks, plus GitHub
// download counts. No cookies, no IP addresses, no identifiers are stored.
const ALLOWED_ORIGINS = new Set(["https://thevamp.app", "https://www.thevamp.app"]);

const PRODUCTS = {
  "vamp-mini-host-dmg": ["Mesutcydev/vamp-suite", /^(?:VampSync|VampMiniHost)-macOS-.+-build-\d+-(?:adhoc|notarized)\.dmg$/],
  "vamp-control-macos": ["Mesutcydev/vamp-suite", /^VampControl-macOS-.+-build-\d+-(?:adhoc|notarized)\.(?:zip|dmg)$/],
  "vamp-control-ios": ["Mesutcydev/vamp-suite", /^VampControl-iOS-.+-build-\d+-altstore-unsigned(?:-r\d+)?\.ipa$/],
  "vamp-assistant-macos": ["Mesutcydev/vamp-assistant", /^Vamp-Assistant-.+-build-\d+-preview\.dmg$/],
  "vamp-companion-macos": ["Mesutcydev/vamp-companion", /^Vamp-Companion-.+-build-\d+-notarized\.dmg$/],
};

const json = (data, status = 200, origin = null) => new Response(JSON.stringify(data), {
  status,
  headers: {
    "content-type": "application/json; charset=utf-8",
    "cache-control": "no-store",
    "x-content-type-options": "nosniff",
    ...(origin && ALLOWED_ORIGINS.has(origin) ? { "access-control-allow-origin": origin, vary: "Origin" } : {}),
  },
});

const enc = new TextEncoder();
const shaHex = async (value) => [...new Uint8Array(await crypto.subtle.digest("SHA-256", enc.encode(value)))].map((b) => b.toString(16).padStart(2, "0")).join("");
async function timingSafeEqual(a, b) {
  const [x, y] = await Promise.all([shaHex(a), shaHex(b)]);
  let diff = 0;
  for (let i = 0; i < x.length; i++) diff |= x.charCodeAt(i) ^ y.charCodeAt(i);
  return diff === 0;
}

const today = () => new Date().toISOString().slice(0, 10);

async function bump(env, ...parts) {
  const key = parts.join(":");
  const value = parseInt((await env.VAMP_STATS.get(key)) ?? "0", 10) + 1;
  await env.VAMP_STATS.put(key, String(value));
  return value;
}

async function handlePing(request, env) {
  const origin = request.headers.get("origin");
  if (origin && !ALLOWED_ORIGINS.has(origin)) return new Response(null, { status: 403 });
  if (request.method === "OPTIONS") {
    return new Response(null, {
      status: 204,
      headers: {
        ...(origin && ALLOWED_ORIGINS.has(origin) ? { "access-control-allow-origin": origin, vary: "Origin" } : {}),
        "access-control-allow-methods": "POST",
        "x-content-type-options": "nosniff",
      },
    });
  }
  if (request.method !== "POST") return new Response(null, { status: 405 });
  // sendBeacon always sends Origin on cross-origin posts; same-origin probes may omit it.
  if (origin && !ALLOWED_ORIGINS.has(origin)) return new Response(null, { status: 403 });
  let body;
  try {
    const text = await request.text();
    if (text.length > 512) return new Response(null, { status: 413 });
    body = JSON.parse(text);
  } catch {
    return new Response(null, { status: 400 });
  }
  const type = body?.type;
  const id = body?.id;
  if (type === "view") {
    await bump(env, "v", "total");
    await bump(env, "v", today());
  } else if (type === "download" && typeof id === "string" && Object.hasOwn(PRODUCTS, id)) {
    await bump(env, "d", id, "total");
    await bump(env, "d", id, today());
  } else {
    return new Response(null, { status: 400 });
  }
  return json({ ok: true }, 200, origin);
}

async function fetchCounts(env) {
  const cacheKey = "gh:counts:v1";
  const cached = await env.VAMP_STATS.get(cacheKey, "json");
  if (cached && Date.now() - cached.fetchedAt < 10 * 60 * 1000) return cached;

  const byRepo = new Map();
  for (const key of Object.keys(PRODUCTS)) {
    const [repo] = PRODUCTS[key];
    if (!byRepo.has(repo)) byRepo.set(repo, []);
    byRepo.get(repo).push(key);
  }

  const counts = {};
  for (const [repo, keys] of byRepo) {
    try {
      const response = await fetch(`https://api.github.com/repos/${repo}/releases?per_page=100`, {
        headers: {
          accept: "application/vnd.github+json",
          "user-agent": "vamp-stats",
          ...(env.GITHUB_TOKEN ? { authorization: `Bearer ${env.GITHUB_TOKEN}` } : {}),
        },
        signal: AbortSignal.timeout(5000),
      });
      if (!response.ok) throw new Error(`github ${response.status}`);
      const releases = await response.json();
      for (const key of keys) {
        const [, pattern] = PRODUCTS[key];
        let latest = 0, latestAt = "", total = 0;
        for (const release of releases) {
          if (release.draft || release.prerelease) continue;
          for (const asset of release.assets ?? []) {
            if (!pattern.test(asset.name)) continue;
            total += asset.download_count ?? 0;
            const stamp = `${release.published_at ?? ""} ${asset.updated_at ?? ""}`;
            if (stamp >= latestAt) { latestAt = stamp; latest = asset.download_count ?? 0; }
          }
        }
        counts[key] = { latest, total };
      }
    } catch {
      if (cached) return cached; // serve stale on GitHub failure
      return { fetchedAt: Date.now(), counts: {} };
    }
  }
  const fresh = { fetchedAt: Date.now(), counts };
  await env.VAMP_STATS.put(cacheKey, JSON.stringify(fresh));
  return fresh;
}

const esc = (value) => String(value).replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));

function daysBack(n) {
  const days = [];
  const now = new Date();
  for (let i = n - 1; i >= 0; i--) {
    const d = new Date(now);
    d.setUTCDate(d.getUTCDate() - i);
    days.push(d.toISOString().slice(0, 10));
  }
  return days;
}

function statsTable(title, rows) {
  const body = rows.map(([label, ...values]) =>
    `<tr><td>${esc(label)}</td>${values.map((v) => `<td>${esc(v)}</td>`).join("")}</tr>`).join("");
  return `<section><h2>${esc(title)}</h2><table><thead><tr><th></th>${rows[0] ? rows[0].slice(1).map((_, i) => `<th></th>`).join("") : ""}</tr></thead><tbody>${body}</tbody></table></section>`;
}

async function handleStats(request, env, url) {
  const auth = request.headers.get("authorization") ?? "";
  const bearer = auth.startsWith("Bearer ") ? auth.slice(7) : "";
  const key = bearer || (url.searchParams.get("key") ?? "");
  const secret = env.STATS_KEY ?? "";
  if (!secret || !key || !(await timingSafeEqual(key, secret))) {
    return new Response("Forbidden", {
      status: 403,
      headers: {
        "cache-control": "no-store",
        "x-content-type-options": "nosniff",
        "referrer-policy": "no-referrer",
        "x-robots-tag": "noindex",
      },
    });
  }

  const days = daysBack(14);
  const viewsTotal = parseInt((await env.VAMP_STATS.get("v:total")) ?? "0", 10);
  const viewDays = await Promise.all(days.map((d) => env.VAMP_STATS.get(`v:${d}`).then((v) => parseInt(v ?? "0", 10))));

  const productRows = [];
  const dailyRows = [];
  const gh = await fetchCounts(env);
  const dayCells = days.map((d) => d.slice(5));
  for (const key of Object.keys(PRODUCTS)) {
    const total = parseInt((await env.VAMP_STATS.get(`d:${key}:total`)) ?? "0", 10);
    const clicks = await Promise.all(days.map((d) => env.VAMP_STATS.get(`d:${key}:${d}`).then((v) => parseInt(v ?? "0", 10))));
    productRows.push([key, total, clicks.at(-1)]);
    dailyRows.push([key, ...clicks.map(String)]);
    productRows[productRows.length - 1].push(gh.counts?.[key]?.total ?? "–");
  }

  const viewRows = [["views", ...viewDays.map(String)]];
  return new Response(`<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex,nofollow"><title>Vamp · site counters</title>
<style>
  :root { color-scheme: light dark; }
  body { font: 14px/1.5 ui-monospace, SFMono-Regular, Menlo, monospace; margin: 2rem auto; max-width: 60rem; padding: 0 1rem; color: #111; background: #f4f4f4; }
  @media (prefers-color-scheme: dark) { body { color: #eee; background: #111; } }
  h1 { font-size: 1.1rem; letter-spacing: .08em; text-transform: uppercase; }
  h2 { font-size: .8rem; letter-spacing: .08em; text-transform: uppercase; opacity: .6; margin-top: 2rem; }
  table { border-collapse: collapse; width: 100%; }
  td, th { border-bottom: 1px solid #8884; padding: .3rem .5rem; text-align: right; white-space: nowrap; }
  td:first-child, th:first-child { text-align: left; }
  .totals td { font-size: 1.05rem; }
  footer { margin-top: 2rem; opacity: .5; }
</style></head><body>
<h1>Vamp · site counters</h1>
<section class="totals"><table><tbody>
  <tr><td>Page views · total</td><td>${esc(viewsTotal)}</td></tr>
  <tr><td>Page views · today</td><td>${esc(viewDays.at(-1))}</td></tr>
</table></section>
${statsTable("Page views per day (UTC)", viewRows)}
${statsTable("Download clicks (total · today · GitHub downloads)", productRows)}
${statsTable("Download clicks per day (UTC)", dailyRows)}
<footer>Counts are aggregate: no cookies, no IP addresses, no identifiers. GitHub columns come from the public release API. Generated ${esc(new Date().toISOString())}.</footer>
</body></html>`, {
    headers: {
      "content-type": "text/html; charset=utf-8",
      "cache-control": "no-store",
      "x-robots-tag": "noindex",
      "x-content-type-options": "nosniff",
      "x-frame-options": "DENY",
      "referrer-policy": "no-referrer",
      "strict-transport-security": "max-age=63072000; includeSubDomains",
      "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'",
    },
  });
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/ping") return handlePing(request, env);
    if (url.pathname === "/downloads") {
      const counts = await fetchCounts(env);
      return json({ counts: counts.counts }, 200, request.headers.get("origin"));
    }
    if (url.pathname === "/_stats") return handleStats(request, env, url);
    return new Response("Not found", { status: 404 });
  },
};
