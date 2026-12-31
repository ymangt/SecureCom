import assert from 'node:assert/strict';
import test from 'node:test';
import {audit, auditPackage, delivery, PackageCheckpoint, requireComplete, requireStopped} from './ledger.mjs';

function sample(a,b) {
    return [a,b].map((sent,i)=>({sealed:sent,submitted:sent,sent,received:i?a:b,inserted:1}));
}

test('package checkpoint needs a new send from each side, even when all counts match',()=>{
    const first=sample(10,20);
    const watch=new PackageCheckpoint(0,first);
    first[0].sent=11;
    assert.equal(watch.observe(sample(11,20),1,2),false);
    assert.equal(watch.observe(sample(11,21),4,5),true);
    assert.deepEqual(watch.counts(),{polls:2,fresh:1,matched:2});
});

test('package checkpoint uses the preceding poll start as the oldest possible send',()=>{
    for(const age of [15.999,16,16.001]) {
        const watch=new PackageCheckpoint(0,sample(10,20));
        assert.equal(watch.observe(sample(11,20),6,7),false);
        assert.equal(watch.observe(sample(11,21),12,age),age<16);
    }
});

test('package checkpoint does not count a restored older value as fresh progress',()=>{
    const watch=new PackageCheckpoint(0,sample(10,20));
    assert.equal(watch.observe(sample(9,21),1,2),false);
    assert.equal(watch.observe(sample(10,22),3,4),false);
    assert.equal(watch.observe(sample(11,22),5,6),true);
});

test('package checkpoint rejects a fresh matching reply at or beyond the overall deadline',()=>{
    for(const end of [249.999,250,250.001]) {
        const watch=new PackageCheckpoint(0,sample(10,20));
        assert.equal(watch.observe(sample(10,20),240,241),false);
        assert.equal(watch.observe(sample(11,21),248,end),end<250);
    }
});

test('package checkpoint needs matching receipts and a prior decoder insertion on both sides',()=>{
    for(const side of [0,1]) for(const field of ['submitted','sealed','received','inserted']) {
        const watch=new PackageCheckpoint(0,sample(10,20));
        const next=sample(11,21);
        next[side][field]--;
        assert.equal(watch.observe(next,1,2),false);
        assert.deepEqual(watch.counts(),{polls:1,fresh:1,matched:0});
        assert.equal(watch.observe(sample(11,21),4,5),true);
    }
});

