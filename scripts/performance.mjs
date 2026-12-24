// Per-test evidence only. Pairing and presentation happen on demand in Compare.
const ref=e=>e.source+'/'+e.epoch.slice(0,10)+'/'+e.seq;
const unit=(number,suffix=' ms')=>Number.isFinite(number)?Number(number.toFixed(2))+suffix:undefined;
const range=(low,high)=>Number.isFinite(low)&&Number.isFinite(high)&&high>=low&&high>=0
    ? Math.max(0,Math.floor(low))+'–'+Math.ceil(high)+' ms':undefined;

// Interpolate cumulative process CPU between adjacent samples in one launch.
// Never cross an observer stall or extrapolate past a process exit.
export function windowCPU(segments,start,end) {
    if (!(end>start)) return;
    const windows=segments.filter(s=>s.samples[0]?.at<=start && s.samples.at(-1)?.at>=end
        && (!s.processLost || s.processLost>end));
    if (windows.length!==1) return;
    const values=windows[0].samples;
    let total=0,covered=0;
    for (let i=1;i<values.length;i++) {
        const a=values[i-1], b=values[i];
        if (b.at<=a.at) return;
        const dt=Math.min(end,b.at)-Math.max(start,a.at);
        if (dt<=0) continue;
        if (!Number.isFinite(a.cpuMs) || !Number.isFinite(b.cpuMs) ||
            b.cpuMs<a.cpuMs || b.at-a.at>2000) return;
        total+=dt*(b.cpuMs-a.cpuMs)/(b.at-a.at);
        covered+=dt;
    }
    if (covered===end-start) return total;
}

// The tree was sampled somewhere inside [request, until]. Bound the
// transition with a preceding negative observation of that same process.
// Never subtract collection time as though the snapshot happened at request.
export function observation(items,start,limit,state,activeSince=start) {
    for (const item of items) {
        let previous;
        for (const x of item.samples) {
            if (!(x.until>=start && x.until>=x.request && x.until<limit) ||
                !x.states || x.unavailable || x.states.includes('away')) continue;
            // A read that straddles revocation may already show the ended
            // call. Require both the terminal state and enabled control and
            // exclude earlier calls. Never count a pre-grant Live snapshot.
            if (x.request<start && !(state==='ready' && x.request>=activeSince &&
                x.states.includes('ended') && x.states.includes('ready'))) continue;
            if (state==='ready' && x.states.includes('ready') && (x.states.includes('active') || x.states.includes('mic'))) continue;
            if (x.states.includes(state)) {
                return {observed:x.until-start, read:x.readMs ?? x.until-x.request,
                    low:previous ? previous.request-start : 0};
            }
            previous=x;
        }
    }
}

// Label the width of the observation, never "correct" a measured time
// by guessing when within an accessibility read the snapshot occurred.
export function screenQuality(hit) {
    if (!hit) return 'Unavailable';
    return hit.read>1000 || hit.observed-hit.low>1500 ? 'Delayed' : 'Bounded';
}

