// Watcher accounts (Cloudflare Worker + D1).
//
// Lets people use Watcher without a Stremio account. It answers the same calls, in the same
// shape, as Stremio's account API (POST /api/<method>, {"result": …} or {"error": {message, code}}),
// so the apps keep one sync code path for both kinds of account:
//   register, login, logout, getUser, deleteAccount,
//   datastoreGet / datastorePut (collection "libraryItem"),
//   addonCollectionGet / addonCollectionSet.
// Watcher auth keys start with "w1_", which is how the apps know where to send a call.
//
// Passwords are stored as PBKDF2-SHA256 hashes with a per-account salt. Sign-in and sign-up
// attempts are rate limited per IP address, and per email from each address (with a much higher cap per
// email overall), so a stranger can't lock someone out by typing wrong passwords for their email.
// A session that goes unused for SESSION_DAYS ends; "logoutOthers" ends every session but the caller's.

const WEB_ORIGIN = "https://bprcsdrf9s-maker.github.io";
const ITERATIONS = 100000;
const MAX_BODY = 1024 * 1024;
const MAX_ITEMS = 10000;
const MAX_ADDONS = 60;
const SESSION_DAYS = 180;
// Sessions from before renewal existed count as used on this day, so nobody signed in then is signed out.
const RENEWAL_SINCE = Date.parse("2026-12-21T00:00:00Z");

// Error codes follow Stremio's where they overlap: 1 = session does not exist.
const E = {
  session: [1, "Session does not exist. Sign in again."],
  input: [2, "Something in that request wasn't valid."],
  credentials: [3, "That email and password don't match a Watcher account."],
  taken: [4, "There's already a Watcher account with that email. Sign in instead."],
  weak: [5, "Use a password with at least 8 characters."],
  email: [6, "Enter a valid email address."],
  slow: [7, "Too many attempts. Wait a few minutes and try again."],
  size: [8, "That's more than a Watcher account can hold."],
  unknown: [9, "Unknown request."],
  conflict: [10, "This changed on another device. Refresh and try again."],
};

class ApiError extends Error {
  constructor([code, message]) { super(message); this.code = code; }
}

const CINEMETA = "https://v3-cinemeta.strem.io/manifest.json";
const DEFAULT_ADDONS = [CINEMETA, "https://opensubtitles-v3.strem.io/manifest.json"];

export default {
  async fetch(request, env) {
    const origin = request.headers.get("Origin");
    const cors = origin === WEB_ORIGIN ? { "Access-Control-Allow-Origin": WEB_ORIGIN, "Vary": "Origin" } : { "Vary": "Origin" };
    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers: { ...cors,
        "Access-Control-Allow-Methods": "POST", "Access-Control-Allow-Headers": "Content-Type", "Access-Control-Max-Age": "86400" } });
    }
    const url = new URL(request.url);
    const match = url.pathname.match(/^\/api\/([A-Za-z]+)$/);
    if (request.method !== "POST" || !match) return new Response("Not found", { status: 404, headers: cors });

    const reply = (body) => new Response(JSON.stringify(body), {
      headers: { ...cors, "Content-Type": "application/json", "Cache-Control": "no-store" },
    });
    try {
      const text = await request.text();
      if (text.length > MAX_BODY) throw new ApiError(E.size);
      let body;
      try { body = JSON.parse(text || "{}"); } catch { throw new ApiError(E.input); }
      if (!body || typeof body !== "object" || Array.isArray(body)) throw new ApiError(E.input);
      const ip = request.headers.get("CF-Connecting-IP") || "unknown";
      return reply({ result: await handle(match[1], body, env, ip) });
    } catch (err) {
      if (err instanceof ApiError) return reply({ error: { message: err.message, code: err.code } });
      console.error(err);
      return reply({ error: { message: "Watcher's account server had a problem. Try again.", code: 0 } });
    }
  },
};