// A miniature successful run with independent fields at all three boundaries.
function run(edit=()=>{},external=false,{timed=false,recover=false,immediate=false,plannedMs,inspect,count=timed?4:3}={}) {
    const clients=[[],[]], relay=[], sockets=[];
    const row=(kind,id,ordinal=0,us=0)=>{
        const b=Buffer.alloc(42);
        b[0]=1;
        b[1]=kind;
        b.writeUInt32BE(ordinal,2);
        b.writeUInt32BE(us,6);
        b.fill(id,10);
        return b;
    };
    for(let i=0;i<2;++i) clients[i].push(row(1,88));
    for(let i=0;i<2;++i) {
        for(let j=0;j<count;++j) {
            const id=i*10+j+1;
            clients[i].push(row(2,id,j,j+10),row(4,id));
            clients[1-i].push(row(j>=2?7:8,id,0,20));
            if(j>=2) clients[1-i].push(row(9,id));
            const h=Buffer.from([128,111,0,j,0,0,0,30*j,0,0,0,i+1]);
            sockets.push(h);
            for(const k of [7,1,2]) {
                const b=Buffer.alloc(39);
                b[0]=k;
                b.writeUInt32BE(i+1,1);
                b.writeUInt16BE(j,5);
                b.fill(id,7);
                relay.push(b);
            }
        }
    }
    for(const c of clients) for(let j=0;j<count;++j) c.push(row(14,0),row(16,0));
    if(external) {
        const indicator=Buffer.alloc(39,88);
        indicator[0]=8;
        indicator.writeUInt32BE(1,1);
        indicator.writeUInt16BE(0,5);
        relay.push(indicator);
        for (const row of relay.filter(b=>b[0]===7)) {
            const header=Buffer.from(row);
            header[0]=row.readUInt32BE(1)+8;
            header.writeUInt32BE(row.readUInt16BE(5)+1,1);
            header.writeUInt16BE(20,5);
            relay.push(header);
        }
        const pair=[0,1].map(()=>({generation:1,encoded:3,submitted:3,droppedBeforePacer:0,sent:3,sealed:3,received:3,probes:2,inserted:1}));
        edit(pair,relay,sockets);
        return auditPackage(Buffer.concat(relay),Buffer.concat(sockets),[pair]);
    }
    if(timed) {
        for(const [i,c] of clients.entries()) {
            let sent=0;
            clients[i]=c.flatMap(b=>{
                if(b[1]!==4) return [b];
                const t=10*++sent;
                return [b,stamp(18,t,t+1)];
            });
            if(recover) {
                const next=clients[i].map(row=>{
                    const b=Buffer.from(row);
                    b[0]=2;
                    if(b[1]===18) {
                        for(const p of [2,10]) b.writeBigUInt64BE(b.readBigUInt64BE(p)+200n,p);
                    } else if([2,4,7,8,9].includes(b[1])) b.fill(b[10]+20,10);
                    return b;
                });
                clients[i].push(...next);
            }
            clients[i].push(stamp(19,100,110));
            if(recover) clients[i].push(stamp(19,300,310,2));
        }
        if(recover) {
            relay.push(...relay.map(r=>{
                const b=Buffer.from(r);
                b.writeUInt32BE(b.readUInt32BE(1)+2,1);
                return b.fill(b[7]+20,7);
            }));
            sockets.push(...sockets.map(h=>{
                const b=Buffer.from(h);
                b.writeUInt32BE(b.readUInt32BE(8)+2,8);
                return b;
            }));
        }
    }
    edit(clients,relay,sockets);
    const result=audit(clients.map(a=>Buffer.concat(a)),Buffer.concat(relay),Buffer.concat(sockets),recover?2:1,timed);
    inspect?.(result);
    if(immediate) requireStopped(result,plannedMs);
    else requireComplete(result);
    return result;
}
test('every generated packet maps to its own sender, server and receiver',()=>{
    const {totals}=run();
    assert.equal(totals.length,2);
    for(const t of totals) {
        assert.deepEqual([t.sealed,t.sent,t.serverWrites,t.received,t.withheld,t.inserted],[3,3,3,3,2,1]);
        assert.deepEqual(t.sealUs,[11,12,12]);
        assert.deepEqual(t.openUs,[20,20,20]);
    }
});
for (const [description,change] of [
    ['duplicate sender receipt',c=>c[0].push(c[0][2])],
    ['silent sealed frame',c=>{const b=Buffer.from(c[0][1]);b[5]=3;b[10]=99;c[0].push(b);}],
    ['missing sealed frame',c=>c[0].splice(1,1)],
    ['unexpected submitted digest',c=>c[0][2][11]^=1],
    ['mismatched server sequence',(_c,r)=>r[1][6]++],
    ['duplicate ingress',(_c,r)=>r.push(r[0])],
    ['unaccounted server payload',(_c,r)=>{const b=Buffer.from(r[0]);b[7]^=1;r.push(b);}],
    ['extra server write',(_c,r)=>r.splice(3,0,r[2])],
    ['missing downtrack write',(_c,r)=>r.splice(2,1)],
    ['missing receiver',c=>c[1].splice(1,1)],
    ['duplicate decoder insert',c=>c[0].push(c[0].find(b=>b[1]===9))],
    ['disappeared encoder task',c=>c[0].pop()],
    ['missing decoder insert',c=>c[0].splice(c[0].findIndex(b=>b[1]===9),1)],
    ['unrelated counter',c=>c[0][1][5]=9],
    ['unrelated generation',c=>c[0][1][0]=2],
    ['malformed indicator',c=>{const b=Buffer.from(c[0][0]);b[1]=12;b[10]^=1;c[0].push(b);}],
    ['unverified blank',c=>{const b=Buffer.from(c[0][0]);b[1]=12;c[0].push(b);}],
    ['malformed time field',c=>c[0][1].writeUInt32BE(0xffffffff,6)],
    ['truncated row',c=>c[0].push(Buffer.alloc(1))],
    ['late send',c=>c[0][2][1]=5],
    ['late decode',c=>c[0].find(b=>b[1]===9)[1]=10],
]) test('refuse '+description,()=>assert.throws(()=>run(change),e=>!!e.receiptStage));

