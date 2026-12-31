import { suite, otherSuite } from './peer-tls-profile.mjs';
import test from 'node:test';
import assert from 'node:assert/strict';
import { RelayLane, parsePush } from './peer-tls-relay.mjs';

const id = '00000000-0000-4000-9000-000000000001';
const packet = (seq, data='YQ==') => ({protocol:'sc3', suite, callID:id, seq, data});
const bytes = obj => Buffer.from(JSON.stringify(obj));

test('opaque retry, duplicate read and monotone delivery', async () => {
    const q = new RelayLane(id);
    const wait = q.pull(id, 0);
    assert.equal(q.push(packet(1)), 1);
    assert.equal(q.push(packet(1)), 1);
    const first = await wait;
    assert.deepEqual(first, {seq:1, data:'YQ=='});
    assert.deepEqual(await q.pull(id,0), first);
    first.data = 'ignored';
    assert.equal(q.push(packet(2)), 2);
    assert.equal((await q.pull(id,0)).data,'YQ==');
    assert.equal((await q.pull(id,1)).seq,2);
    assert.equal(await q.pull(id,2,{timeout:1}), null);
    assert.equal(q.depth,0);
    assert.equal(q.peak,2);
    q.close();
});

test('conflict, gap, stale cursor, wrong call and future acknowledgment fail closed', async () => {
    for (const invalid of [q=>q.push(packet(1,'Yg==')), q=>q.push(packet(3)),
        q=>q.push({...packet(2),callID:'other'}), q=>q.pull(id,1), q=>q.pull('other',0)]) {
        const q = new RelayLane(id);
        q.push(packet(1));
        await assert.rejects(async () => invalid(q));
        assert.equal(q.depth,0);
        assert.throws(()=>q.push(packet(2)));
    }
    const q = new RelayLane(id);
    q.push(packet(1));
    q.push(packet(2));
    await q.pull(id,0);
    await q.pull(id,1);
    await assert.rejects(q.pull(id,0));
    assert.equal(q.depth,0);
});

test('eight unacknowledged pushes bound storage, retry after drain', async () => {
    const q = new RelayLane(id);
    for(let i=1;i<=8;i++) q.push(packet(i,Buffer.alloc(8192).toString('base64')));
    assert.throws(()=>q.push(packet(9)), /full/);
    assert.equal(q.depth,8);
    await q.pull(id,0);
    await q.pull(id,1);
    assert.equal(q.push(packet(9)),9);
    assert.equal(q.peak,8);
    q.close();
    assert.equal(q.depth,0);
});

test('cancellation, competing wait, deadline and shutdown leave no stale delivery',async()=>{
    for(const action of ['abort','close','compete','expire']) {
        let now = 0;
        const q = new RelayLane(id,()=>now,10);
        const c = new AbortController();
        const waiting = assert.rejects(q.pull(id,0,{signal:c.signal}));
        if(action==='abort') c.abort();
        if(action==='close') q.close();
        if(action==='compete') await assert.rejects(q.pull(id,0));
        if(action==='expire') { now=10; assert.throws(()=>q.push(packet(1))); }
        await waiting;
        assert.equal(q.depth,0);
        assert.throws(()=>q.push(packet(1)));
    }
});

test('strict fixture envelope, canonical binary and exact encoded ceilings',()=>{
    for(const n of [16383,16384,16385]){
        const valid = bytes(packet(1,Buffer.alloc(8192).toString('base64')));
        const body = Buffer.concat([valid, Buffer.alloc(n-valid.length,32)]);
        if(n>16384) assert.throws(()=>parsePush(body));
        else assert.equal(parsePush(body).seq,1);
    }
    for(const data of ['','AA','AB==','AA===','AA==\n','_w==',Buffer.alloc(8193).toString('base64')])
        assert.throws(()=>parsePush(bytes(packet(1,data))));
    for(const seq of [0,-1,1.5,2**32,'1',null]) assert.throws(()=>parsePush(bytes(packet(seq))));
    for(const value of [{...packet(1), extra:1},{...packet(1),suite:otherSuite},{...packet(1),protocol:'sc2'}])
        assert.throws(()=>parsePush(bytes(value)));
    for(const item of ['"seq":1,"seq":1','"se\\u0071":1,"seq":1','"seq":1e0','"seq":1.0'])
        assert.throws(()=>parsePush(Buffer.from(JSON.stringify(packet(1)).replace('"seq":1',item))));
    assert.throws(()=>parsePush(Buffer.from([255])));
});

test('a wakeup does not admit a second pull before the first delivery finishes', async()=>{
    const q = new RelayLane(id);
    const delivery = q.pull(id,0);
    q.push(packet(1));
    const concurrent = q.pull(id,0);
    const results = await Promise.allSettled([delivery,concurrent]);
    assert.deepEqual(results.map(r=>r.status),['rejected','rejected']);
    assert.equal(q.depth,0);
});
