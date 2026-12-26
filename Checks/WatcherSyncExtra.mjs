// Run from the root of a trusted Watcher checkout with Node.js 24.
// node /path/to/Watcher-188-Extra-Checks.mjs
// Loads the checkout's actual accounts worker. Synthetic session and in-memory SQLite only.
// A failed check exits 1. Additional cases for bc3a26a, independent of the bundled suite.
import { DatabaseSync } from 'node:sqlite';
import { readFileSync } from 'node:fs';
globalThis.fetch = async () => { throw new Error("Network disabled in these tests"); };
const source = readFileSync('accounts-server/worker.js').toString('base64');
const worker = (await import('data:text/javascript;base64,' + source)).default;
const db = new DatabaseSync(':memory:');
db.exec(readFileSync('accounts-server/schema.sql','utf8'));
db.exec("INSERT INTO users VALUES ('test','demo@example.invalid','-','-','2026'); INSERT INTO sessions VALUES ('w1_local','test','" + new Date().toISOString() + "')");
const DB = {
  prepare(sql) {
    const st = db.prepare(sql);
    return { bind(...args) {
      return { first: () => st.get(...args), all: () => ({results:st.all(...args)}), run: () => st.run(...args) };
    }};
  },
  batch(commands) {
    db.exec('BEGIN');
    try {
      const r = commands.map(c => c.all());
      db.exec('COMMIT');
      return r;
    } catch (e) { db.exec('ROLLBACK'); throw e; }
  }
};
async function call(method, data) {
  const req = new Request('https://example.invalid/api/' + method, {
    method:'POST', body: JSON.stringify({authKey:'w1_local',collection:'libraryItem',...data})
  });
  return (await worker.fetch(req,{DB})).json();
}
const put = (...changes) => call('datastorePut',{changes});
async function get(id) {
  const reply = await call('datastoreGet',{ids:[id]});
  if (!Array.isArray(reply.result)) throw new Error(JSON.stringify(reply));
  return reply.result[0];
}
function item(id, ep=1, minute=1, position=120000) {
  const date = '2026-12-16T10:0' + minute + ':00.000Z';
  return {_id:id,_mtime:date,type:'series',name:'Test',removed:false,temp:false,
    state:{video_id:'S1E'+ep,timeOffset:position,duration:1800000,lastWatched:date}};
}
let failures = 0, checks = 0;
function check(ok, name, observed) {
  checks++;
  if (!ok) failures++;
  console.log(ok ? 'PASS' : 'FAIL', name, ok ? "" : JSON.stringify(observed));
}
// The current worker intentionally accepts older clients without a stamp.
// The test checks whether a stale MODERN client can overwrite that write.
const addon = id => ({transportUrl:'https://example.invalid/'+id+'/manifest.json',manifest:{id,name:id}});
const save = (ids,lastModified) => call('addonCollectionSet',{addons:ids.map(addon),lastModified});
const read = async () => (await call('addonCollectionGet',{})).result;
const names = list => list.addons.map(a => a.manifest.id);
const reset = () => db.exec("DELETE FROM addons");
const OriginalDate = Date;
let ms = Date.parse("2026-12-16T10:00:00.000Z");
globalThis.Date = class extends OriginalDate {
  constructor(...args) { if (args.length) super(...args); else super(ms); }
  static now() { return ms; }
};
try {
  for (const delta of [5,0]) {
    reset();
    await save(['base'], '');
    const modern = await read();
    ms += delta;
    const legacy = await save(['base','legacy']);
    const stale = await save(['base','new'],modern.lastModified);
    const end = names(await read());
    check(legacy.result?.success && stale.error?.code===10 && end.includes('legacy'),
      'Modern stale edit blocked after older client write ('+delta+' ms apart)',
      {oldStamp:modern.lastModified,legacyStamp:legacy.result?.lastModified,staleAccepted:stale.result?.success,end});
  }
  reset();
  await save(['base'],'');
  const start = await read();
  const second = await save(['base','current'],start.lastModified);
  const stale = await save(['base','wrong'],start.lastModified);
  check(second.result?.success && stale.error?.code===10,'Two modern clients in same millisecond',stale);
} finally { globalThis.Date = OriginalDate; }
reset();
await save(['known'],'');
const before = await read();
const duplicated = await save(['same','same'],before.lastModified);
const after = names(await read());
check(duplicated.error?.code===2 && after.join()==='known','Duplicate provider URL rejected atomically',{duplicated,after});
const ids = Array.from({length:501},(_,i)=>'t'+i);
const insert = db.prepare("INSERT INTO library VALUES ('test',?,?,'')");
for(const id of ids) insert.run(id,JSON.stringify(item(id)));
for(const n of [500,501]) {
  const res = await call('datastoreGet',{ids:ids.slice(0,n),all:false});
  const count = new Set((res.result??[]).map(row=>row._id)).size;
  check(count===n || (n>500 && res.error?.code===2),'Read '+n+' IDs completely or reject an oversized request',{n,count,error:res.error});
}
// The same ID in different SQL batches must behave like a repeat in a single IN clause.
const overlap = await call('datastoreGet', {ids: [...ids.slice(0,90),ids[0],ids[1],ids[90]],all:false});
check(overlap.result?.length === 91 && new Set(overlap.result.map(row => row._id)).size === 91,
  'Library reads return each requested ID once across batch boundaries', overlap.result?.length);
