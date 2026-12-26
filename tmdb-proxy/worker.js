// Watcher's TMDB proxy (Cloudflare Worker).
// Holds the TMDB key as a secret (TMDB_KEY) so the iPhone, Apple TV and web apps never contain it.
// Only the few TMDB requests Watcher makes are passed through; everything else gets a 404.

const ALLOWED = [
  /^\/3\/find\/tt\d{1,10}$/,                                        // IMDb id -> TMDB id
  /^\/3\/(movie|tv)\/\d{1,10}\/(recommendations|external_ids)$/,   // "people who liked this" + TMDB id -> IMDb id
  /^\/3\/trending\/(all|movie|tv)\/(day|week)$/,
  /^\/3\/movie\/\d{1,10}\/release_dates$/,                        // age rating (PG-13)
  /^\/3\/tv\/\d{1,10}\/content_ratings$/,                         // age rating (TV-MA)
  /^\/3\/(movie|tv)\/\d{1,10}\/videos$/,                           // trailers for previews
  /^\/3\/movie\/\d{1,10}$/,                                        // which collection a movie is in
  /^\/3\/collection\/\d{1,10}$/,                                   // the movies in it (sequels, prequels)
];
const PARAMS = ["language", "page", "external_source"];
const WEB_ORIGIN = "https://bprcsdrf9s-maker.github.io";

const isIdLookup = (path) => path.includes("/find/") || path.endsWith("/external_ids");

// Check the required fields read by Recommendations.swift before a successful
// response enters either cache. An empty list is a valid answer.
function validResponse(path, answer) {
  const resource = path.match(/^\/3\/(?:movie|tv|collection)\/(\d+)(?:\/|$)/);
  if (resource && answer.id !== undefined && answer.id !== Number(resource[1])) return false;
  const hasId = item => Number.isSafeInteger(item?.id) && item.id > 0;
  const list = (items, valid) => Array.isArray(items) && items.every(valid);
  const country = item => typeof item?.iso_3166_1 === "string";
  if (path.endsWith("/videos")) return list(answer.results, v => typeof v?.key === "string");
  if (path.endsWith("/release_dates")) return list(answer.results, row =>
    country(row) && list(row.release_dates, d => d !== null && typeof d === "object" && !Array.isArray(d)));
  if (path.endsWith("/content_ratings")) return list(answer.results, country);
  if (path.includes("/trending/") || path.endsWith("/recommendations")) return list(answer.results, hasId);
  if (path.startsWith("/3/collection/")) return list(answer.parts, hasId);
  if (/^\/3\/movie\/\d+$/.test(path)) {
    return hasId(answer) && (answer.belongs_to_collection === null || hasId(answer.belongs_to_collection));
  }
  if (path.endsWith("/external_ids")) {
    return answer.imdb_id === null || answer.imdb_id === "" ||
      (typeof answer.imdb_id === "string" && /^tt\d+$/.test(answer.imdb_id));
  }
  if (path.includes("/find/")) {
    return [answer.movie_results, answer.tv_results].every(list =>
      Array.isArray(list) && list.every(hasId));
  }
  return true;
}

// How long answers stay cached: a match between ids never changes, but a new release often gets its match days
// after it comes out, so "none" is only kept for a few hours. Trending changes daily.
function maxAge(path, answer) {
  if (isIdLookup(path)) {
    const matched = path.endsWith("/external_ids") ? answer.imdb_id : answer.movie_results.length || answer.tv_results.length;
    return matched ? 30 * 86400 : 6 * 3600;
  }
  if (path.includes("/trending/")) return 3 * 3600;
  if (path.endsWith("/release_dates") || path.endsWith("/content_ratings")) return 7 * 86400;
  if (path.includes("/collection/")) return 7 * 86400;
  return 86400;
}

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const cors = { "Access-Control-Allow-Origin": WEB_ORIGIN, "Vary": "Origin" };

    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers: { ...cors, "Access-Control-Allow-Methods": "GET", "Access-Control-Max-Age": "86400" } });
    }
    if (request.method !== "GET") return new Response("Method not allowed", { status: 405, headers: cors });
    if (!ALLOWED.some((r) => r.test(url.pathname))) return new Response("Not found", { status: 404, headers: cors });
    if (!env.TMDB_KEY) return new Response(JSON.stringify({ status_message: "TMDB key not set" }), { status: 503, headers: { ...cors, "Content-Type": "application/json" } });

    const params = new URLSearchParams();
    for (const k of PARAMS) {
      const v = url.searchParams.get(k);
      if (v) params.set(k, v.slice(0, 20));
    }
    // Do not reuse responses stored before per-endpoint validation.
    const cacheKey = new Request(`https://watcher-tmdb.cache/v4${url.pathname}?${params}`);
    const cache = caches.default;
    const unavailable = (status = 502, retryAfter = null) => {
      const headers = { ...cors, "Cache-Control": "no-store", "Content-Type": "application/json" };
      if (retryAfter) headers["Retry-After"] = retryAfter;
      return new Response(JSON.stringify({ status_message: "TMDB is temporarily unavailable" }), {status, headers});
    };
    let res;
    try { res = await cache.match(cacheKey); } catch { /* A cache miss is recoverable. */ }
    if (!res) {
      const key = env.TMDB_KEY.trim();
      const isToken = key.startsWith("eyJ");           // v4 read access token, else a v3 API key
      const upstreamParams = new URLSearchParams(params);
      if (!isToken) upstreamParams.set("api_key", key);
      let upstream, body, parsed;
      try {
        upstream = await fetch(`https://api.themoviedb.org${url.pathname}?${upstreamParams}`, {
          headers: { Accept: "application/json", ...(isToken ? { Authorization: `Bearer ${key}` } : {}) },
        });
        body = await upstream.text();
        // Every allowed endpoint returns an object. Never cache an empty response or an error page.
        parsed = JSON.parse(body);
        if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
          return unavailable(upstream.status >= 400 ? upstream.status : 502, upstream.headers.get("Retry-After"));
        }
        if (upstream.ok && (parsed.success === false || !validResponse(url.pathname, parsed))) return unavailable();
      } catch {
        return unavailable(upstream?.status >= 400 ? upstream.status : 502, upstream?.headers.get("Retry-After"));
      }
      const headers = {
        "Content-Type": "application/json",
        "Cache-Control": upstream.ok ? `public, max-age=${maxAge(url.pathname, parsed)}` : "no-store",
      };
      if (!upstream.ok && upstream.headers.has("Retry-After")) headers["Retry-After"] = upstream.headers.get("Retry-After");
      res = new Response(body, { status: upstream.status, headers });
      if (upstream.ok) {
        const copy = res.clone();
        ctx.waitUntil(Promise.resolve().then(() => cache.put(cacheKey, copy)).catch(() => {}));
      }
    }
    const out = new Response(res.body, res);
    for (const [k, v] of Object.entries(cors)) out.headers.set(k, v);
    return out;
  },
};
