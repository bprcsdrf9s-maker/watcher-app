# Watcher accounts server

Lets people use Watcher with just an email and a password, without a Stremio account.

It's a Cloudflare Worker with a D1 database, live at https://watcher-accounts.danielayala.workers.dev.
It answers the same calls, in the same shape, as Stremio's account API, so the apps use one code path for both:

| Call | What it does |
| --- | --- |
| `register`, `login`, `logout`, `getUser`, `deleteAccount` | Accounts and sessions |
| `datastoreGet`, `datastorePut` (collection `libraryItem`) | My List, Continue Watching and progress |
| `addonCollectionGet`, `addonCollectionSet` | The account's addons (new accounts start with Cinemeta and OpenSubtitles) |

Watcher auth keys start with `w1_`; the apps send any call carrying one to this server instead of api.strem.io.

Passwords are stored as PBKDF2-SHA256 hashes (100,000 iterations, per-account salt). Sign-ins are limited to 10 tries per email and 30 per IP address every 15 minutes, and sign-ups to 5 per IP address per hour.
There's no password reset yet, because that needs an email-sending service.

## Deploy

From this folder, signed in with `npx wrangler login`:

```sh
npx wrangler d1 execute watcher-accounts --remote --file schema.sql   # first time only
npx wrangler deploy
```