const invalid = await call('datastoreGet',{ids:[null,42],all:false});
check(invalid.error?.code===2 || invalid.result?.length===0,'Malformed ID list must not turn into a full library read',{returned:invalid.result?.length});
const full = await call('datastoreGet',{ids:[],all:true});
check(full.result?.length===501,'Explicit full read still works',{returned:full.result?.length});
// Sessions: "sign out of other devices", and a session left unused for 180 days ends.
db.exec("INSERT INTO sessions VALUES ('w1_other','test','" + new Date().toISOString() + "')");
const asOther = async (method) => (await worker.fetch(new Request('https://example.invalid/api/' + method,
  {method:'POST', body: JSON.stringify({authKey:'w1_other'})}), {DB})).json();
const others = await call('logoutOthers', {});
check(others.result?.success && (await asOther('getUser')).error?.code===1 && (await call('getUser',{})).result?._id==='test',
  'Sign out of other devices ends the others and keeps this one', others);
db.exec("INSERT INTO sessions VALUES ('w1_stale','test','2026-01-01T00:00:00.000Z')");
const realNow = Date.now;
Date.now = () => Date.parse('2027-07-01T00:00:00.000Z');   // 192 days after renewal began
const stale = await (await worker.fetch(new Request('https://example.invalid/api/getUser',
  {method:'POST', body: JSON.stringify({authKey:'w1_stale'})}), {DB})).json();
const mine = await call('getUser', {});
Date.now = realNow;
check(stale.error?.code===1 && !db.prepare("SELECT 1 FROM sessions WHERE auth_key='w1_stale'").get(),
  'A session unused for over 180 days ends', stale);
check(mine.error?.code===1, 'A session renewed today but then unused for 180 days ends too', mine);

// Sign-in limits: wrong guesses from one address don't lock the owner out from another.
const signIn = async (password, ip) => (await worker.fetch(new Request('https://example.invalid/api/login', {
  method:'POST', headers:{'CF-Connecting-IP': ip},
  body: JSON.stringify({email:'owner@example.invalid', password})}), {DB})).json();
const made = await (await worker.fetch(new Request('https://example.invalid/api/register', {method:'POST',
  headers:{'CF-Connecting-IP':'10.0.0.9'}, body: JSON.stringify({email:'owner@example.invalid', password:'correct horse'})}), {DB})).json();
for (let i = 0; i < 10; i++) await signIn('wrong guess', '10.0.0.1');
const blocked = await signIn('correct horse', '10.0.0.1');
const owner = await signIn('correct horse', '10.0.0.2');
check(made.result?.authKey && blocked.error?.code===7 && owner.result?.authKey?.startsWith('w1_'),
  'Ten wrong guesses from one address block that address only', {made, blocked, owner});
const together = await Promise.all(Array.from({length:40}, () => signIn('wrong guess', '10.0.0.3')));
const tried = together.filter(reply => reply.error?.code===3).length;
check(tried===10 && together.length-tried===together.filter(reply => reply.error?.code===7).length,
  'Forty guesses sent at the same moment: ten are checked, the rest refused', {tried});
Date.now = () => realNow() + 16*60*1000;
const later = [await signIn('wrong guess', '10.0.0.3'), await signIn('correct horse', '10.0.0.3')];
Date.now = realNow;
check(later[0].error?.code===3 && later[1].result?.authKey, 'The wait ends after 15 minutes', later);

// Default add-ons: every account has them, even when they can't be fetched during the sign-up (as in these tests).
const ownerCall = async (method, data) => (await worker.fetch(new Request('https://example.invalid/api/' + method,
  {method:'POST', body: JSON.stringify({authKey:made.result?.authKey,...data})}), {DB})).json();
const ownerNames = async () => names((await ownerCall('addonCollectionGet')).result).join();
const defaults = (await ownerCall('addonCollectionGet')).result;
const cinemeta = defaults.addons[0], popular = cinemeta?.manifest.catalogs?.filter(c => c.id==='top');
check(names(defaults).join()==='com.linvo.cinemeta,org.stremio.opensubtitlesv3' && cinemeta.flags.protected===true &&
  cinemeta.manifest.resources.includes('meta') && popular.map(c => c.type).join()==='movie,series' &&
  popular.every(c => c.genres.includes('Drama') && c.extraSupported.join()==='genre,search,skip') &&
  cinemeta.manifest.catalogs.find(c => c.id==='year').genres[0]===String(new Date().getUTCFullYear()),
  'A sign-up without a connection to the default add-ons still has both', defaults);
