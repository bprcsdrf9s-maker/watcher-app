// Run from the root of a trusted Watcher checkout with Node.js 24.
// node /path/to/Watcher-188-Stress.mjs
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
// Contention simulation using local SQLite. The adapter serializes each batch.
const first = await put(item('title'));
if(!first.result?.success) throw new Error('Fixture could not be saved');
let successes = 0, conflicts = 0;
for (let i=0; i<100; i++) {
  const snapshot = await get('title');
  const writes = Array.from({length:8},(_,j)=>({...snapshot,name:'round'+i+'-'+j}));
  const replies = await Promise.all(writes.map(row=>put(row)));
  const winners = writes.filter((row,j)=>replies[j].result?.success);
  const rejected = replies.filter(r=>r.error?.code===10).length;
  const after = await get('title');
  if (winners.length!==1 || rejected!==7 || winners[0].name!==after.name) throw new Error('Race failed in round '+i);
  successes += winners.length;
  conflicts += rejected;
}
console.log('100 rounds, 800 library edits. Accepted '+successes+', rejected '+conflicts+' stale updates.');
const Clock = Date;
const ms = Clock.parse('2026-12-31T23:59:59.990Z');
globalThis.Date = class extends Clock {
  constructor(...args) { if(args.length) super(...args); else super(ms); }
  static now() { return ms; }
};
let previous='', faults=0;
try {
  for (let i=0; i<1000; i++) {
    const reply = await call('addonCollectionSet',{addons:[],...(i%2 ? {}:{lastModified:previous})});
    if(!reply.result?.success) throw new Error('Provider write failed at '+i);
    const stamp = reply.result.lastModified;
    if (stamp<=previous) faults++;
    previous=stamp;
  }
} finally { globalThis.Date=Clock; db.close(); }
console.log('1,000 alternating modern and legacy provider writes under a fixed clock. Repeated or decreasing stamps: '+faults);
if(faults) process.exitCode=1;