// Keep all other counts, packet kinds and boundaries intact. Each mutation
// must reach its own check even if a later aggregate would also reject it.
for (const [description,stage,change] of [
    ['wrong receiver direction','receive-without-write',clients=>{
        const received=clients.map(rows=>rows.filter(b=>[7,8,9].includes(b[1])));
        for(const i of [0,1]) clients[i]=clients[i].filter(b=>![7,8,9].includes(b[1])).concat(received[1-i]);
    }],
    ['wrong receiver kind','unauthorized-insert',c=>c[0].find(b=>b[1]===7)[1]=8],
    ['missing header','missing-socket',(_c,_r,s)=>s.pop()],
    ['partial header','socket-framing',(_c,_r,s)=>s.push(s[0].subarray(0,11))],
    ['duplicate header','socket-reuse',(_c,_r,s)=>s.push(Buffer.from(s[0]))],
    ['unrelated unique header','socket-extra',(_c,_r,s)=>{
        const header=Buffer.from(s[0]);
        header.writeUInt16BE(300,2);
        s.push(header);
    }],
]) test('isolate '+description,()=>assert.throws(()=>run(change),{receiptStage:stage}));

test('the uninstrumented consumer has separate keyless server evidence',()=>{
    const r=run(undefined,true);
    assert.deepEqual(r.totals.map(t=>[t.sent,t.ingress,t.writes,t.unobservedAtClose]),[[3,3,3,0],[3,3,3,0]]);
});
for(const [description,change] of [
    ['clear Opus',(_p,r)=>r.at(-1)[0]=11],
    ['replacement with unrelated digest',(_p,r)=>r.at(-1)[7]++],
    ['mixed slots',(_p,r)=>r.at(-1)[0]=9],
    ['counter reused',(_p,r)=>r.at(-1).writeUInt32BE(2,1)],
    ['missing encoder result',p=>p[0].encoded++],
    ['missing sender',p=>p[1].sent--],
    ['unobserved protected output',p=>p[0].sealed++],
    ['receiver increase',p=>p[0].received++],
    ['no indicator',(_p,r)=>r.splice(18,1)],
    ['unaccounted write',(_p,r)=>r.push(r[2])],
    ['missing ingress',(_p,_r,s)=>s.pop()],
    ['truncated ingress',(_p,_r,s)=>s.push(s[0].subarray(0,11))],
]) test('public package check refuses '+description,()=>assert.throws(()=>run(change,true),e=>!!e.receiptStage));

// Use ticks that would lose precision if the reader converted them to Number.
function stamp(kind,start,end,generation=1) {
    const row=Buffer.alloc(42);
    row[0]=generation;
    row[1]=kind;
    row.writeBigUInt64BE((1n<<60n)+BigInt(start),2);
    row.writeBigUInt64BE((1n<<60n)+BigInt(end),10);
    return row;
}
function lastSend(c) { return c.findLastIndex(b=>b[1]===18); }