// The saved list, last changed so many minutes after the sign-up.
const since = Date.parse(db.prepare("SELECT created FROM users WHERE id=?").get(made.result.user._id).created);
const store = (list, minutes) => db.prepare("UPDATE addons SET json=?, updated=? WHERE user_id=?")
  .run(JSON.stringify(list), new Date(since + minutes*60000).toISOString(), made.result.user._id);
const both = 'com.linvo.cinemeta,org.stremio.opensubtitlesv3';
store([], 0);
const refilled = (await ownerCall('addonCollectionGet')).result;
check(names(refilled).join()===both, 'An account whose sign-up left it with an empty list gets them now', refilled);
store([defaults.addons[1]], 0);
check((await ownerNames())===both, 'And one left with only the subtitles', await ownerNames());
store([addon('mine')], 2);
const healed = (await ownerCall('addonCollectionGet')).result;
check(names(healed).join()===both+',mine', 'Which keeps a source of its own', healed);
const extended = await ownerCall('addonCollectionSet', {addons:[...healed.addons, addon('more')],lastModified:healed.lastModified});
check(extended.result?.success && (await ownerNames())===both+',mine,more', 'Its next edit saves them', extended);
store([defaults.addons[0]], 0);
check((await ownerNames())==='com.linvo.cinemeta', 'OpenSubtitles stays removed', await ownerNames());
store([], 60);
const emptied = await ownerNames();
store([addon('mine')], 60);
check(emptied==='' && (await ownerNames())==='mine', 'A list changed later stays as the viewer left it', {emptied, now: await ownerNames()});
db.prepare("DELETE FROM addons WHERE user_id=?").run(made.result.user._id);
check((await ownerNames())===both, 'A sign-up cut off before it saved a list has them too', await ownerNames());
db.close();

// The TMDB proxy: "no match yet" is only remembered for a few hours, a match for 30 days.
const proxy = (await import('data:text/javascript;base64,' + readFileSync('tmdb-proxy/worker.js').toString('base64'))).default;
const kept = new Map(), sent = [];
globalThis.caches = {default: {match: async key => kept.get(key.url)?.clone(), put: async (key, res) => { kept.set(key.url, res); }}};
let upstream = {};
globalThis.fetch = async (url) => { sent.push(String(url)); return new Response(JSON.stringify(upstream.body), {status: upstream.status ?? 200}); };
async function tmdb(path, body, status) {
  upstream = {body, status};
  const res = await proxy.fetch(new Request('https://example.invalid/3' + path), {TMDB_KEY:'test'}, {waitUntil() {}});
  return {status: res.status, age: Number(res.headers.get('Cache-Control').match(/max-age=(\d+)/)?.[1] ?? 0), body: await res.json()};
}
const answers = {
  released: await tmdb('/movie/1/external_ids', {id:1,imdb_id:'tt1'}),
  tooNew: await tmdb('/movie/2/external_ids', {id:2,imdb_id:null}),
  blank: await tmdb('/tv/3/external_ids', {id:3,imdb_id:''}),
  found: await tmdb('/find/tt4?external_source=imdb_id', {movie_results:[],tv_results:[{id:4}]}),
  notFound: await tmdb('/find/tt5?external_source=imdb_id', {movie_results:[],tv_results:[],person_results:[]}),
  down: await tmdb('/movie/6/external_ids', {status_message:'down'}, 503),
  daily: await tmdb('/movie/7/videos', {results:[]}),
};
const ages = Object.fromEntries(Object.entries(answers).map(([k, v]) => [k, v.age]));
check(ages.released===2592000 && ages.found===2592000 && ages.tooNew===21600 && ages.blank===21600 && ages.notFound===21600 &&
  ages.down===0 && answers.down.status===503 && ages.daily===86400, 'TMDB ids: a match is kept 30 days, "none yet" 6 hours', ages);
const again = await tmdb('/movie/2/external_ids', {id:2,imdb_id:'tt2'});
check(again.body.imdb_id===null && sent.length===7 && [...kept.keys()].every(key => key.includes('/v4/3/')) && kept.size===6,
  'Kept answers are reused, never ones from before this change', {again, sent, kept:[...kept.keys()]});
