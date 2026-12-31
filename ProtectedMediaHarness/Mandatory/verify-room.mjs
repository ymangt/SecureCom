// Only test processes have access to this pipe. Emit aggregate counters and timings only.
import { spawn } from 'node:child_process';
import { createDecipheriv, hkdfSync, randomBytes } from 'node:crypto';
import { createInterface } from 'node:readline';
import { createServer, createConnection } from 'node:net';
import { once } from 'node:events';
import { digest, reconcile } from './receipts.mjs';
import { analyze } from './markers.mjs';
import { resolve } from 'node:path';
import { setTimeout as wait } from 'node:timers/promises';
import { syntheticAudio } from '../../scripts/synthetic-audio.mjs';

function require(ok, reason) {
    if (!ok) throw new Error(reason);
}
// Disposable tunnel for this fixture's loopback signaling sockets only.
// Drop both connections during live audio, then reuse the listener for rejoin.
async function signaling(port) {
    const connections=new Set();
    const server=createServer(client=>{
        const upstream=createConnection({host:'127.0.0.1',port});
        connections.add(client);
        for (const socket of [client,upstream]) {
            socket.on('error',()=>socket.destroy());
            socket.on('close',()=>{
                connections.delete(client);
                client.destroy(); upstream.destroy();
            });
        }
        client.pipe(upstream).pipe(client);
    });
    server.listen(0,'127.0.0.1');
    await once(server,'listening');
    const cut=()=>{for(const socket of connections) socket.destroy();};
    return {
        port:server.address().port,
        interrupt(){ require(connections.size>=2,'transport'); cut(); },
        close(){cut();server.close();}
    };
}

function peer(id, children, profile) {
    const path = resolve('build/Phase1B/mandatory', profile+'-iphonesimulator');
    const proc = spawn('xcrun', ['simctl', 'spawn', id, path], {timeout: 60000});
    children.add(proc);
    proc.stdin.on('error', () => {});
    proc.stderr.resume();
    const done = new Promise(resolveDone => {
        proc.once('error', () => resolveDone(false));
        proc.once('close', code => { children.delete(proc); resolveDone(code === 0); });
    });
    const lines = createInterface({input: proc.stdout})[Symbol.asyncIterator]();
    return {
        done,
        send(step, data = {}) { proc.stdin.write(JSON.stringify({...data, step})+'\n'); },
        async read(step) {
            for (;;) {
                const next = await lines.next();
                require(!next.done, 'peer stopped');
                if (!next.value.startsWith('{')) continue;
                const packet = JSON.parse(next.value);
                if (packet.step === 'failed' && /^[a-z]{1,15}$/.test(packet.stage)) {
                    console.error('Peer stopped during', packet.stage);
                }
                require(packet.step === step, 'order');
                return packet;
            }
        }
    };
}