async function handle(method, body, env, ip) {
  const db = env.DB;
  switch (method) {
    case "register": return register(db, body, ip);
    case "login": return login(db, body, ip);
    case "logout": {
      if (typeof body.authKey === "string") await db.prepare("DELETE FROM sessions WHERE auth_key = ?").bind(body.authKey).run();
      return { success: true };
    }
    case "logoutOthers": {
      const user = await userFor(db, body.authKey);
      await db.prepare("DELETE FROM sessions WHERE user_id = ? AND auth_key <> ?").bind(user.id, body.authKey).run();
      return { success: true };
    }
    case "getUser": {
      const user = await userFor(db, body.authKey);
      return { _id: user.id, email: user.email };
    }
    case "deleteAccount": {
      const user = await userFor(db, body.authKey);
      await db.batch([
        db.prepare("DELETE FROM library WHERE user_id = ?").bind(user.id),
        db.prepare("DELETE FROM addons WHERE user_id = ?").bind(user.id),
        db.prepare("DELETE FROM sessions WHERE user_id = ?").bind(user.id),
        db.prepare("DELETE FROM users WHERE id = ?").bind(user.id),
      ]);
      return { success: true };
    }
    case "datastoreGet": {
      const user = await userFor(db, body.authKey);
      if (body.collection !== "libraryItem") throw new ApiError(E.input);
      // Never convert malformed filters into an unrestricted library read.
      // Keep the legacy empty list convention. Clients can explicitly ask for all.
      const ids = body.ids === undefined ? [] : body.ids;
      if (!Array.isArray(ids) || ids.length > 500 ||
          !ids.every(id => typeof id === "string" && id.trim()) ||
          (body.all !== undefined && typeof body.all !== "boolean")) throw new ApiError(E.input);
      let rows = [];
      if (body.all === true || ids.length === 0) {
        rows = (await db.prepare("SELECT json FROM library WHERE user_id = ?").bind(user.id).all()).results;
      } else {
        // SQL IN removes duplicates within one query. Do it across chunks too.
        for (const part of chunks([...new Set(ids)], 90)) rows.push(...await rowsFor(db, user.id, part, "json"));
      }
      return rows.map((r) => {
        const item = JSON.parse(r.json);
        item._watcherRevision ??= "legacy";
        return item;
      });
    }
    case "datastorePut": {
      const user = await userFor(db, body.authKey);
      if (body.collection !== "libraryItem" || !Array.isArray(body.changes)) throw new ApiError(E.input);
      const changes = body.changes;
      if (!changes.every((x) => x && typeof x._id === "string" && x._id.trim() && x._id.length <= 300 &&
          (x._watcherRevision === undefined || typeof x._watcherRevision === "string")) ||
          new Set(changes.map(x => x._id)).size !== changes.length) throw new ApiError(E.input);
      if (changes.length === 0) return { success: true };
      // Updating a title already saved never counts against the cap; only new titles do.
      const ids = [...new Set(changes.map((x) => x._id))];
      const existing = new Set();
      for (const part of chunks(ids, 90)) for (const r of await rowsFor(db, user.id, part, "id")) existing.add(r.id);
      const added = ids.filter((id) => !existing.has(id)).length;
      const count = (await db.prepare("SELECT COUNT(*) AS n FROM library WHERE user_id = ?").bind(user.id).first()).n;
      if (added > 0 && count + added > MAX_ITEMS) throw new ApiError(E.size);
      // D1 executes the entire batch in one transaction. A failed assertion rolls
      // back any earlier writes in the batch. Missing rows use "", old rows "legacy".
      // SQLite abs(INT64_MIN) raises a deterministic overflow, as in the original cap guard.
      const statements = [];
      const revisions = [];
      for (const item of changes) {
        const revision = crypto.randomUUID();
        const row = { ...item, _watcherRevision: revision };
        revisions.push(revision);
        statements.push(
          db.prepare("SELECT CASE WHEN COALESCE((SELECT COALESCE(json_extract(json, '$._watcherRevision'), 'legacy') " +
            "FROM library WHERE user_id = ? AND id = ?), '') <> ? THEN abs(-9223372036854775808) ELSE 0 END AS ok")
            .bind(user.id, item._id, item._watcherRevision ?? ""),
          db.prepare("INSERT INTO library (user_id, id, json, mtime) VALUES (?, ?, ?, ?) " +
            "ON CONFLICT (user_id, id) DO UPDATE SET json = excluded.json, mtime = excluded.mtime")
            .bind(user.id, item._id, JSON.stringify(row), String(item._mtime || ""))
        );
      }
      if (added) statements.push(db.prepare(
        "SELECT CASE WHEN COUNT(*) > ? THEN abs(-9223372036854775808) ELSE 0 END AS ok FROM library WHERE user_id = ?"
      ).bind(MAX_ITEMS, user.id));
      try {
        await db.batch(statements);
      } catch (err) {
        if (/overflow/i.test(String(err?.message || err))) throw new ApiError(E.conflict);
        throw err;
      }
      return { success: true, revisions };
    }
    case "addonCollectionGet": {
      const user = await userFor(db, body.authKey);
      const row = await db.prepare("SELECT json, updated FROM addons WHERE user_id = ?").bind(user.id).first();
      const saved = row ? JSON.parse(row.json) : [];
      // A sign-up used to leave its account without the default add-ons when it couldn't fetch them. A list from those
      // first minutes without Cinemeta (which the apps don't let anyone remove) gets them now, and its next edit
      // saves them. Any later list, even an empty one, is how the viewer left it.
      const fromSignUp = !row || Date.parse(row.updated) - Date.parse(user.created) < 300000;
      const addons = fromSignUp && !saved.some((a) => a.transportUrl === CINEMETA)
        ? [...await defaultAddons(), ...saved.filter((a) => !DEFAULT_ADDONS.includes(a.transportUrl))] : saved;
      return { addons, lastModified: row ? row.updated : "" };
    }
    case "addonCollectionSet": {
      const user = await userFor(db, body.authKey);
      if (!Array.isArray(body.addons) || body.addons.length > MAX_ADDONS) throw new ApiError(E.input);
      if (!body.addons.every(validAddon) ||
          new Set(body.addons.map(a => a.transportUrl)).size !== body.addons.length) {
        throw new ApiError(E.input);
      }
      // Apps from before revisions (Build 185 and the web app) send no stamp at all. They keep the old
      // last-write-wins save so they can still edit providers; current apps always send one.
      if (body.lastModified === undefined) {
        // Make an unstamped edit invalidate every previous snapshot. Compare
        // to the stored UTC stamp within the upsert, even if the clock moved back.
        const result = await db.prepare(
          "INSERT INTO addons (user_id, json, updated) VALUES (?, ?, ?) " +
          "ON CONFLICT (user_id) DO UPDATE SET json = excluded.json, updated = " +
          "CASE WHEN addons.updated >= excluded.updated THEN " +
          "strftime('%Y-%m-%dT%H:%M:%fZ', addons.updated, '+0.001 seconds') " +
          "ELSE excluded.updated END RETURNING updated"
        ).bind(user.id, JSON.stringify(body.addons), new Date().toISOString()).first();
        if (!result) throw new ApiError(E.conflict);
        return { success: true, lastModified: result.updated };
      }
      const expected = body.lastModified;
      if (typeof expected !== "string") throw new ApiError(E.input);
      // An ISO timestamp remains compatible with collection readers. Never reuse
      // a timestamp when two changes arrive during the same millisecond.
      const previous = Date.parse(expected);
      if (expected && (!Number.isFinite(previous) || previous > Date.now() + 86400000)) throw new ApiError(E.input);
      const next = new Date(Math.max(Date.now(), expected ? previous + 1 : 0)).toISOString();
      const result = await db.prepare(
        "INSERT INTO addons (user_id,json,updated) SELECT ?,?,? WHERE ? = '' OR EXISTS " +
        "(SELECT 1 FROM addons WHERE user_id = ? AND updated = ?) " +
        "ON CONFLICT(user_id) DO UPDATE SET json=excluded.json, updated=excluded.updated " +
        "WHERE addons.updated = ? RETURNING updated"
      ).bind(user.id, JSON.stringify(body.addons), next, expected, user.id, expected, expected).first();
      if (!result) throw new ApiError(E.conflict);
      return { success: true, lastModified: result.updated };
    }
    default:
      throw new ApiError(E.unknown);
  }
}