export function performanceRows(result,data) {
    const rows=[];
    const add=(label,a,b)=>rows.push({label,a,b});
    const all=result.files.flat();
    const backend=all.filter(e=>e.source==='N');
    const aligned=new Map(result.analysis.order.map(e=>[e.ref,e.aligned]));
    const sources=['A','B'];
    const devices=sources.map(s=>data.segments.filter(x=>x.source===s).sort((a,b)=>a.start-b.start));
    const both=(label,value)=>add(label,...devices.map((items,i)=>value(items,sources[i])));
    const samples=items=>items.flatMap(x=>x.samples);
    const ready=items=>{
        const first=items[0];
        const seen=first?.samples.find(x=>x.states?.some(s=>['ready','active','approve','join'].includes(s)));
        return seen && unit(seen.until-first.start);
    };
    both('Launch to observed controls',ready);
    both('Sampled peak memory',items=>{
        const sizes=samples(items).map(x=>x.rssKiB).filter(Number.isFinite);
        if (sizes.length) return unit(Math.max(...sizes)/1024,' MiB');
    });
    both('CPU time observed',items=>{
        const last=items.map(x=>x.samples.at(-1)?.cpuMs);
        if (last.length && last.every(Number.isFinite)) return unit(last.reduce((a,b)=>a+b,0));
    });
    both('Samples · process / UI',items=>{
        const values=samples(items);
        return values.length+' / '+values.filter(x=>x.states).length;
    });
    both('Unavailable screen reads',items=>{
        const attempted=samples(items).filter(x=>x.request!=null && (x.unavailable || x.states));
        return attempted.length ? attempted.filter(x=>x.unavailable).length+' of '+attempted.length : undefined;
    });
    both('Longest UI sampling gap',items=>{
        const gaps=items.flatMap(segment=>{
            const seen=segment.samples.filter(x=>x.states && Number.isFinite(x.until));
            return seen.slice(1).map((x,i)=>x.until-seen[i].until);
        });
        return gaps.length ? unit(Math.max(...gaps)):undefined;
    });
    const created=backend.filter(e=>e.kind==='created');
    for (const [index,call] of created.entries()) {
        const events=all.filter(e=>e.call===call.call);
        const grant=events.find(e=>e.kind==='approved' && e.granted);
        const end=events.find(e=>e.kind==='revoked');
        const prefix='Call '+(index+1)+' · ';
        if (grant) {
            const receipt=backend.find(e=>e.kind==='receipt' && e.epoch===grant.epoch && e.op===grant.op);
            if (receipt && grant.ms>=receipt.ms) add(prefix+'final approval on backend',unit(grant.ms-receipt.ms));
        }
        const delta=(origin,source,predicate)=>{
            if (!origin) return;
            const ends=events.filter(e=>e.source===source && predicate(e)).map(e=>aligned.get(ref(e)))
                .filter(b=>b?.server===origin.epoch && b.high>=origin.ms).sort((a,b)=>a.low-b.low);
            if (ends.length) return range(ends[0].low-origin.ms,ends[0].high-origin.ms);
        };
        const interval=(label,from,predicate)=>both(prefix+label,(_,s)=>delta(from,s,predicate));
        interval('grant to app state',grant,e=>e.kind==='applied' && e.granted);
        interval('grant to SwiftUI update',grant,e=>e.kind==='render' && e.granted);
        interval('grant to mic published',grant,e=>e.kind==='publish' && e.reason==='success');
        interval('grant to first packets',grant,e=>e.kind==='firstPackets' ||
            (e.kind==='sample' && e.packets>0));
        interval('grant to incoming audio',grant,e=>e.kind==='firstProgress' && e.reason==='confirmed');
        interval('grant to Live update',grant,e=>e.kind==='render' && e.live);
        interval('revocation to app state',end,e=>e.kind==='applied' && e.ended);
        interval('revocation to ended UI update',end,e=>e.kind==='render' && e.ended);
        interval('revocation to enabled call control',end,e=>e.kind==='callReady' && e.reason==='confirmed');
        interval('revocation to mic stopped',end,e=>e.kind==='stopped' && e.reason==='confirmed');
        interval('revocation to muted publication',end,e=>e.kind==='transmitCutoff' && e.reason==='confirmed');
        both(prefix+'local mute operation',(_,source)=>{
            const cutoffs=events.filter(e=>e.source===source && e.kind==='transmitCutoff' && e.reason==='confirmed');
            if (cutoffs.length===1) return unit(cutoffs[0].durationMs);
        });
        for (const [kind,label] of [['engineWait','input queue wait'],['engineSwitch','engine switch']]) {
            both(prefix+label,(_,source)=>{
                const stops=events.filter(e=>e.source===source && e.kind==='stopInput' && e.reason==='started');
                if (stops.length!==1) return;
                const stop=stops[0];
                const found=all.filter(e=>e.source===source && e.kind===kind && e.epoch===stop.epoch &&
                    e.op===stop.op && e.seq>stop.seq);
                if (found.length===1) return unit(found[0].durationMs);
            });
        }
        const clocksOK=origin=>origin && !result.analysis.rejected.some(x=>x.reason==='clock') &&
            !backend.some(e=>e.epoch===origin.epoch && Math.abs(e.wall-origin.wall-e.ms+origin.ms)>100);
        if (!grant && end?.termination==='declined' && call.epoch===end.epoch && end.ms>=call.ms) {
            add(prefix+'creation to decline',unit(end.ms-call.ms));
        }
        if (clocksOK(grant) && end?.epoch===grant.epoch && end.wall>=grant.wall+7000 && !data.truncated &&
            !data.incomplete && devices.every(items=>items.some(s=>s.start<=grant.wall &&
                (!s.processLost || s.processLost>grant.wall+7000)))) {
            const window=(start,label,stop=7000)=>{
                const cpu=devices.map(items=>windowCPU(items,grant.wall+start,grant.wall+stop));
                if (cpu.every(Number.isFinite)) add(prefix+label,...cpu.map(x=>unit(x)));
            };
            window(0,'CPU · first 7 s after grant');
            window(0,'CPU · startup, first second',1000);
            if (devices.every(items=>{
                const active=samples(items).filter(x=>x.request>=grant.wall+4000 && x.until<=grant.wall+7000);
                return samples(items).some(x=>x.request>=grant.wall && x.until<=grant.wall+4000 &&
                    x.states?.includes('live')) && active.length>0 && active.every(x=>x.states?.includes('live'));
            })) window(4000,'CPU · Live, seconds 4–7');
        }
        // A remote automation snapshot has no frame timestamp. Show the time the
        // Mac first received a matching state, bounded to the current call only.
        const observe=(label,origin,state,limit)=>{
            const hits=devices.map(items=>clocksOK(origin) ?
                observation(items,origin.wall,limit?.wall??data.stop,state,
                    state==='ready' && grant?.epoch===origin.epoch ? grant.wall : origin.wall):undefined);
            const [a,b]=hits.map(x=>unit(x?.observed));
            const quality=hits.map(screenQuality);
            if (state==='paused') {
                const absent=devices.findIndex(items=>items.some(s=>s.processLost===origin?.wall));
                if (absent>=0) quality[absent]=null;
            }
            rows.push({label:prefix+label,a,b,quality});
            if (state==='ready') {
                add(prefix+'ready window',...hits.map(x=>range(x?.low,x?.observed)));
                add(prefix+'ready screen read',...hits.map(x=>unit(x?.read)));
            }
            if (state==='live') {
                const phase=label.startsWith('grant')?'initial':'rejoin';
                add(prefix+phase+' Live window',...hits.map(x=>range(x?.low,x?.observed)));
                add(prefix+phase+' Live screen read',...hits.map(x=>unit(x?.read)));
            }
        };
        const losses=data.segments.filter(s=>s.processLost>=grant?.wall && s.processLost<(end?.wall??data.stop));
        const firstLoss=Math.min(...losses.map(s=>s.processLost));
        if (grant || end?.termination!=='declined')
            observe('grant to observed Live',grant,'live',firstLoss<Infinity ? {wall:firstLoss}:end??created[index+1]);
        if (clocksOK(grant) && losses.length===1 && end?.epoch===grant.epoch) {
            const lost=losses[0];
            const origin={wall:firstLoss,ms:grant.ms+firstLoss-grant.wall,epoch:grant.epoch};
            const next=devices[sources.indexOf(lost.source)]?.filter(s=>s.start>firstLoss && s.start<end.wall);
            // Hangup can end the pause before the dismissed app is relaunched.
            const until=next?.[0]?.start??end.wall;
            observe('loss to observed mic pause',origin,'paused',{wall:until});
            const interruptions=events.filter(e=>e.kind==='presence' && e.reason==='interrupted' &&
                e.slot===sources.indexOf(lost.source)+1 && e.wall>=grant.wall && e.wall<until);
            if (interruptions.length===1) interval('backend link loss to paused mic',interruptions[0],
                e=>e.kind==='peerPause' && e.reason==='confirmed' && e.source!==lost.source);
            if (next?.length===1) {
                both(prefix+'relaunch to observed Join',(_,source)=>{
                    if (source!==lost.source) return;
                    const join=next[0].samples.find(x=>x.request>=next[0].start && x.until<end.wall && x.states?.includes('join'));
                    if (join) return unit(join.until-next[0].start);
                });
                const tokens=events.filter(e=>e.kind==='tokenIssue' && e.reason==='success' &&
                    e.wall>=next[0].start && e.wall<end.wall && e.epoch===grant.epoch);
                if (tokens.length===1) {
                    const token=tokens[0];
                    const auth=backend.find(e=>e.epoch===token.epoch && e.op===token.op && e.kind==='auth');
                    const receipt=backend.find(e=>e.epoch===token.epoch && e.op===token.op && e.kind==='receipt');
                    if (auth?.slot===sources.indexOf(lost.source)+1 && receipt?.wall>=next[0].start) {
                        observe('rejoin request to observed Live',receipt,'live',end);
                        interval('rejoin request to Live update',receipt,e=>e.kind==='render' && e.live);
                        interval('rejoin request to restored mic',receipt,e=>e.kind==='peerResume' && e.reason==='confirmed');
                    }
                }
            }
        }
        observe('revocation to observed idle',end,'ready',created[index+1]);
    }
    return rows;
}
