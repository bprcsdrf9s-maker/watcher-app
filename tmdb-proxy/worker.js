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

// Whether an id lookup came back without a match.
function unmatched(body) {
  try {
    const answer = JSON.parse(body);
    if ("imdb_id" in answer) return !answer.imdb_id;
    return !answer.movie_results?.length && !answer.tv_results?.length;
  } catch { return true; }
}

// How long answers stay cached: a match between ids never changes, but a new release often gets its match days
// after it comes out, so "none" is only kept for a few hours. Trending changes daily.
function maxAge(path, body) {
  if (isIdLookup(path)) return unmatched(body) ? 6 * 3600 : 30 * 86400;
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
    // ("v2": answers cached before "none" had its own, shorter time aren't used.)
    const cacheKey = new Request(`https://watcher-tmdb.cache/v2${url.pathname}?${params}`);
    const cache = caches.default;
    let res = await cache.match(cacheKey);
    if (!res) {
      const key = env.TMDB_KEY.trim();
      const isToken = key.startsWith("eyJ");           // v4 read access token, else a v3 API key
      const upstreamParams = new URLSearchParams(params);
      if (!isToken) upstreamParams.set("api_key", key);
      const upstream = await fetch(`https://api.themoviedb.org${url.pathname}?${upstreamParams}`, {
        headers: { Accept: "application/json", ...(isToken ? { Authorization: `Bearer ${key}` } : {}) },
      });
      const body = await upstream.text();
      res = new Response(body, {
        status: upstream.status,
        headers: { "Content-Type": "application/json", "Cache-Control": upstream.ok ? `public, max-age=${maxAge(url.pathname, body)}` : "no-store" },
      });
      if (upstream.ok) ctx.waitUntil(cache.put(cacheKey, res.clone()));
    }
    const out = new Response(res.body, res);
    for (const [k, v] of Object.entries(cors)) out.headers.set(k, v);
    return out;
  },
};