function validAddon(addon) {
  if (typeof addon?.transportUrl !== "string" || typeof addon.manifest?.id !== "string" ||
      !addon.manifest.id.trim() || typeof addon.manifest.name !== "string" || !addon.manifest.name.trim()) return false;
  try {
    const url = new URL(addon.transportUrl);
    return url.protocol === "https:" && !!url.hostname;
  } catch { return false; }
}

function chunks(list, size) {
  const out = [];
  for (let i = 0; i < list.length; i += size) out.push(list.slice(i, i + size));
  return out;
}

// D1 allows at most 100 bound values per statement, so callers pass at most 90 ids.
async function rowsFor(db, userId, ids, columns) {
  const marks = ids.map(() => "?").join(",");
  return (await db.prepare(`SELECT ${columns} FROM library WHERE user_id = ? AND id IN (${marks})`).bind(userId, ...ids).all()).results;
}

// MARK: Accounts

function cleanEmail(value) {
  const email = typeof value === "string" ? value.trim().toLowerCase() : "";
  if (email.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) throw new ApiError(E.email);
  return email;
}

async function register(db, body, ip) {
  const email = cleanEmail(body.email);
  const password = typeof body.password === "string" ? body.password : "";
  if (password.length < 8 || password.length > 200) throw new ApiError(E.weak);
  await limit(db, "register:" + ip, 5, 3600);
  const existing = await db.prepare("SELECT id FROM users WHERE email = ?").bind(email).first();
  if (existing) throw new ApiError(E.taken);

  const id = randomHex(12);
  const salt = randomHex(16);
  const hash = await hashPassword(password, salt);
  try {
    await db.prepare("INSERT INTO users (id, email, salt, hash, created) VALUES (?, ?, ?, ?, ?)")
      .bind(id, email, salt, hash, new Date().toISOString()).run();
  } catch {
    throw new ApiError(E.taken);   // two sign-ups with one email at the same moment
  }
  await saveAddons(db, id, await defaultAddons());
  return { authKey: await newSession(db, id), user: { _id: id, email } };
}

