// Pure, offline checks over one verified trial. Never infer shutdown from a timing metric.
const pass='pass', fail='fail', unknown='inconclusive';
const complete=reason=>reason==='confirmed' || reason==='absent';

// Simulator evidence only. LiveKit polls once a second. Require coverage at
// both edges and throughout the pause within two polling intervals.
export function pausedCounter(pause,start,rows) {
    const gapUs=2_000_000;
    const unresolved=issue=>({status:unknown,issue});
    // The phone truncates wall time to milliseconds, while the SDK records
    // the sampling instant in microseconds. Log order alone cannot date a read.
    const begin=(pause.wall+1)*1000, end=start.wall*1000;
    const consistent=e=>Number.isSafeInteger(e.wall) && e.wall>0 && Number.isFinite(e.ms) &&
        Math.abs((e.wall-pause.wall)-(e.ms-pause.ms))<=2;
    if (!consistent(pause) || !consistent(start) || end<=begin) return unresolved('pause-clock');
    let previous, baseline, last, flatSamples=0, prePauseSamples=0;
    for (const e of rows) {
        const {sampleUs,track,packets}=e;
        if (!consistent(e) || e.ms<pause.ms || e.ms>start.ms ||
            !Number.isSafeInteger(sampleUs) || sampleUs<=0 || sampleUs>=(e.wall+1)*1000 ||
            e.wall*1000-sampleUs>gapUs || sampleUs>=end || (previous && sampleUs<previous.sampleUs))
            return unresolved('pause-clock');
        if (e.streams!==1 || !Number.isSafeInteger(track) || track<=0 ||
            (previous && track!==previous.track) || !Number.isSafeInteger(packets) || packets<0)
            return unresolved('pause-stream');
        if (sampleUs===previous?.sampleUs) {
            if (packets!==previous.packets) return unresolved('pause-counter-conflict');
            continue;
        }
        previous=e;
        if (sampleUs<begin) {
            if (sampleUs>=pause.wall*1000) return unresolved('pause-clock');
            if (baseline!==undefined && baseline!==packets) return unresolved('pause-boundary-ambiguous');
            baseline=packets;
            prePauseSamples++;
            continue;
        }
        if (last && packets>last.packets) return {status:fail,issue:'paused-counter-growth'};
        if (last && packets<last.packets) return unresolved('pause-counter-reset');
        if (sampleUs-(last?.sampleUs ?? begin)>gapUs) return unresolved('pause-coverage');
        last=e;
        flatSamples++;
    }
    if (flatSamples<2 || end-last.sampleUs>gapUs) return unresolved('pause-coverage');
    // A change across the boundary cannot be assigned to either side. Keep
    // the distinct interior sample count without certifying the missing edge.
    const evidence={flatSamples,prePauseSamples};
    if (baseline!==undefined && baseline!==last.packets)
        return {...evidence,...unresolved('pause-boundary-ambiguous')};
    return {...evidence,status:pass};
}

function approvals(rows, created, grant) {
    const effects=rows.filter(e=>e.kind==='approved');
    if (effects.length!==2 || !created.call || effects[1]!==grant) return unknown;
    const slots=new Set();
    for (const [index,e] of effects.entries()) {
        if (!e.op || e.epoch!==created.epoch || e.call!==created.call || e.route!=='approve') return unknown;
        const operation=rows.filter(x=>x.epoch===e.epoch && x.op===e.op && x.route==='approve');
        const auth=operation.filter(x=>x.kind==='auth');
        const decisions=operation.filter(x=>x.kind==='decision' && x.call===e.call);
        if (auth.length!==1 || decisions.length!==1 || ![1,2].includes(auth[0].slot) ||
            !(created.seq<auth[0].seq && auth[0].seq<decisions[0].seq && decisions[0].seq<e.seq) ||
            decisions[0].required==null || e.granted==null) return unknown;
        if (decisions[0].required!=='verified' || e.granted!==(index===1)) return fail;
        slots.add(auth[0].slot);
    }
    return slots.size===2 ? pass : fail;
}

function cleanup(rows,end,cutoff) {
    const events=rows.filter(e=>['cleanupStart','cleanupProvider','delete','cleanupResult'].includes(e.kind));
    if (!cutoff || !events.length || events.some(e=>e.call!==end.call || e.epoch!==end.epoch ||
        e.seq<=end.seq || e.seq>=cutoff.seq)) return unknown;
    // A pending response or a failed attempt can legitimately precede a successful retry.
    // Never combine a deletion from one attempt with the result of another.
    const result=events.at(-1);
    if (result.kind!=='cleanupResult' || !(result.attempt>0)) return unknown;
    const final=events.filter(e=>e.attempt===result.attempt);
    if (events.some((e,i)=>!e.attempt || e.attempt>result.attempt || (i && e.attempt<events[i-1].attempt)) ||
        final.map(e=>e.kind).join(',')!=='cleanupStart,cleanupProvider,delete,delete,cleanupResult' ||
        final[2].reason!=='started' || !complete(result.reason) || result.reason!==final[3].reason ||
        result.removal!==false || result.closure!==false || result.count!==0 || result.retryMs!==0) return unknown;
    return pass;
}

