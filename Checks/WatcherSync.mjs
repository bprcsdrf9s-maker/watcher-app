// Run from the root of a trusted Watcher checkout with Node.js 24.
// node Checks/WatcherSync.mjs
// Loads the checkout's actual accounts worker. Synthetic session and in-memory SQLite only.
// A failed check exits 1. Run after applying the Watcher fixes.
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
const initial = await put(item('show'));
const a = await get('show'), b = await get('show');
check(initial.result?.success && a?.state.video_id==='S1E1' && b?.state.video_id==='S1E1','Both clients can read the starting episode',initial);
const newer = await put({...a,...item('show',2,3)});
check(newer.result?.success && (await get('show'))?.state.video_id==='S1E2','Newer episode saved',newer);
const delayed = await put({...b,...item('show',1,2),_mtime:item('show',1,4)._mtime});
const after = await get('show');
check(delayed.error?.code===10 && after?.state.video_id==='S1E2','Delayed older watch must leave episode 2 intact',{reply:delayed,episode:after?.state.video_id});
const rewind = await put({...after,...item('show',2,5,30000)});
const rewound = await get('show');
check(rewind.result?.success && rewound?.state.video_id==='S1E2' && rewound?.state.timeOffset===30000,'More recent lower position must save',rewind);
const limit = 'x'.repeat(300), over = limit + 'x';
const valid = await put(item(limit));
check(valid.result?.success && (await get(limit))?._id===limit,'300-character ID persists',valid);
const invalid = await put(item(over));
const missing = !(await get(over));
check(invalid.error?.code===2 && missing,'Reject 301-character ID with input error',{reply:invalid,missing});
const mixed = await put(item('mixed'),item(over));
const partial = Boolean(await get('mixed'));
check(mixed.error?.code===2 && !partial && !(await get(over)),'Reject invalid batch before any changes',{reply:mixed,partial});
const addon = id => ({transportUrl:'https://example.invalid/'+id+'/manifest.json', manifest:{id,name:id}});
const save = (addons,lastModified='') => call('addonCollectionSet',{addons,lastModified});
const read = async () => (await call('addonCollectionGet',{})).result.addons;
await save([addon('base')]);
const listA = await read(), listB = await read();
const baseStamp = (await call('addonCollectionGet',{})).result.lastModified;
const first = await save([...listA,addon('A')],baseStamp);
check(first.result?.success && (await read()).length===2,'First provider added', first);
const second = await save([...listB,addon('B')],baseStamp);
const ids = (await read()).map(entry => entry.manifest.id);
check(ids.includes('base') && ids.includes('A') && (ids.includes('B') || second.error?.code===10),
      'Preserve both installs or return a conflict while keeping A',{reply:second,ids});
const badList = await save([{manifest:{id:'broken'}}]);
const kept = (await read()).map(entry => entry.manifest.id);
check(badList.error?.code===2 && JSON.stringify(ids)===JSON.stringify(kept),'Reject invalid provider list without clearing existing entries',{reply:badList,kept});
const stamp = (await call('addonCollectionGet',{})).result.lastModified;
const retry = await save([...(await read()),addon('B')],stamp);
check(retry.result?.success && (await read()).length===3,'Provider retry merges changes',retry);
const stale = await put(item('shouldRollback'), {...a,...item('show',1,2)});
check(stale.error?.code===10 && !(await get('shouldRollback')), 'Stale write rolls back earlier insert',stale);
const dup = await put(item('dup'),item('dup'));
check(dup.error?.code===2 && !(await get('dup')),'Duplicate IDs rejected',dup);
db.prepare('INSERT INTO library VALUES (?,?,?,?)').run('test','old',JSON.stringify(item('old')),'');
const oldItem = await get('old');
const upgraded = await put(oldItem);
check(upgraded.result?.success && (await get('old'))._watcherRevision!=='legacy','Existing row upgraded in place',upgraded);
const staleOld = await put(oldItem);
check(staleOld.error?.code===10,'Legacy revision can only update once',staleOld);
const cleared = await save([],retry.result?.lastModified);
check(cleared.result?.success && (await read()).length===0, 'Explicit empty collection works',cleared);
const beforeBad = await get('show');
const rejected = await put({...beforeBad, name:'Uncommitted'},item('   '));
check(rejected.error?.code===2 && (await get('show')).name===beforeBad.name,'Invalid batch cannot edit an existing title',rejected);
const mixedProviders = await save([addon('valid'),{manifest:{id:'broken'}}],cleared.result?.lastModified);
check(mixedProviders.error?.code===2 && (await read()).length===0,'Reject a mixed provider list',mixedProviders);
// Build 185 and the web app send no stamp at all: they still edit providers (last write wins).
const legacySave = addons => call('addonCollectionSet',{addons});
await save([addon('base')],(await call('addonCollectionGet',{})).result.lastModified);
const legacy = await legacySave([...(await read()),addon('legacy')]);
check(legacy.result?.success && (await read()).map(e => e.manifest.id).join()==='base,legacy','Older apps without a stamp can still edit providers',legacy);
const legacyBad = await legacySave([{manifest:{id:'broken'}}]);
check(legacyBad.error?.code===2 && (await read()).length===2,'Older apps still cannot save an invalid provider list',legacyBad);
const afterLegacy = await save([...(await read()),addon('new')],legacy.result?.lastModified);
check(afterLegacy.result?.success && (await read()).length===3,'A stamp from an older-app save works for current apps',afterLegacy);
const current = await get('show');
const race = await Promise.all([put({...current,name:'Writer 1'}),put({...current,name:'Writer 2'})]);
check(race.filter(x => x.result?.success).length===1 && race.filter(x => x.error?.code===10).length===1,
      'Two simultaneous writes from one revision have one winner',race);
const total = db.prepare("SELECT COUNT(*) n FROM library WHERE user_id='test'").get().n;
const insert = db.prepare("INSERT INTO library VALUES ('test',?,?,'')");
db.exec('BEGIN');
for (let i=total; i<10000; ++i) insert.run('fill'+i,JSON.stringify(item('fill'+i)));
db.exec('COMMIT');
const full = await put(item('overLimit'));
check(full.error?.code===8 && !(await get('overLimit')),'Stop new titles at capacity',full);
const edit = await put({...await get('show'),name:'At capacity'});
check(edit.result?.success && (await get('show')).name==='At capacity','Allow updates at capacity',edit);
db.close();
console.log((checks-failures) + ' passed, ' + failures + ' failed');
if (failures) process.exitCode = 1;