// Independent suite 5 receiver. Use the exact native ciphertext, including the
// header as AAD. No clear fallback on a failed open.
function receiver(base, id, profile) {
    if (profile==='clear') return wire=>wire;
    if (profile==='gcm') {
        const key=hkdfSync('sha256',base,Buffer.from('LKFrameEncryptionKey'),Buffer.alloc(128),32);
        let source, last, span=0;
        return (wire,ordinal)=>{
            require(wire.length>30 && wire.at(-2)===12 && wire.at(-1)===0,'header');
            const iv=wire.subarray(-14,-2);
            require(((iv.readUInt32BE(4)-iv.readUInt32BE(8))>>>0)===ordinal,'counter');
            const open=createDecipheriv('aes-256-gcm',key,iv);
            open.setAAD(wire.subarray(0,1));
            open.setAuthTag(wire.subarray(-30,-14));
            let opus;
            try { opus=Buffer.concat([wire.subarray(0,1),open.update(wire.subarray(1,-30)),open.final()]); }
            catch {return null;}
            const ssrc=iv.readUInt32BE(0), tick=iv.readUInt32BE(4);
            const delta=last===undefined ? 0 : (tick-last)>>>0;
            require(ssrc && (last===undefined || (source===ssrc && delta && span+delta<2**31)),'clock');
            source=ssrc;
            last=tick;
            span+=delta;
            return opus;
        };
    }
    const suffix = Buffer.alloc(10);
    suffix.writeBigUInt64BE(BigInt(id));
    suffix.writeUInt16BE(5,8);
    const expand = (label, n) => Buffer.from(hkdfSync('sha512', base, Buffer.alloc(0),
        Buffer.concat([Buffer.from('SFrame 1.0 Secret '+label+' '), suffix]),n));
    const key = expand('key',32), salt = expand('salt',12);
    return (wire, ordinal) => {
        const n = wire[0]&8 ? 1+(wire[0]&7)+1 : 1;
        require(wire[0]>>4 === id && n<=5 && wire.length>n+16, 'header');
        const counter = n===1 ? wire[0]&7 : wire.readUIntBE(1,n-1);
        require(counter === ordinal && (n===1 || (counter>=8 && wire[1]!==0)), 'counter');
        const nonce = Buffer.from(salt);
        nonce.writeBigUInt64BE(nonce.readBigUInt64BE(4)^BigInt(counter),4);
        const open = createDecipheriv('aes-256-gcm',key,nonce);
        open.setAuthTag(wire.subarray(-16));
        open.setAAD(wire.subarray(0,n));
        try {
            return Buffer.concat([open.update(wire.subarray(n,-16)),open.final()]);
        } catch { return null; }
    };
}
function percentiles(data) {
    data.sort((a,b)=>a-b);
    return [50,95,99].map(p=>data[Math.ceil(data.length*p/100)-1]).join('/');
}
function checkBoundaryCounts(c,instrumented) {
    require(Boolean(c.instrumented)===instrumented,'variant');
    if (instrumented) {
        require(c.encoded===c.sealed+c.discarded+c.transitioned,'encoder balance');
        require(c.drainTimeout===0 && c.joinedSend<=c.sent && c.joinedInsert<=c.inserted,'boundaries');
        const matches=c.sent===c.network+c.repeats && c.inserted===c.neteq && c.late===0 &&
            c.zero===c.renderMute;
        if (!matches) console.error('boundary discrepancies','transport',c.network+c.repeats-c.sent,
            'decoder',c.neteq-c.inserted,'late',c.late,'unchecked buffers',c.renderMute-c.zero,'reason',c.reason);
        require(matches,'boundaries');
    }
}

// A terminal fault can strand packets. Check every local seal and every
// received frame individually, and report the unconfirmed tail separately.
function checkTerminal(pair,keys,profile,instrumented,scenario,probesOnly,reports,relay,fault) {
    for (const [slot,sender] of pair.entries()) {
        const target=pair[1-slot];
        const c=sender.counts;
        checkBoundaryCounts(c,instrumented);
        const out=sender.records.filter(r=>r.out);
        const received=target.records.filter(r=>!r.out);
        const open=receiver(keys[slot],slot+1,profile);
        require(c.reason && out.length===c.sealed && received.length===target.counts.opened,'accounting');
        if (probesOnly) require(!c.capture && !c.render && !c.delivered && !c.neteq &&
            sender.records.every(r=>r.probe),'boundaries');
        for (const [i,r] of out.entries()) {
            require(i===r.counter && open(Buffer.from(r.wire,'base64'),i)?.equals(Buffer.from(r.opus,'base64')),
                    'recovery');
        }
        const sent=instrumented?out.filter(r=>r.passes):out;
        if (instrumented) {
            require(sent.length===c.network && sent.every((r,i)=>r===out[i]),'terminal send');
            require(received.filter(r=>r.passes).length===target.counts.inserted,'terminal insert');
        }
        require(received.every((r,i)=>r.wire===sent[i]?.wire && r.opus===sent[i].opus &&
            r.counter===sent[i].counter && r.probe===sent[i].probe && (!r.probe || !r.passes)),'transport');
        const report=reports[1-slot];
        checkBoundaryCounts(report.counts,instrumented);
        const result=reconcile({sent,received,report,relay,scenario,instrumented,detached:scenario==='receiver' && slot!==fault});
        require(result.authentication===Number(slot!==fault && ['negative','changed','shortened'].includes(scenario)),'receipts');
        console.log('receipts',profile,scenario,slot,...Object.entries(result).flat());
        console.log('terminal',scenario,slot,'sealed',out.length,'sentOrSealed',sent.length,'matched',received.length,
            'tail',sent.length-received.length,'inserted',target.counts.inserted,'disposed',c.discarded,
            'joinedSend',c.joinedSend,'joinedInsert',c.joinedInsert);
    }
}

