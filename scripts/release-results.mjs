// Recompute comparable windows from verified local revisions, including older reports.
// Never change a revision or use the private operator notes as timing evidence.
import { homedir } from 'node:os';
import { join } from 'node:path';
import { readdirSync } from 'node:fs';
import { hex, regular, requireOK } from '../DiagnosticsCollector/private.mjs';
import { readPerformance } from '../DiagnosticsCollector/review.mjs';

import { acceptance, pausedCounter } from './release-acceptance.mjs';

const root=process.env.SC_LIBRARY ?? join(homedir(),'Library/Application Support/SecureCom Diagnostics');
// A force-quit experiment must prove that the returning publication, not
// delayed traffic on the old one, preceded the request to restore input.
// Keep this optional when reading historical reports with older telemetry.
function verifyRecovery(files,data,analysis,grant) {
    const phone=files.find(f=>f[0]?.source==='A');
    const epoch=data.segments.find(s=>s.source==='B' && !s.processLost)?.epoch;
    const returning=files.find(f=>f[0]?.epoch===epoch);
    const only=(events,kind,reason)=>{
        const found=events.filter(e=>e.kind===kind && e.reason===reason);
        requireOK(found.length===1,'ambiguous-'+kind);
        return found[0];
    };
    const pause=only(phone,'peerPause','confirmed');
    const resume=only(phone,'peerResume','confirmed');
    const published=only(returning,'publish','success');
    const held=phone.filter(e=>e.seq>pause.seq && e.seq<resume.seq);
    const start=only(held,'input','started');
    const clock=e=>analysis.order.find(x=>x.ref===e.source+'/'+e.epoch.slice(0,10)+'/'+e.seq)?.aligned;
    const peer=clock(published), input=clock(start);
    requireOK([pause,resume,published].every(e=>e.call===grant.call) &&
        pause.mic===false && resume.mic===true && !held.some(e=>e.mic===true) &&
        peer?.server===grant.epoch && input?.server===grant.epoch && peer.high<input.low,
        'unproven-publish-before-resume');
    const old=phone.findLast(e=>e.kind==='incoming' && e.seq<pause.seq && e.track);
    const reads=held.filter(e=>e.kind==='incoming' && e.seq<start.seq);
    const track=reads.at(-1)?.track;
    requireOK(old && track && old.track!==track,'unproven-replacement-track');
    let last,first,confirmed;
    for (const e of reads) {
        if (e.track!==track || e.streams!==1 || !Number.isFinite(e.sampleUs) || !Number.isFinite(e.packets)) {
            last=first=confirmed=undefined;
            continue;
        }
        if (last && e.sampleUs<=last.sampleUs) continue;
        if (last && e.packets<last.packets) first=confirmed=undefined;
        if (last && e.packets>last.packets) {
            if (!first || e.sampleUs-first.sampleUs>2_000_000) first=e;
            else if (e.sampleUs-first.sampleUs>=100_000) confirmed=e;
        }
        last=e;
    }
    requireOK(confirmed && held.some(e=>e.kind==='applied' && e.call===grant.call && e.fresh &&
        e.granted && !e.ended && e.seq>confirmed.seq && e.seq<start.seq),'missing-recovery-proof');
    const sent=held.filter(e=>e.kind==='outgoing' && e.seq<start.seq);
    return {replacementProgress:true,refreshedGrant:true,...pausedCounter(pause,start,sent)};
}

