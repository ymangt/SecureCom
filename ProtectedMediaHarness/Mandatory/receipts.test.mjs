import test from 'node:test';
import assert from 'node:assert/strict';
import {RelayReceipts, SocketReceipts, digest, reconcile} from './receipts.mjs';

const wire=Buffer.from('one test record').toString('base64');
function record(kind,seq=65535,source=43,payload=wire) {
    const frame=Buffer.alloc(39);
    frame[0]=kind;
    frame.writeUInt32BE(source,1);
    frame.writeUInt16BE(seq,5);
    Buffer.from(digest(payload),'hex').copy(frame,7);
    return frame;
}
function trial(...events) {
    const relay=new RelayReceipts();
    const batch=Buffer.concat(events.length ? [record(7),...events] :
        [record(7,1,10),record(1,1,10),record(2)]);
    relay.ingest(batch.subarray(0,7));
    relay.ingest(batch.subarray(7,45));
    relay.ingest(batch.subarray(45));
    return {relay,scenario:'signal',instrumented:true,sent:[{wire}],received:[{wire}],
        report:{counts:{missingReceiver:0,disrupted:0},observations:{
            network:[[43,65535,false]],arrivals:[[wire,65535,false]],refused:[]}}};
}
const rejects=t=>assert.throws(()=>reconcile(t),/^Error: receipts$/);

test('partial and coalesced records, with translated SSRC and sequence',()=>{
    assert.equal(reconcile(trial()).opened,1);
});
test('a successful open cannot substitute for an absent, malformed or duplicate SFU observation',()=>{
    for (const records of [[record(1)],[record(2)],[record(2),record(1)],[record(0),record(2)],
        [record(1),record(2),record(2)],[record(1),record(2).subarray(0,38)],
        [record(1),record(2,65535,43,'Yg==')]]) rejects(trial(...records));
});
test('mismatched streams, missing packets, double dispositions and forged extras fail',()=>{
    for (const mutate of [
        x=>x.network.pop(),x=>x.network.push(x.network[0]),x=>x.network[0][0]++,
        x=>x.arrivals.pop(),x=>x.arrivals[0][1]--,x=>x.arrivals.push(['Yg==',1,false]),
        x=>x.refused.push([wire,true]),x=>x.arrivals[0][2]=true,x=>x.network[0][2]=true
    ]) {
        const t=trial();
        mutate(t.report.observations);
        rejects(t);
    }
    const t=trial();
    t.received=[];
    rejects(t);
});
test('a local rejection and a post-close refusal are disjoint from opens',()=>{
    for (const [scenario,auth] of [['negative',true],['signal',false],['signal',true]]) {
        const t=trial();
        t.scenario=scenario;
        t.received=[];
        t.report.observations.refused=[[wire,auth]];
        if (auth && scenario==='signal') rejects(t);
        else assert.equal(reconcile(t)[auth?'authentication':'closed'],1);
    }
});
test('a removed receiver requires the corresponding native callback on the targeted side',()=>{
    for (const detached of [true,false]) for (const count of [0,1]) {
        const t=trial();
        t.received=[];
        t.scenario='receiver';
        t.detached=detached;
        t.report.observations.arrivals[0][2]=true;
        t.report.counts.missingReceiver=count;
        if (detached && count) assert.equal(reconcile(t).missing,1);
        else rejects(t);
    }
});
test('a deliberate pre-SRTP drop requires exact SFU and incoming header evidence',()=>{
    const t=trial();
    t.received=[];
    t.scenario='blackout';
    t.report.observations.arrivals=[];
    t.report.counts.disrupted=1;
    rejects(t);
    t.relay=trial().relay;
    t.report.observations.network[0][2]=true;
    assert.equal(reconcile(t).blackout,1);
    t.relay=null;
    assert.equal(reconcile(t).unobserved,1);
});
test('the published binary cannot prove receive when its decryptor was detached',()=>{
    const t=trial();
    t.scenario='receiver';
    t.instrumented=false;
    t.received=[];
    t.report.observations={network:[],arrivals:[],refused:[]};
    t.report.inbound={packets:1,bytes:Buffer.byteLength(wire,'base64'),source:43,lost:0};
    rejects(t);
    t.detached=true;
    t.relay=trial().relay;
    assert.equal(reconcile(t).serverOnly,1);
    t.relay=null;
    assert.equal(reconcile(t).unobserved,1);
});

