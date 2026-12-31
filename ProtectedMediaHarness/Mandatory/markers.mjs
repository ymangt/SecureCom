// Frequency labels belong to scripts/synthetic-audio.mjs. Process every fixed
// 10 ms callback in order. No fitted delay, shifting, best window or cropping.
const width=480, bins=Array.from({length:100},(_,i)=>2*Math.cos(Math.PI*(i+8)/width));

export function decodeMarkers(bytes,times,slot) {
    if (!Buffer.isBuffer(bytes) || bytes.length!==times.length*width*2 || !times.length ||
        times.some((t,i)=>!Number.isSafeInteger(t)||(i && t<=times[i-1]))) throw Error('telemetry');
    const pcm=new Int16Array(width);
    let wrong=0, stray=0, silent=0, transitions=0;
    const runs=[];
    for (let block=0;block<times.length;block++) {
        let energy=0;
        for(let i=0;i<width;i++) {
            const v=bytes.readInt16LE((block*width+i)*2);
            pcm[i]=v;
            energy+=v*v;
        }
        if (energy<width*700**2) { silent++; continue; }
        let index=-1,max=0;
        for(let i=0;i<bins.length;i++) {
            let a=0,b=0;
            const coeff=bins[i];
            for(let j=0;j<width;j++) {
                const s=pcm[j]+coeff*a-b;
                b=a;
                a=s;
            }
            const power=a*a+b*b-coeff*a*b;
            if(power>max) { index=i; max=power; }
        }
        if (2*max/(width*energy)<0.80) { transitions++; continue; }
        if (Math.floor(index/50)!==slot) { wrong++; continue; }
        const marker=(index%50)*3%50; // 17 * 3 = 1 mod 50
        const prev=runs.at(-1);
        if (prev?.id===marker) { prev.n++; prev.last=block; }
        else runs.push({id:marker,n:1,first:block,last:block});
    }
    let expected=0;
    for (const r of runs) {
        if (r.id!==expected) stray++;
        expected=r.id+1;
    }
    const duration=runs.length ? (runs.at(-1).last-runs[0].first+1)*10 : 0;
    const ok=!wrong && !stray && runs.length===50 && runs.every(r=>r.n>=4 && r.n<=19) &&
        duration>=6860 && duration<=7150;
    if(!ok) console.log('unmatched marker ordinals / duration in blocks',
        runs.filter((r,i)=>r.n<4 || r.n>19 || r.id!==(i?runs[i-1].id+1:0)).map(r=>[r.id,r.n,r.first]));
    return {ok,wrong,stray,silent,transitions,count:runs.length,duration,
        min:Math.min(...runs.map(r=>r.n)),first:times[runs[0]?.first],last:times[runs.at(-1)?.last]};
}

function percentiles(a) {
    if (!a.length || a.some(t=>!Number.isFinite(t)||t<0)) throw Error('telemetry');
    a.sort((a,b)=>a-b);
    return [50,95,99].map(p=>Math.round(a[Math.ceil(a.length*p/100)-1])).join('/');
}
// Attribute sample increases by the time NetEq reported them, on the
// receiver's own clock. This does not estimate where speech was affected.
export function concealment(sink,{first,last}) {
    const {concealedAt:at,concealedSamples:samples,concealed}=sink;
    if (!Array.isArray(at) || !Array.isArray(samples) || at.length!==samples.length ||
        !Number.isSafeInteger(first) || !Number.isSafeInteger(last) || first>last) throw Error('telemetry');
    const totals=[0,0,0];
    for (const [i,t] of at.entries()) {
        if (!Number.isSafeInteger(t) || (i && t<=at[i-1]) || !Number.isSafeInteger(samples[i]) ||
            samples[i]<=0) throw Error('telemetry');
        totals[t<first ? 0 : t<=last ? 1 : 2]+=samples[i];
    }
    if (totals.reduce((n,v)=>n+v,0)!==concealed) throw Error('telemetry');
    return totals;
}
export function analyze({sender,target,out,received,expected,slot,profile,scenario,extra}) {
    const source=sender.measures, sink=target.measures;
    const a=decodeMarkers(Buffer.from(source.input,'base64'),source.inputTimes,slot);
    const b=decodeMarkers(Buffer.from(sink.output,'base64'),sink.outputTimes,slot);
    const maxGapUs=times=>Math.round(Math.max(...times.slice(1).map((t,i)=>t-times[i]))/1000);
    console.log('callbackGapsUs',profile,scenario,slot,maxGapUs(source.inputTimes),maxGapUs(sink.outputTimes));
    console.log('markers',profile,scenario,slot,'input/output',a.count,b.count,'wrong',a.wrong,b.wrong,
        'order',a.stray,b.stray,'minimum',a.min,b.min,'durationMs',a.duration,b.duration);
    if (!a.ok || !b.ok) {
        console.log('concealment',sink.concealed,sink.events);
        throw Error('markers');
    }
    console.log('concealedSamples',profile,scenario,slot,'before/during/after',...concealment(sink,b));
    const active=out.filter(r=>!r.probe);
    const firstUs=Math.round((b.first-a.first)/1e3), lastUs=Math.round((b.last-a.last)/1e3);
    const firstOpen=received.find(r=>!r.probe);
    const startupUs=Math.round((firstOpen.finish-source.start)/1e3);
    if (!(sink.samples>0 && source.rss>0 && source.cpuUs>0 && firstUs>=0 && lastUs>=0 &&
          firstUs<=250000 && lastUs<=250000)) throw Error('telemetry');
    const jitter=received.slice(1).map((r,i)=>Math.abs((r.start-expected[i+1].pacedAt)-
        (received[i].start-expected[i].pacedAt))/1e3);
    console.log('cost',profile,scenario,slot,'firstUs',firstUs,'lastUs',lastUs,'firstOpenUs',startupUs,
        'cpuUs',source.cpuUs,'peakBytes',source.rss,'queueUs',percentiles(active.map(r=>(r.start-r.queuedAt)/1e3)),
        'paceUs',percentiles(active.map(r=>(r.pacedAt-r.finish)/1e3)),'variationUs',percentiles(jitter),
        'jitterBufferMs',Math.round(sink.delay/sink.samples),'concealed',sink.concealed,
        'events',sink.events,'interruptions',sink.interruptions,'interruptionMs',sink.interruptionMs,
        'extraBytes',extra,'frames',out.length);
}
