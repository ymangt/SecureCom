// Evidence reader v3. Applies to simulator evidence, independently of the wire protocol.
import { exchanges } from '../Backend/evidence.mjs';

const pass='pass', fail='fail', unknown='inconclusive';
const verdict=results=>results.includes(fail)?fail:results.length && results.every(x=>x===pass)?pass:unknown;
const valid=x=>Number.isFinite(x?.low) && Number.isFinite(x.high) && x.low<=x.high;
export function ordered(before,after) {
    if (!valid(before) || !valid(after)) return unknown;
    return before.high<after.low?pass:after.high<before.low?fail:unknown;
}

// Require a one-to-one inventory. Only the killed instrumented launch may
// lack a footer. Standard has external app observations and a verified server.
export function intactInventory(inventory,data,files,server) {
    const expected=[server,...data.segments];
    if (inventory.length!==expected.length || new Set(expected.map(x=>x.epoch)).size!==expected.length)
        return false;
    return expected.every(s=>{
        const matches=e=>e.source===s.source && e.epoch===s.epoch;
        const entries=inventory.filter(matches), [l]=entries;
        if (entries.length!==1 || l.failed || l.mismatch || l.conflict ||
            l.attach || l.earlyStop || l.reportedDrops) return false;
        const external=s.source!=='N' && data.variant==='standard';
        const logs=files.filter(f=>matches(f[0]));
        if (external) return l.external && !logs.length && !l.loss && !l.interrupted;
        if (logs.length!==1 || l.external || l.status!=='verified' || !l.received ||
            logs[0][0].kind!=='begin') return false;
        const last=logs[0].at(-1);
        if (s.processLost) return l.interrupted && last.kind!=='end';
        return !l.interrupted && !l.loss && last.kind==='end' && last.drops===0;
    });
}

// Evaluate every positive after the survivor's pause and in the new launch.
// Wall time does not select local app events. An authenticated server reply
// in the same call followed by a local response provides an independent edge.
export function renewalOrder({confirmed,files,data,analysis,returningSource}) {
    const checks=[];
    const links=exchanges(files.flat()).filter(x=>x.linked && x.response && x.reply?.status===200 &&
        x.response.status===200 && x.reply.epoch===confirmed.epoch && x.reply.seq>confirmed.seq &&
        x.send.route==='state' && x.send.call===confirmed.call &&
        x.group.some(e=>e.kind==='auth' && e.slot===(x.send.source==='A'?1:2)));
    const ref=e=>e.source+'/'+e.epoch.slice(0,10)+'/'+e.seq;
    const times=new Map(analysis.order.map(x=>[x.ref,x.aligned]));
    const axis=times.get(ref(confirmed))?.axis;
    for (const source of ['A','B']) {
        const segment=data.segments.find(s=>s.source===source && !s.processLost);
        const returning=source===returningSource;
        // The survivor can pause before the Mac notices process loss. Do not
        // discard a Live observation in that gap if the next read is paused too.
        const pause=returning?-1:segment.samples.findIndex(x=>!x.unavailable && x.states?.includes('paused'));
        if (!returning && pause<0) checks.push(unknown);
        const reads=segment.samples.slice(pause+1).filter(x=>x.states?.includes('live'));
        if (!reads.length) checks.push(unknown);
        for (const x of reads) checks.push(x.unavailable?unknown:
            ordered({low:confirmed.wall,high:confirmed.wall},{low:x.request,high:x.until}));
        if (data.variant==='standard') continue;
        const rows=files.find(f=>f[0].source===source && f[0].epoch===segment.epoch);
        const paused=returning?0:rows?.find(e=>e.kind==='peerPause' && e.reason==='confirmed' &&
            e.call===confirmed.call)?.seq;
        const live=rows?.filter(e=>e.seq>paused && e.kind==='render' && e.live && e.call===confirmed.call);
        if (!live?.length) checks.push(unknown);
        for (const e of live??[]) {
            const b=times.get(ref(e));
            const result=b?.server===confirmed.epoch && b.axis===axis ?
                ordered({low:confirmed.ms,high:confirmed.ms},b):unknown;
            const causal=links.some(x=>x.response.source===source && x.response.epoch===segment.epoch &&
                x.response.seq>paused && x.response.seq<e.seq);
            checks.push(result===unknown && causal?pass:result);
        }
    }
    return verdict(checks);
}

// Synthetic milestone ledger only. This is not a claim about an SDK or a
// v0.4 report. Local sequence establishes order even with coarse clocks.
// The two directions may progress independently after activation.
export function protectedMilestones({call,generation,epochs},events) {
    if (!call || !Number.isSafeInteger(generation) || generation<1 || !epochs?.A || !epochs.B ||
        epochs.A===epochs.B) return unknown;
    const checks=[];
    for (const source of ['A','B']) {
        const local=events.filter(e=>e.source===source && e.epoch===epochs[source] &&
            e.call===call && e.generation===generation);
        const paths=[
            ['peerVerified','tlsFinished','contextAccepted','bound','armed','probeAuthenticated',
                'ready','active','input','protectedSend','live'],
            ['active','authenticatedReceive','live']
        ];
        for (const path of paths) {
            let previous;
            for (const kind of path) {
                const rows=local.filter(e=>e.kind===kind);
                if (rows.some(e=>e.status===fail)) checks.push(fail);
                if (rows.length!==1 || rows[0].status!==pass) checks.push(unknown);
                for (const e of rows) {
                    if (!Number.isSafeInteger(e.seq) || e.seq<1) checks.push(unknown);
                    else if (previous!==undefined) checks.push(ordered({low:previous,high:previous},{low:e.seq,high:e.seq}));
                }
                if (rows.length===1) previous=rows[0].seq;
            }
        }
    }
    return verdict(checks);
}