// Exercise the real proxy using local responses. A failed lookup must never poison a later one.
const probeProxy = async (path, reply) => {
  globalThis.fetch = reply;
  const tasks = [];
  try {
    const response = await proxy.fetch(new Request('https://example.invalid/3'+path), {TMDB_KEY:'test'},
      {waitUntil(p) { tasks.push(p); }});
    await Promise.all(tasks);
    return {status:response.status, cache:response.headers.get('Cache-Control'),
      retry:response.headers.get('Retry-After'), data:await response.json()};
  } catch { return {threw:true}; }
};
const invalidPath = '/movie/11/external_ids';
const junk = await probeProxy(invalidPath, async () => new Response('<html>Try later</html>'));
const repaired = await probeProxy(invalidPath, async () => Response.json({imdb_id:'tt11'}));
check(junk.status===502 && junk.cache==='no-store' && repaired.data?.imdb_id==='tt11',
  'An invalid upstream success cannot poison a later ID match', {junk,repaired});
const offline = await probeProxy('/movie/12/videos', async () => { throw Error('Offline'); });
check(offline.status===502 && offline.cache==='no-store' && !!offline.data?.status_message,
  'Connection loss returns an uncached JSON error', offline);
const busy = await probeProxy('/movie/13/videos', async () => new Response('Busy',{status:429,headers:{'Retry-After':'60'}}));
check(busy.status===429 && busy.cache==='no-store' && busy.retry==='60',
  'Preserve rate-limit status and retry interval even for a text response', busy);
const jsonBusy = await probeProxy('/movie/15/videos', async () => new Response('null', {status:429, headers:{'Retry-After':'17'}}));
check(jsonBusy.status===429 && jsonBusy.retry==='17' && jsonBusy.cache==='no-store',
  'A JSON null error keeps its HTTP status and retry hint', jsonBusy);
const invalidIds = [];
for (const [path, body, expected] of [
  ['/movie/16/external_ids', {}, {imdb_id:'tt16'}],
  ['/movie/17/external_ids', {imdb_id:17}, {imdb_id:'tt17'}],
  ['/find/tt18', {movie_results:[{}]}, {movie_results:[{id:18}],tv_results:[]}],
  ['/find/tt19', {movie_results:[],tv_results:[{id:null}]}, {movie_results:[],tv_results:[{id:19}]}],
]) {
  const bad = await probeProxy(path, async () => Response.json(body));
  const good = await probeProxy(path, async () => Response.json(expected));
  invalidIds.push(bad.status===502 && bad.cache==='no-store' && good.status===200 && JSON.stringify(good.data)===JSON.stringify(expected));
}
check(invalidIds.every(Boolean), 'Malformed ID objects cannot become cached matches or misses', invalidIds);
// A successful HTTP status can still carry a partial response. Check the same URL again
// with valid data so a stale cache entry cannot hide behind the first status code.
for (const [path, broken, good] of [
  ['/movie/21/videos', {}, {results:[{key:'clip'}]}],
  ['/tv/22/videos', {results:[{}]}, {results:[]}],
  ['/trending/all/week', {results:null}, {results:[{id:23}]}],
  ['/movie/24/recommendations', {results:[{id:0}]}, {results:[]}],
  ['/tv/25/content_ratings', {results:[{}]}, {results:[{iso_3166_1:'US',rating:'TV-PG'}]}],
  ['/movie/26/release_dates', {results:[{iso_3166_1:'US'}]}, {results:[{iso_3166_1:'US',release_dates:[]}]}],
  ['/collection/27', {parts:[{}]}, {parts:[{id:270}]}],
  ['/movie/28', {id:29,belongs_to_collection:null}, {id:28,belongs_to_collection:null}],
  ['/movie/29', {id:29,belongs_to_collection:{}}, {id:29,belongs_to_collection:{id:27}}],
  ['/movie/30/external_ids', {id:31,imdb_id:'tt31'}, {id:30,imdb_id:'tt30'}],
]) {
  const failed = await probeProxy(path, async () => Response.json(broken));
  const retried = await probeProxy(path, async () => Response.json(good));
  const cached = await probeProxy(path, async () => { throw Error('offline'); });
  check(failed.status===502 && failed.cache==='no-store' && retried.status===200 &&
    JSON.stringify(retried.data)===JSON.stringify(good) && JSON.stringify(cached.data)===JSON.stringify(good),
    'Broken response does not replace valid metadata for '+path, {failed,retried,cached});
}
const beforeCache = globalThis.caches.default;
globalThis.caches.default = {match:async()=>{throw Error('cache read');},put:async()=>{throw Error('cache write');}};
const fallback = await probeProxy('/movie/14/videos', async () => Response.json({results:[]}));
check(fallback.status===200 && Array.isArray(fallback.data?.results), 'Unavailable cache cannot block a good answer',fallback);
globalThis.caches.default = beforeCache;
console.log((checks-failures)+' passed, '+failures+' failed');
if(failures) process.exitCode = 1;