async function login(db, body, ip) {
  const email = cleanEmail(body.email);
  const password = typeof body.password === "string" ? body.password : "";
  await limit(db, "login-ip:" + ip, 30, 900);
  // Per email from this address: wrong guesses from elsewhere never block the owner's own sign-in.
  await limit(db, "login:" + email + "|" + ip, 10, 900);
  // Per email overall, set high: it only slows guessing spread over many addresses.
  await limit(db, "login-all:" + email, 200, 3600);
  const user = await db.prepare("SELECT id, email, salt, hash FROM users WHERE email = ?").bind(email).first();
  // Hash even when there's no account, so the answer takes the same time either way.
  const hash = await hashPassword(password, user ? user.salt : "00000000000000000000000000000000");
  if (!user || !equal(hash, user.hash)) throw new ApiError(E.credentials);
  await db.prepare("DELETE FROM attempts WHERE key = ?").bind("login:" + email + "|" + ip).run();
  return { authKey: await newSession(db, user.id), user: { _id: user.id, email: user.email } };
}

// A session's "created" is when it was last used (renewed at most once a day), so one in use never ends,
// and one left unused for SESSION_DAYS (an old device, a leaked key) stops working.
async function userFor(db, authKey) {
  if (typeof authKey !== "string" || !authKey.startsWith("w1_")) throw new ApiError(E.session);
  const user = await db.prepare(
    "SELECT users.id AS id, users.email AS email, users.created AS created, sessions.created AS used FROM sessions " +
    "JOIN users ON users.id = sessions.user_id WHERE sessions.auth_key = ?"
  ).bind(authKey).first();
  if (!user) throw new ApiError(E.session);
  const used = Math.max(Date.parse(user.used) || 0, RENEWAL_SINCE);
  const age = Date.now() - used;
  if (age > SESSION_DAYS * 86400000) {
    await db.prepare("DELETE FROM sessions WHERE auth_key = ?").bind(authKey).run();
    throw new ApiError(E.session);
  }
  if (age > 86400000) {
    await db.prepare("UPDATE sessions SET created = ? WHERE auth_key = ?").bind(new Date().toISOString(), authKey).run();
  }
  return { id: user.id, email: user.email, created: user.created };
}

async function newSession(db, userId) {
  const key = "w1_" + randomHex(24);
  await db.prepare("INSERT INTO sessions (auth_key, user_id, created) VALUES (?, ?, ?)")
    .bind(key, userId, new Date().toISOString()).run();
  return key;
}

async function saveAddons(db, userId, addons) {
  await db.prepare("INSERT INTO addons (user_id, json, updated) VALUES (?, ?, ?) " +
                   "ON CONFLICT (user_id) DO UPDATE SET json = excluded.json, updated = excluded.updated")
    .bind(userId, JSON.stringify(addons), new Date().toISOString()).run();
}

// What every new account starts with. When a manifest can't be fetched, the copy below is used, so no account is
// left without them.
async function defaultAddons() {
  return Promise.all(DEFAULT_ADDONS.map(async (transportUrl) => ({
    transportUrl, transportName: "", manifest: await currentManifest(transportUrl) ?? manifestCopy(transportUrl),
    flags: { official: true, protected: transportUrl === CINEMETA },
  })));
}