test('stop clocks preserve both directions and never enter the report',()=>{
    const result=run(undefined,false,{timed:true});
    for(const t of result.totals) {
        assert.deepEqual(t.timing,{all:{before:4,overlap:0,after:0},
            missing:{before:0,overlap:0,after:0},localOverlap:0,lost:[]});
    }
    assert(!JSON.stringify(result).includes('1152921504606'));
});
for(const [start,end,when] of [
    [38,39,'before'],[39,40,'overlap'],[40,42,'overlap'],[41,43,'overlap'],[42,43,'after']
]) test('a controlled ending rejects an unmatched tail when the handoff is '+when+' the peer stop at '+start,()=>{
    let examined=false;
    assert.throws(()=>run(c=>{
        c[0][lastSend(c[0])]=stamp(18,start,end);
        c[1][c[1].length-1]=stamp(19,40,41);
        c[1]=c[1].filter(b=>![7,9].includes(b[1]) || b[10]!==4);
    },false,{timed:true,inspect:({totals:[tx,rx]})=>{
        assert.equal(tx.timing.missing[when],1);
        assert.equal(tx.unreceived,1);
        assert.equal(rx.unreceived,0);
        assert.equal(tx.sent,tx.serverWrites);
        assert.equal(tx.received,tx.sent-1);
        assert.deepEqual(tx.timing.lost,[{beforeNs:40-end,afterNs:start-41}]);
        examined=true;
    }}),{receiptStage:'downstream-gap'});
    assert(examined);
});
test('local stop overlapping a handoff is distinct from a later start',()=>{
    const r=run(([a])=>{a[a.length-1]=stamp(19,41,42);},false,{timed:true});
    assert.equal(r.totals[0].timing.localOverlap,1);
    assert.equal(r.totals[1].timing.localOverlap,0);
});
test('recovery checks each handoff against its own generation',()=>{
    const {totals}=run(undefined,false,{timed:true,recover:true});
    assert.deepEqual(totals.map(t=>[t.g,t.slot,t.timing.all.before]),[[1,1,4],[1,2,4],[2,1,4],[2,2,4]]);
});
for(const [name,stage,edit] of [
    ['a stop before the first return','stop-chronology',a=>a[a.length-1]=stamp(19,109,310,2)],
    ['a reused clock from the previous call','old-generation',a=>a[lastSend(a)]=stamp(18,40,41,2)],
    ['a missing final stop','stop-count',a=>a.pop()],
]) test('recovery rejects '+name,()=>{
    assert.throws(()=>run(([a])=>edit(a),false,{timed:true,recover:true}),{receiptStage:stage});
});
for(const [name,stage,edit] of [
    ['undeclared generation','late-or-invalid',a=>a[0][0]++],
    ['missing handoff','send-clock',a=>a.splice(lastSend(a),1)],
    ['mixed generation','send-clock',a=>a[lastSend(a)][0]++],
    ['extra handoff','late-or-invalid',a=>a.splice(lastSend(a),0,stamp(18,39,40))],
    ['zero clock','clock-fields',a=>a[lastSend(a)].writeBigUInt64BE(0n,2)],
    ['reversed interval','clock-fields',a=>a[lastSend(a)]=stamp(18,50,49)],
    ['unexpected payload','clock-fields',a=>a.at(-1)[41]++],
    ['duplicate stop','stop-order',a=>a.push(a.at(-1))],
    ['missing stop','stop-count',a=>a.pop()],
    ['event after footer','stop-trailer',a=>a.push(a[0])],
    ['send after local stop','after-local-stop',a=>a[lastSend(a)]=stamp(18,111,112)],
    ['opened after peer stop','opened-after-stop',a=>{
        a[lastSend(a)]=stamp(18,34,35);
        a[a.length-1]=stamp(19,38,39);
    }],
]) test('stop comparison rejects '+name,()=>{
    assert.throws(()=>run(([a])=>edit(a),false,{timed:true}),{receiptStage:stage});
});