function verifyProbes(pair, frozen, profile) {
    if (!frozen) return;
    for (const [i,peer] of pair.entries()) {
        const probe=peer.records.filter(r=>r.out && r.probe).at(-1);
        require(probe && probe.counter===frozen[i].last,'watermark');
        const expected=profile==='gcm' ? Buffer.from(probe.wire,'base64').subarray(-14,-2).toString('base64') : '';
        require(frozen[i].iv===expected,'watermark');
    }
}

function verify(pair, keys, previous, slot, generation, abrupt, instrumented, scenario, profile, relay) {
    const loss=scenario==='loss', impaired=scenario==='impaired';
    const delayed=scenario==='reorder' || scenario==='nack';
    const sender=pair[slot], target=pair[1-slot];
    const out=sender.records.filter(r=>r.out);
    const received=target.records.filter(r=>!r.out);
    const open=receiver(keys[slot],slot+1,profile);
    const wrong=receiver(keys[1-slot],slot+1,profile);
    const stale=previous && receiver(previous[slot],slot+1,profile);
    let extra=0;
    for (const [i,r] of out.entries()) {
        const wire=Buffer.from(r.wire,'base64'), opus=Buffer.from(r.opus,'base64');
        require(r.counter===i && open(wire,i)?.equals(opus), 'recovery');
        require(profile==='clear' ? wire.equals(opus) :
            wire.length===opus.length+(profile==='gcm'?30:17+(i>=8)+(i>=256)) && !wire.equals(opus),'header');
        const altered=Buffer.from(wire);
        // GCM ends with the 12-byte IV, its length and a key index.
        altered[altered.length-(profile==='gcm'?15:1)]^=1;
        if (profile!=='clear') require(!wrong(wire,i) && !open(altered,i) && (!stale || !stale(wire,i)), 'negative');
        extra+=wire.length-opus.length;
    }
    const c=sender.counts, other=target.counts;
    const active=received.filter(r=>!r.probe);
    const onWire=out.filter(r=>!r.withheld);
    const probeLoss=scenario==='probeLoss';
    const expected=onWire.filter((r,i)=>probeLoss ? !r.probe || i<5 : !(impaired || delayed) || i!==other.probes+24);
    if (delayed) {
        const missing=onWire[other.probes+24];
        console.log('ingress',scenario,slot,'heldOrLost',other.disrupted,'nack',other.feedback,
            'returned',other.returned,'late',other.replay);
        require(other.disrupted===1 && other.returned===1 && other.replay===1 &&
            (scenario!=='nack' || other.feedback>0) && missing && !missing.probe &&
            missing.wire===target.measures.lateWire && missing.counter===target.measures.lateCounter,'transport');
    }
    if (scenario==='serverBlank') require(other.blanks>0 && other.blanks===other.silence,'blank');
    if (probeLoss) {
        require(other.probes===5 && other.postLoss>0 && onWire.length-expected.length===other.postLoss,'transport');
        console.log('probe suffix erased',other.postLoss);
    } else require(other.postLoss===Number(impaired),'transport');
    if (instrumented && generation>1) {
        console.log('retired work rejected',c.oldWork);
        require(c.oldWork===127,'held jobs');
    }
    if (scenario==='duplicate') require(other.replay===1,'replay');
    if (scenario==='blank') require(other.silence===1,'blank');
    const omitted=out.filter(r=>r.withheld);
    require(omitted.length===Number(loss) && (!loss ||
        (omitted[0]===out.filter(r=>!r.probe)[14] && !omitted[0].passes && c.networkDrops>0)),'transport');
    const equal=received.every((r,i)=>r.counter===expected[i]?.counter && r.wire===expected[i].wire &&
        r.opus===expected[i].opus && r.probe===expected[i].probe);
    console.log('native',generation,slot,'sealed',out.length,'opened',received.length,
        'probes',other.probes,'same',equal,'activeBuffers',target.signal,'of',target.buffers,
        'SIF',other.silence,'closedDrops',c.blocked,'extraBytes',extra,'stopUs',sender.stopUs);
    console.log('capture',sender.capture,'mixed',sender.mixed,'postStopMute',sender.captureMute,sender.renderMute,
        'residualMuted',sender.residual,'lateCallbacks',sender.lateCallbacks,'lateSignal',sender.lateSignal);
    require(c.sealed===out.length && other.opened===received.length && c.reason===1 &&
        c.attempts===c.sealed+c.blocked && other.received===other.opened+other.silence+other.replay+other.ignored,
        'accounting');
    require(other.probes>=2 && active.length===other.delivered && active.length>=60 &&
        target.buffers>=100 && target.signal>=target.buffers/2 && target.signal<=target.buffers, 'liveness');
    const tail = expected.length-received.length;
    checkBoundaryCounts(c,instrumented);
    if (instrumented) {
        console.log('encoder',c.encoded,'blocked',c.encoderDrops,'paced',c.network,'repeats',c.repeats,
            'decoder',other.inserted,'input',c.capture,'output',c.render,'zero',c.zero,'of',c.renderMute,
            'sent',c.sent,'late',c.late,'joinedSend',c.joinedSend,'joinedInsert',c.joinedInsert);
        require(c.capture>0 && c.render>0 && c.renderMute>0 && c.zero===c.renderMute &&
            c.captureMute>0 && c.encoderDrops>0 && c.encoded===c.sealed+c.blocked &&
            !c.missingSender && !c.missingReceiver &&
            onWire.every((r,i)=>i<c.network?r.passes>0:r.passes===0) &&
            c.network>=received.length && c.network<=onWire.length && (abrupt || c.network===onWire.length) &&
            received.every(r=>r.probe?r.passes===0:r.passes===1) &&
            other.neteq===other.delivered,'boundaries');
    }
    const pending=instrumented ? onWire.length-c.network : 0;
    // A concurrent stop can strand an in-flight packet. Require an exact
    // closed-gate receipt for it. An aggregate ignore count proves nothing.
    let closed=0;
    if (abrupt) {
        const result=reconcile({sent:onWire.slice(0,onWire.length-pending),received,
            report:target,relay,scenario,instrumented});
        closed=result.closed;
        console.log('cutoff receipts',profile,slot,...Object.entries(result).flat());
        console.log('active cutoff, unadmitted',pending,'refused after stop',closed);
    }
    if (relay && !abrupt) {
        let writes=0;
        for (const r of onWire) {
            const retried=scenario==='nack' && r===onWire[other.probes+24];
            const write=relay.lookup(digest(r.wire),retried,scenario,r);
            require(write.copies===1+Number(retried),'receipts');
            writes+=write.copies;
        }
        console.log('forwarded',profile,scenario,slot,'unique',onWire.length,'writes',writes);
    }
    require(equal && tail===pending+closed && (abrupt || !tail), 'transport');
    if (scenario==='markers' || impaired || delayed) {
        analyze({sender,target,out,received,expected,slot,profile,scenario,extra});
    }
    const costs=rows=>percentiles(rows.map(r=>r.finish-r.start));
    const delay=received.map((r,i)=>Math.round((r.start-expected[i].finish)/1000));
    require(delay.every(n=>n>=0),'clock');
    console.log('sealNs',costs(out),'openNs',costs(received),'forwardUs',percentiles(delay));
}