async function currentManifest(url) {
  try {
    const res = await fetch(url, { cf: { cacheTtl: 86400 }, signal: AbortSignal.timeout(5000) });
    const manifest = res.ok ? await res.json() : null;
    return validAddon({ transportUrl: url, manifest }) ? manifest : null;
  } catch { return null; }
}

function manifestCopy(url) {
  if (url !== CINEMETA) {
    return {
      id: "org.stremio.opensubtitlesv3", version: "1.0.0", name: "OpenSubtitles v3",
      description: "OpenSubtitles v3 Addon for Stremio", logo: "http://www.strem.io/images/addons/opensubtitles-logo.png",
      resources: ["subtitles"], types: ["movie", "series"], idPrefixes: ["tt"], catalogs: [],
    };
  }
  const movies = ["Action", "Adventure", "Animation", "Biography", "Comedy", "Crime", "Documentary", "Drama", "Family", "Fantasy",
    "History", "Horror", "Mystery", "Romance", "Sci-Fi", "Sport", "Thriller", "War", "Western"];
  const shows = [...movies, "Reality-TV", "Talk-Show", "Game-Show"];
  const years = (first) => {
    const list = [];
    for (let y = new Date().getUTCFullYear(); y >= first; y--) list.push(String(y));
    return list;
  };
  const byGenre = (type, id, name, genres, others) => ({ type, id, name, genres,
    extra: [{ name: "genre", options: genres }, ...others.map((name) => ({ name }))], extraSupported: ["genre", ...others] });
  const byYear = (type, genres) => ({ type, id: "year", name: "New", genres,
    extra: [{ name: "genre", options: genres, isRequired: true }, { name: "skip" }],
    extraSupported: ["genre", "skip"], extraRequired: ["genre"] });
  const byIds = (id, name, extra) => ({ type: "series", id, name,
    extra: [{ name: extra, isRequired: true, optionsLimit: 100 }], extraSupported: [extra], extraRequired: [extra] });
  return {
    id: "com.linvo.cinemeta", version: "3.0.14", name: "Cinemeta",
    description: "The official addon for movie and series catalogs",
    resources: ["catalog", "meta"], types: ["movie", "series"], idPrefixes: ["tt"],
    catalogs: [
      byGenre("movie", "top", "Popular", movies, ["search", "skip"]),
      byGenre("series", "top", "Popular", shows, ["search", "skip"]),
      byYear("movie", years(1920)),
      byYear("series", years(1960)),
      byGenre("movie", "imdbRating", "Featured", movies, ["skip"]),
      byGenre("series", "imdbRating", "Featured", shows, ["skip"]),
      byIds("last-videos", "Last videos", "lastVideosIds"),
      byIds("calendar-videos", "Calendar videos", "calendarVideosIds"),
    ],
    behaviorHints: { newEpisodeNotifications: true },
  };
}

// Counts attempts per key; throws once there have been `max` within `seconds` of the first. It's a single statement,
// so attempts sent at the same moment are all counted.
async function limit(db, key, max, seconds) {
  const now = Math.floor(Date.now() / 1000);
  const row = await db.prepare(
    "INSERT INTO attempts (key, count, since) VALUES (?, 1, ?) ON CONFLICT (key) DO UPDATE SET " +
    "count = CASE WHEN excluded.since - attempts.since > ? THEN 1 ELSE attempts.count + 1 END, " +
    "since = CASE WHEN excluded.since - attempts.since > ? THEN excluded.since ELSE attempts.since END RETURNING count"
  ).bind(key, now, seconds, seconds).first();
  if (!row || row.count > max) throw new ApiError(E.slow);
}

// MARK: Crypto

function randomHex(bytes) {
  const a = crypto.getRandomValues(new Uint8Array(bytes));
  return [...a].map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function hashPassword(password, saltHex) {
  const salt = new Uint8Array(saltHex.match(/../g).map((h) => parseInt(h, 16)));
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(password), "PBKDF2", false, ["deriveBits"]);
  const bits = await crypto.subtle.deriveBits({ name: "PBKDF2", hash: "SHA-256", salt, iterations: ITERATIONS }, key, 256);
  return [...new Uint8Array(bits)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function equal(a, b) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}