test('published detached aggregate must agree on source, loss, packet and byte totals',()=>{
    for (const field of ['packets','bytes','source','lost']) {
        const t=trial();
        t.scenario='receiver';
        t.instrumented=false;
        t.detached=true;
        t.received=[];
        t.report.observations={network:[],arrivals:[],refused:[]};
        t.report.inbound={packets:1,bytes:Buffer.byteLength(wire,'base64'),source:43,lost:0};
        ++t.report.inbound[field];
        rejects(t);
    }
});
test('blackout retries must match the same SFU payload and can only reach a closed gate',()=>{
    for (const variant of ['valid','wrong-header','extra','missing','open']) {
        const t=trial(record(1),record(2),record(2,variant==='wrong-header'?1:65535));
        t.scenario='blackout';
        const obs=t.report.observations;
        obs.network.unshift([43,65535,true]);
        t.report.counts.disrupted=1;
        if (variant==='missing') obs.network.pop();
        if (variant==='extra') obs.network.unshift([43,65535,true]);
        if (variant!=='open') {
            t.received=[];
            obs.refused=[[wire,false]];
        }
        if (variant==='valid') {
            const out=reconcile(t);
            assert.equal(out.restored,1);
            assert.equal(out.closed,1);
            assert.equal(out.serverWrites,2);
            assert.equal(out.blackout,0);
        } else rejects(t);
    }
});
test('generation closeout rejects unused, duplicated and late receipts',()=>{
    for (const extra of [record(1,10,2,'YQ=='),record(2,11,2,'YQ=='),record(2)]) {
        const t=trial();
        reconcile(t);
        t.relay.ingest(extra);
        assert.throws(()=>t.relay.closeout(),/^Error: receipts$/);
        assert.throws(()=>t.relay.begin(),/^Error: receipts$/);
    }
    const t=trial();
    reconcile(t);
    rejects(t);
    t.relay.closeout();
    t.relay.ingest(record(2));
    assert.throws(()=>t.relay.finish(),/^Error: receipts$/);
});
test('only the negotiated exact server blank is exempt from client sends',()=>{
    const blank=Buffer.from(digest('YQ=='),'hex').toString('base64');
    const t=trial();
    t.relay=new RelayReceipts();
    t.relay.begin([blank,blank]);
    t.relay.ingest(Buffer.concat([record(7),record(1),record(2),record(2,11,12,'YQ=='),record(5,12,12,'YQ==')]));
    t.report.observations.network.push([12,11,false]);
    t.report.counts.blanks=1;
    reconcile(t);
    assert.deepEqual(t.relay.closeout(),{writes:1,failed:1});
    t.relay.ingest(record(2,12,12,'YQ=='));
    t.relay.begin([blank]);
    t.relay.ingest(record(1,11,12,'YQ=='));
    assert.throws(()=>t.relay.closeout(),/^Error: receipts$/);
});
test('unused datagrams and absent abrupt-stop evidence fail',()=>{
    const t=trial();
    t.report.observations.network.push([43,0,false]);
    rejects(t);
    const a=trial();
    a.scenario='duplex';
    a.received=[];
    rejects(a);
});

test('server mute requires an exact drop on that downtrack and no write or arrival',()=>{
    for (const fault of ['none','source','sequence','absent','arrival','wrong-case','also-written']) {
        const entries=[record(1)];
        if (fault!=='absent') entries.push(record(3,fault==='sequence'?10:65535,fault==='source'?13:43),record(6));
        if (fault==='also-written') entries.push(record(2));
        const t=trial(...entries);
        t.scenario=fault==='wrong-case'?'disconnect':'serverMute';
        if (fault!=='arrival') {
            t.received=[];
            t.report.observations.network=[];
            t.report.observations.arrivals=[];
        }
        if (fault==='none') {
            assert.equal(reconcile(t).muted,1);
            t.relay.closeout();
        } else rejects(t);
    }
});