export async function experiment({id,children,port,media,mute,membership,name,scenario,instrumented,profile,relay,fault=0}) {
    const negative=scenario==='negative';
    const missing=scenario==='sender'||scenario==='receiver';
    const slots=['A','B'];
    const site=['encoderJob','workerJob','networkJob'].indexOf(scenario)+1;
    const recover=scenario==='signal' || scenario==='blackout' || site>0;
    const tunnel=scenario==='signal' ? await signaling(port) : null;
    const peers=slots.map(()=>peer(id,children,profile));
    let stage='start';
    const send=(step,payload=()=>({}))=>peers.forEach((p,i)=>p.send(step,payload(i)));
    const read=async step=>{
        stage=step;
        return Promise.all(peers.map(p=>p.read(step)));
    };
    async function auditTerminal(pair,keys,probesOnly) {
        // Both gates are closed. Give loopback callbacks and the SFU pipe
        // time to drain. A timeout never counts as evidence of delivery.
        // Recoverable RTP loss can trigger delayed RTCP retries, including
        // after the local stall watchdog has closed the media gate.
        await wait(scenario==='blackout'?850:160);
        send('receipts');
        const reports=await read('receipts');
        checkTerminal(pair,keys,profile,instrumented,scenario,probesOnly,reports,relay,fault);
        verifyProbes(pair,frozen,profile);
    }
    let frozen;
    const seen=new Set();
    let previous, generation=0, owners;
    try {
        send('init',i=>({slot:slots[i],fault:slots[fault],port:tunnel?.port??port,name:'securecom-'+name,
            mode:scenario.startsWith('hold') ? (scenario.endsWith(slots[i])?scenario.slice(0,-1):'hold0') : scenario,
            samples:syntheticAudio(slots[i]).toString('base64')}));
        for (const count of scenario==='duplex' ? [2,1] : recover ? [1,1] : [1]) {
            if (scenario==='duplex' && generation) await membership(name,[]);
            const tokens=await Promise.all(slots.map(slot=>media.issue(name,slot)));
            // Retiring audio uses the opposite marker band, so a stale mixed
            // window in the replacement is visible to the existing detector.
            send('join',i=>({token:tokens[i].token,
                samples:recover && !generation ? syntheticAudio(slots[1-i]).toString('base64') : undefined}));
            const joined=await read('joined');
            if (scenario==='duplex') {
                const active=await membership(name,slots);
                require(active[0]!==active[1] && active.every(id=>!owners?.includes(id)),'fresh SID');
                owners=active;
            }
            for (let j=0;j<count;j++) {
                relay?.begin(joined.map(p=>p.blank));
                const keys=slots.map(()=>randomBytes(32));
                frozen=undefined;
                send('keys',i=>({send:keys[i].toString('base64'),
                    receive:(negative && i===fault ? randomBytes(32):keys[1-i]).toString('base64')}));
                const tracks=await read('track');
                if (owners) require(tracks.every((p,i)=>p.owner===owners[i]),'fresh SID');
                for (const {sid} of tracks) {
                    require(sid && !seen.has(sid),'fresh SID');
                    seen.add(sid);
                }
                if (scenario==='earlyMute') {
                    await mute(name,tracks);
                    await wait(400);
                }
                const order=generation%2?[1,0]:[0,1];
                for (const i of order) {
                    peers[i].send('subscribe',{sid:tracks[1-i].sid,name:tracks[1-i].owner});
                    if (instrumented && i===order[0]) await wait(70);
                }
                if (['earlyNone','earlyMute','obsolete'].includes(scenario)) {
                    const pair=await read('revoked');
                    for (const {counts:c,records} of pair)
                        require(c.reason===1 && !c.sealed && !c.opened && !records.length,'boundaries');
                    send('finish');
                    continue;
                }
                const withdrawn=async barrier=>{
                    const update=['identity','sid','source','none','muted','extra','manager','token','permission'].includes(scenario);
                    if (scenario!==barrier && !(barrier==='beforeCommit' && update)) return false;
                    await wait(120);
                    send('withdraw');
                    const results=await read('revoked');
                    await auditTerminal(results,keys,true);
                    send('finish');
                    return true;
                };
                await read('attached');
                if (await withdrawn('beforeArm')) continue;
                if (negative || missing) {
                    stage=scenario;
                    send('arm');
                    const pair=[];
                    pair[fault]=await peers[fault].read('refused');
                    if (negative) peers[1-fault].send('abort');
                    pair[1-fault]=await peers[1-fault].read('refused');
                    await auditTerminal(pair,keys,true);
                    const a=pair[fault].counts,b=pair[1-fault].counts;
                    for (const c of [a,b]) {
                        checkBoundaryCounts(c,instrumented);
                        require(!c.delivered && !c.neteq && !c.capture && !c.render,'boundaries');
                    }
                    if (missing) {
                        require(b.sealed>5 && (scenario==='sender'
                            ? !a.sealed && !a.network && !b.opened && a.opened>=5
                            : a.sealed>5 && !a.opened && b.opened>=5),'liveness');
                        if (instrumented) {
                            require(a.encoded>5 && b.encoded>5 && b.network>5 &&
                                (scenario==='sender'?a.missingSender>5:a.missingReceiver>5),'boundaries');
                            console.log('denied without handler',a.missingSender,a.missingReceiver);
                        }
                    }
                    send('unpublish');
                    await read('unpublished');
                    continue;
                }
                // Alternate who starts last to catch unilateral probe cutoff.
                send('arm',i=>({slot:i===generation%2 ? 'late':'early'}));
                await read('ready');
                if (await withdrawn('beforeFreeze')) continue;
                send('freeze');
                frozen=await read('frozen');
                if (await withdrawn('beforeActive')) continue;
                send('activate',i=>{
                    const {last,iv}=frozen[1-i];
                    const field=Buffer.from(iv,'base64');
                    require(field.length===(profile==='gcm'?12:0),'watermark');
                    if (scenario.startsWith('ivSource')) field[0]^=1;
                    if (scenario.startsWith('ivCounter')) field[11]^=1;
                    return {last,iv:scenario.startsWith('ivMissing')?'':field.toString('base64')};
                });
                if (scenario.startsWith('iv')) {
                    const revoked=await read('revoked');
                    require(revoked.every(p=>p.counts.reason===3),'watermark');
                    await auditTerminal(revoked,keys,true);
                    send('finish');
                    continue;
                }
                await read('active');
                if (await withdrawn('beforeCommit')) continue;
                send('commit');
                await read('committed');
                const abrupt=generation===2;
                send('feed',()=>({mode:scenario==='revoke'?'revoke':abrupt?'abrupt':'normal'}));
                if (scenario.startsWith('hold')) {
                    await read('paused');
                    await wait(40);
                    send('retire');
                    const retired=await read('retired');
                    await auditTerminal(retired,keys,false);
                    for (const [i,{counts:c}] of retired.entries()) {
                        const site=scenario.endsWith(slots[i])?Number(scenario.slice(4,-1)):0;
                        require(c.paused===site && c.resumedClosed===c.paused &&
                            c.delivered>=10 && c.inserted>=10,'held jobs');
                    }
                    send('finish');
                    continue;
                }
                if (scenario==='revoke' || scenario==='changed' || scenario==='shortened') {
                    const result=await read(scenario==='revoke'?'revoked':'stopped');
                    await auditTerminal(result,keys,scenario==='revoke');
                    send('finish');
                    continue;
                }
                if (scenario==='expiry' || scenario==='disconnect' || scenario==='serverMute' || (recover && !generation)) {
                    await read('streaming');
                    if (tunnel) { tunnel.interrupt(); await wait(850); }
                    else if (scenario==='serverMute') { await mute(name,tracks); await wait(550); }
                    else if (scenario==='blackout' || site) await wait(900);
                    else if (scenario==='disconnect') {
                        const ended=await media.end(name,slots);
                        require(ended.room==='confirmed','transport');
                        await wait(500);
                    } else await wait(3700);
                    send('inspect');
                    const retired=await read('retired');
                    await auditTerminal(retired,keys,false);
                    for (const {counts:c} of retired) {
                        checkBoundaryCounts(c,instrumented);
                        require(c.delivered>=10,'liveness');
                        if (site) require(c.parked===site && c.reason===1,'held jobs');
                        if (scenario==='blackout') {
                            console.log('blackout','dropped',c.disrupted,'stallMs',c.stallMs);
                            require(c.disrupted>=10 && c.delivered===24 && c.reason===8 &&
                                c.stallMs>=350 && c.stallMs<500,'transport');
                        }
                        if (instrumented) require(c.render && c.capture && c.network && c.neteq &&
                            c.zero===c.renderMute,'boundaries');
                    }
                    if (recover) { previous=keys; generation++; }
                    send('finish');
                    continue;
                }
                const sent=await read('fed');
                if (!abrupt) {
                    send('drain',i=>({last:sent[1-i].count-Number(['loss','impaired','reorder','nack'].includes(scenario))}));
                    await read('drained');
                }
                send('stop',()=>({mode:['quick','full','republish'][generation]}));
                const results=await read('closed');
                if (site) {
                    require(results.every(({counts:c})=>c.rejected===site && !c.parked),'held jobs');
                    console.log('retired task rejected in both directions',site);
                }
                stage='verify';
                verifyProbes(results,frozen,profile);
                generation++;
                for (let i=0;i<2;i++) verify(results,keys,previous,i,generation,abrupt,instrumented,recover?'markers':scenario,profile,relay);
                previous=keys;
                send('unpublish');
                await read('unpublished');
                if (relay && j+1<count) console.log('matched server blanks',relay.closeout());
            }
            await read('disconnected');
            if (relay) console.log('matched server blanks',relay.closeout());
        }
        require((await Promise.all(peers.map(p=>p.done))).every(Boolean),'exit');
        console.log('Native fixture passed',profile,scenario,fault?'mirror':'');
    } catch (error) {
        const known=['order','peer stopped','binding','fresh SID','header','counter','recovery','negative',
            'accounting','liveness','transport','clock','exit','variant','watermark','receipts','boundaries','terminal send','terminal insert','encoder balance','held jobs','markers','telemetry','blank','replay'];
        if (error?.message==='receipts' && error.receiptStage) console.error('Receipt check',error.receiptStage);
        console.error('SFrame stopped at',stage,known.includes(error?.message)?error.message:'client failure');
        throw new Error('SFrame fixture stopped');
    } finally { tunnel?.close(); }
}
