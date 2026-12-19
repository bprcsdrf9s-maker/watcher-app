# TMDB proxy for Watcher

A Cloudflare Worker that holds the TMDB API key, so Watcher on iPhone, Apple TV and the web gets
TMDB recommendations without anyone entering a key. It only forwards the requests Watcher makes
(find by IMDb id, recommendations, external ids, trending, age ratings, trailers, a movie's collection for sequels) and caches them.

Deploy from this folder (on the Mac, already signed in to Cloudflare):

```bash
npx wrangler deploy
npx wrangler secret put TMDB_KEY     # paste the TMDB API key or read access token
```

Free plan: 100,000 requests a day. To swap the key later, run the `secret put` line again; no app update needed.