function readTrial(id) {
    const dir=join(root,id);
    const run=JSON.parse(regular(join(dir,'run.json')));
    requireOK(run.run===id && run.stop && run.profile.mode==='simulator','not-stopped');
    const rev=run.revisions.findLast(x=>!x.deleted);
    requireOK(rev && /^[\w.-]+$/.test(rev.out) && !rev.out.startsWith('.'),'missing-revision');
    const {manifest:m,data,files,metrics,analysis}=readPerformance(dir,rev);
    requireOK(!analysis.rejected.some(e=>e.reason==='clock'),'clock-discontinuity');
    const variant=m.configuration.variant;
    requireOK(['standard','instrumented'].includes(variant) && run.profile.variant===variant &&
        data.variant===variant && data.run===id && m.run===id && m.calls===1 &&
        m.configuration.image===run.profile.image && m.test===run.number,'wrong-trial');
    requireOK(!data.truncated && !data.incomplete && data.observer && data.segments.every(s=>
        s.build===m.configuration.image && m.inventory.some(l=>l.source===s.source && l.epoch===s.epoch)
        && s.samples.some(x=>x.states?.includes('live'))),'incomplete-observations');
    requireOK(files.every(rows=>rows.every((e,i)=>e.seq===i+1 && !e.drops)),'invalid-sequence');
    const backend=files.flat().filter(e=>e.source==='N');
    const one=(kind,condition=()=>true)=>{
        const items=backend.filter(e=>e.kind===kind && condition(e));
        requireOK(items.length===1,'ambiguous-'+kind);
        return items[0];
    };
    const created=one('created'), grant=one('approved',e=>e.granted), end=one('revoked');
    const b=created.slot===2;
    const endedBy=one('auth',e=>e.op===end.op && e.epoch===end.epoch);
    requireOK(endedBy.slot===(b?1:2) && [1,2].includes(created.slot),'wrong-hangup');
    if (b) {
        const launches=data.segments.filter(s=>s.source==='B').sort((a,b)=>a.start-b.start);
        requireOK(launches[0]?.processLost<launches[1]?.start &&
            launches[1].samples.some(x=>x.states?.includes('join')),'missing-relaunch');
    }
    const segmentCount=source=>data.segments.filter(s=>s.source===source).length;
    requireOK(created.call===grant.call && end.call===created.call && end.termination==='hungUp' &&
        segmentCount('A')===1 && segmentCount('B')===(b?2:1) &&
        (!b || data.segments.some(s=>s.source==='B' && s.processLost)) &&
        m.coverage===(variant==='standard'?'external':b?'partial':'complete') &&
        files.length===(variant==='standard'?1:b?4:3),'unexpected-scenario');
    const values=label=>{
        const row=metrics.find(x=>x.label.endsWith(label));
        if (!row) return;
        const xs=[row.a,row.b].map(parseFloat);
        if (xs.every(Number.isFinite)) return xs;
    };
    const max=label=>{
        const xs=values(label);
        if (xs) return Math.max(...xs);
    };
    const cpu=values('CPU · first 7 s after grant');
    const security=acceptance({files,data,created,grant,end,live:m.live});
    const requireAcceptance=data.liveHeading || process.env.SC_REQUIRE_ACCEPTANCE==='1';
    // Old performance-only revisions remain readable. Preserve their original
    // structural checks even though they cannot provide a Group D verdict.
    if (!requireAcceptance) {
        requireOK(m.live===false && one('cutoff').running===false,'unexpected-scenario');
        if (variant==='instrumented') {
            requireOK(['A','B'].every(source=>files.some(f=>f[0]?.source===source &&
                f.some(e=>e.kind==='stopped' && e.reason==='confirmed') &&
                f.some(e=>e.kind==='firstProgress' && e.reason==='confirmed'))),'missing-audio-confirmation');
        }
    }
    const result={test:run.number,revision:rev.revision,security,variant,image:m.configuration.image,scenario:b?'B':'A',
        observedLiveMs:max('grant to observed Live'),cpu7Ms:cpu && Math.round(cpu[0]+cpu[1]),
        peakMiB:max('Sampled peak memory'),observedIdleMs:max('revocation to observed idle'),
        rejoinMs:max('rejoin request to observed Live'),maxGapMs:max('Longest UI sampling gap')};

    try {
        verifyAudio({result,variant,b,files,data,analysis,grant,end,backend});
    } catch (error) {
        if (!error.safe) throw error;
        // Preserve independently measured windows when recovery proof is missing.
        if (security.checks.recovery!=='fail') {
            security.checks.recovery='inconclusive';
            security.recoveryIssue=error.safe;
        }
        if (security.status==='pass') security.status='inconclusive';
        process.exitCode=1;
    }
    if (requireAcceptance && security.status!=='pass') process.exitCode=1;
    if (process.env.SC_SHOW_METRICS==='1') result.metrics=metrics;
    return result;
}