function shutdown(rows,call) {
    if (!rows || rows.at(-1)?.kind!=='end') return unknown;
    const stop=rows.findLast(e=>e.kind==='stopped');
    if (!stop?.op || stop.call!==call) return unknown;
    // Earlier attempts may legitimately have disconnected and rejoined.
    const firstStop=rows.find(e=>e.kind==='stopped' && e.op===stop.op && e.call===call && e.reason==='confirmed');
    if (firstStop && rows.some(e=>e.seq>firstStop.seq && (e.mic || e.live || e.input || e.running ||
        (e.kind==='input' && e.reason==='success') || (e.kind==='publish' && e.reason==='success') ||
        (e.kind==='peerResume' && e.reason==='confirmed')))) return fail;
    const before=rows.filter(e=>e.op===stop.op && e.seq<stop.seq);
    const progress=before.findLast(e=>e.kind==='firstProgress' && e.reason==='confirmed' && e.call===call);
    const disconnect=before.findLast(e=>e.kind==='disconnect' && e.reason==='started' && e.call===call);
    const engine=before.findLast(e=>e.kind==='engine');
    if (!engine || !(progress?.seq<disconnect?.seq && disconnect.seq<engine.seq)) return unknown;
    if (engine.running || engine.mic || engine.input) return fail;
    return stop.reason==='confirmed' && engine.reason==='confirmed' && engine.running===false &&
        engine.input===false && engine.mic===false ? pass : unknown;
}

function providerState(data,end,cutoff) {
    const probe=data.release?.provider;
    if (!probe || probe.epoch!==end.epoch || ![probe.start,probe.at,data.measurementEnd,data.stop].every(Number.isSafeInteger)
        || !(end.wall<=data.measurementEnd &&
        data.measurementEnd<=probe.start && probe.start<=probe.at && probe.at<=data.stop &&
        data.stop<=cutoff?.wall)) return unknown;
    const counts=[probe.rooms,probe.participants,probe.microphones];
    if (!counts.every(n=>Number.isSafeInteger(n) && n>=0)) return unknown;
    return counts.every(n=>n===0) ? pass : fail;
}

export function acceptance({files,data,created,grant,end,live}) {
    const backend=files.flat().filter(e=>e.source==='N');
    const cutoffs=backend.filter(e=>e.kind==='cutoff');
    const cutoff=cutoffs.length===1 && cutoffs[0].epoch===end.epoch ? cutoffs[0] : undefined;
    const recording=backend[0]?.kind==='begin' && backend.at(-1)?.kind==='end' &&
        backend.every(e=>e.epoch===created.epoch) && backend.some(e=>e.kind==='profile' && e.reason==='loopback');
    const external=data.variant==='standard';
    const checks={
        approvals:approvals(backend,created,grant),
        termination:cutoff?.running || cutoff?.granted ? fail :
            (cutoff?.running===false && cutoff.granted===false && created.epoch===end.epoch &&
            created.call===grant.call && grant.call===end.call && grant.seq<end.seq && end.seq<cutoff.seq && end.termination==='hungUp' ? pass : unknown),
        deletion:cleanup(backend,end,cutoff),
        pendingCleanup:cutoff?.count===0 ? pass : unknown,
        provider:providerState(data,end,cutoff),
        enrollment:[pass,fail].includes(data.release?.enrollment) ? data.release.enrollment : unknown,
        recording:recording?pass:unknown,
        observation:live===false && data.liveHeading===true ? pass : unknown
    };
    for (const source of ['A','B']) {
        const last=data.segments.filter(s=>s.source===source).sort((a,b)=>a.start-b.start).at(-1);
        const idle=last && !last.processLost && last.samples.findLast(x=>!x.unavailable &&
            x.request>=end.wall && x.until>=x.request && x.until<=data.measurementEnd && x.states?.length);
        checks['idle'+source]=idle?.states.includes('ready') && !idle.states.some(x=>['live','mic','active'].includes(x))
            ? pass : unknown;
        if (!external) {
            // Only the surviving (or relaunched) process can confirm its own final stop.
            const rows=files.find(f=>f[0]?.source===source && f[0].epoch===last?.epoch);
            checks['shutdown'+source]=shutdown(rows,end.call);
        }
    }
    const values=Object.values(checks);
    return {scope:external?'simulator-external':'simulator-instrumented',
        status:values.includes(fail)?fail:values.includes(unknown)?unknown:pass,
        checks,physicalMicrophone:'unverified',engineEvidence:external?'unavailable':'instrumented'};
}