// Lose frames from slot 1 only. Every other count, clock and receipt matches,
// so that the immediate stop limits alone decide the result.
const PEER=[50_000_000,50_100_000];
function immediate({sends,lose=[4],plannedMs,edit,count}) {
    let row;
    const go=()=>run((c,relay,sockets)=>{
        const at=c[0].flatMap((b,i)=>b[1]===18?[i]:[]).slice(-sends.length);
        for(const [i,[start,end]] of sends.entries()) c[0][at[i]]=stamp(18,start,end);
        c[0][c[0].length-1]=stamp(19,120_000_000,120_100_000);
        c[1][c[1].length-1]=stamp(19,...PEER);
        c[1]=c[1].filter(b=>![7,9].includes(b[1]) || !lose.includes(b[10]));
        edit?.(c,relay,sockets);
    },false,{timed:true,immediate:true,plannedMs,count,inspect:({totals})=>{row=totals[0];}});
    return {go,row:()=>row};
}
function allowed(options,lost) {
    const {go,row}=immediate(options);
    go();
    assert.equal(delivery(row(),options.plannedMs),'explained');
    assert.deepEqual(row().timing.lost,lost);
    // The missing frames never become deliveries.
    assert.equal(row().unreceived,lost.length);
    assert.equal(row().received,row().sent-lost.length);
}
function refused(options,why) {
    const {go,row}=immediate(options);
    assert.throws(go,{receiptStage:'downstream-gap'});
    assert.equal(delivery(row(),options.plannedMs),'unexplained');
    why?.(row());
}

test('an immediate stop with every frame delivered is complete',()=>{
    const {go,row}=immediate({sends:[],lose:[]});
    go();
    assert.equal(delivery(row()),'complete');
});
test('an immediate stop allows a last frame up to 0.4 ms before the peer stop',()=>{
    allowed({sends:[[49_500_000,49_600_000]]},[{beforeNs:400_000,afterNs:-600_000}]);
    refused({sends:[[49_500_000,49_599_999]]},r=>assert.equal(r.timing.lost[0].beforeNs,400_001));
});
test('an immediate stop allows a last frame up to one frame after the peer stop',()=>{
    allowed({sends:[[70_100_000,70_200_000]]},[{beforeNs:-20_200_000,afterNs:20_000_000}]);
    refused({sends:[[70_100_001,70_200_000]]},r=>assert.equal(r.timing.lost[0].afterNs,20_000_001));
});
test('a planned gap extends only the limit after the peer stop',()=>{
    allowed({sends:[[94_100_000,94_200_000]],plannedMs:24},[{beforeNs:-44_200_000,afterNs:44_000_000}]);
    refused({sends:[[94_100_001,94_200_000]],plannedMs:24});
    refused({sends:[[49_500_000,49_599_999]],plannedMs:24});
});
test('every frame in the tail has to meet the limits',()=>{
    const last=[60_000_000,60_100_000];
    allowed({sends:[[49_900_000,49_950_000],last],lose:[4,5],count:5},
        [{beforeNs:50_000,afterNs:-200_000},{beforeNs:-10_100_000,afterNs:9_900_000}]);
    refused({sends:[[40_000_000,40_100_000],last],lose:[4,5],count:5});
});
test('a gap before a later received frame is unexplained at any time',()=>{
    refused({sends:[[49_800_000,49_850_000],[49_900_000,49_950_000]],lose:[3]},r=>assert.equal(r.tailOnly,false));
});
test('a tail frame the server never wrote is missing in the same way',()=>{
    const sends=[[60_000_000,60_100_000]];
    const remove=(_c,relay)=>{
        for(let i=relay.length-1;i>=0;i--) if(relay[i][7]===4 && relay[i][0]!==7) relay.splice(i,1);
    };
    const {go,row}=immediate({sends,edit:remove});
    go();
    assert.equal(delivery(row()),'explained');
    assert.deepEqual([row().sent,row().serverWrites,row().unwritten,row().unreceived],[4,3,1,1]);
    // A second server write is not explained by either phone's stop.
    refused({sends,edit:(_c,relay)=>relay.push(Buffer.from(relay.find(r=>r[7]===4 && r[0]===2)))});
});
test('a missing timestamp cannot explain a missing frame',()=>{
    const row={unreceived:1,irregular:0,unwritten:0,tailOnly:true};
    assert.equal(delivery(row),'unexplained');
    assert.equal(delivery({...row,timing:{lost:[]}}),'unexplained');
});