function verifyAudio({result,variant,b,files,data,analysis,grant,end,backend}) {
    if (b && variant==='instrumented' && process.env.SC_VERIFY_RECOVERY==='1') {
        result.recovery=verifyRecovery(files,data,analysis,grant);
        const {status,issue}=result.recovery;
        if (status!=='pass') {
            result.security.checks.recovery=status;
            result.security.recoveryIssue=issue;
            if (result.security.status!=='fail') result.security.status=status;
            process.exitCode=1;
        }
    }
    if (process.env.SC_VERIFY_RENEWAL==='1') {
        const confirmations=backend.filter(e=>e.kind==='audioRenewed');
        requireOK(confirmations.length===(b?2:0),'unexpected-check-in-count');
        if (b) {
            const token=backend.findLast(e=>e.kind==='tokenIssue' && e.reason==='success');
            requireOK(token && new Set(confirmations.map(e=>e.slot)).size===2 &&
                confirmations.every(e=>[1,2].includes(e.slot) && e.call===grant.call &&
                    e.epoch===end.epoch && e.seq>token.seq && e.seq<end.seq),'unconfirmed-recovery');
            const confirmed=confirmations.at(-1);
            for (const source of ['A','B']) {
                const observed=data.segments.filter(s=>s.source===source).flatMap(s=>s.samples)
                    .find(x=>x.request>=token.wall && x.states?.includes('live'));
                requireOK(observed && observed.until>=confirmed.wall,'premature-live');
                if (variant==='instrumented') {
                    const live=files.flat().find(e=>e.source===source && e.kind==='render' &&
                        e.call===grant.call && e.live && e.wall>=token.wall);
                    const bound=live && analysis.order.find(x=>x.ref===source+'/'+live.epoch.slice(0,10)+'/'+live.seq)?.aligned;
                    requireOK(bound?.server===confirmed.epoch && bound.high>=confirmed.ms,'premature-app-live');
                }
            }
            result.confirmationMs=confirmed.ms-token.ms;
        }
    }
}

function report() {
    const inputs=process.argv.slice(2);
    const ids=inputs.map(input=>{
        if (hex(input)) return input;
        requireOK(/^\d+$/.test(input),'expected-test-number');
        const matches=readdirSync(root).filter(hex).filter(name=>
            JSON.parse(regular(join(root,name,'run.json'))).number===Number(input));
        requireOK(matches.length===1,'test-not-found');
        return matches[0];
    });
    requireOK(ids.length && new Set(ids).size===ids.length,'choose-distinct-tests');
    const trials=ids.map(readTrial);
    for (const trial of trials) trial.performance={status:'pass',missing:[],overLimit:[]};
    const groups=Object.groupBy(trials,t=>t.scenario+'-'+t.variant+'-'+t.image);
    const stats={};
    for (const [key,group] of Object.entries(groups)) {
        const row=stats[key]={};
        for (const name of ['observedLiveMs','cpu7Ms','peakMiB','observedIdleMs','rejoinMs']) {
            if (name==='rejoinMs' && group[0].scenario==='A') continue;
            const xs=group.map(t=>t[name]).filter(Number.isFinite).sort((a,b)=>a-b);
            const n=xs.length;
            row[name]={n,missing:group.length-n};
            if (n) row[name].median=(xs[Math.floor(n/2)]+xs[Math.floor((n-1)/2)])/2;
            if (n>=20) row[name].p95=xs[Math.ceil(n*.95)-1];
            const limit=group[0].variant==='standard' ? process.env['SC_MAX_'+name.toUpperCase()] : undefined;
            if (limit!==undefined) {
                requireOK(Number.isFinite(Number(limit)) && Number(limit)>0,'invalid-limit');
                row[name].overLimit=xs.filter(x=>x>Number(limit)).length;
            }
            for (const trial of group) {
                if (!Number.isFinite(trial[name])) trial.performance.missing.push(name);
                else if (limit!==undefined && trial[name]>Number(limit)) trial.performance.overLimit.push(name);
            }
        }
    }
    for (const {performance:p} of trials) {
        p.status=p.overLimit.length?'fail':p.missing.length?'inconclusive':'pass';
        if (p.status!=='pass') process.exitCode=1;
    }
    console.log(JSON.stringify({trials,stats},null,2));
}

try { report(); }
catch (error) {
    console.error('Trial validation failed:',error.safe??'unreadable evidence');
    process.exitCode=1;
}
