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
db.close();
console.log((checks-failures)+' passed, '+failures+' failed');
if(failures) process.exitCode = 1;