test('disconnect distinguishes an observed nonwritable track or failed write from no evidence',()=>{
    for (const kind of [0,3,4,5]) {
        const t=trial(record(1),...(kind?[record(kind)]:[]),...(kind===4?[record(6)]:[]));
        t.scenario='disconnect';
        t.received=[];
        t.report.observations.network=[];
        t.report.observations.arrivals=[];
        if (kind<4) rejects(t);
        else assert.equal(reconcile(t)[kind===4?'unwritable':'writeFailed'],1);
    }
});

test('no fanout or a buffered packet requires real ingress at forced teardown',()=>{
    for (const outcome of ['noSubscriber','bufferOnly','absent','wrong-stream','wrong-scenario']) {
        const t=trial();
        t.relay=new RelayReceipts();
        t.scenario=outcome==='wrong-scenario'?'signal':'disconnect';
        t.received=[];
        t.report.observations.network=[];
        t.report.observations.arrivals=[];
        if (outcome!=='absent') t.relay.ingest(record(7));
        if (outcome!=='bufferOnly') t.relay.ingest(record(6,outcome==='wrong-stream'?0:65535));
        if (['noSubscriber','bufferOnly'].includes(outcome)) assert.equal(reconcile(t)[outcome],1);
        else rejects(t);
    }
});

function header(seq,tick,source=43) {
    const bytes=Buffer.alloc(12);
    bytes[0]=128;
    bytes[1]=111;
    bytes.writeUInt16BE(seq,2);
    bytes.writeUInt32BE(tick,4);
    bytes.writeUInt32BE(source,8);
    return bytes;
}
test('a socket receipt needs the sender source and exact encoder timestamp',()=>{
    for (const variant of ['valid','missing','source','seq','tick','duplicate','extra','partial']) {
        const t=trial(), socket=new SocketReceipts();
        t.relay=new RelayReceipts(socket);
        t.sent[0]={wire,passes:1,senderSource:43,senderTimestamp:12345};
        t.relay.ingest(Buffer.concat([record(7),record(1),record(2)]));
        const h=header(variant==='seq'?0:65535,variant==='tick'?12346:12345,variant==='source'?42:43);
        if (variant!=='missing') {
            socket.ingest(h.subarray(0,5));
            socket.ingest(h.subarray(5));
        }
        if (variant==='duplicate') socket.ingest(h);
        if (variant==='extra') socket.ingest(header(0,13305));
        if (variant==='partial') socket.ingest(h.subarray(0,11));
        const verify=()=>{reconcile(t); t.relay.closeout();};
        if (variant==='valid') verify();
        else assert.throws(verify,/^Error: receipts$/);
    }
});
test('only a contiguous forced-disconnect tail can end at the socket, without an open',()=>{
    for (const variant of ['valid','orphan','gap','timestamp','source','unpaced','wrong-case','other-generation']) {
        const t=trial(), socket=new SocketReceipts();
        t.relay=new RelayReceipts(socket);
        t.scenario=variant==='wrong-case'?'blackout':'disconnect';
        const next={wire:'YQ==',passes:variant==='unpaced'?0:1,senderSource:43,senderTimestamp:1000};
        t.sent=[{wire,passes:1,senderSource:43,senderTimestamp:40},next];
        socket.ingest(header(65535,40));
        t.relay.ingest(Buffer.concat([record(7),record(1),record(2)]));
        if (variant==='other-generation') {
            t.relay.lookup(digest(wire),false,t.scenario,t.sent[0]);
            t.relay.closeout();
            t.relay.begin();
            t.sent=[next];
            t.received=[];
            t.report.observations.network=[];
            t.report.observations.arrivals=[];
        }
        if (variant==='orphan') t.sent.reverse();
        socket.ingest(header(variant==='gap'?1:0,variant==='timestamp'?999:1000,variant==='source'?1:43));
        if (variant!=='valid') rejects(t);
        else {
            const result=reconcile(t);
            assert.equal(result.socketOnly,1);
            assert.equal(result.opened,1);
            assert.equal(result.serverWrites,1);
            t.relay.closeout();
        }
    }
});
