// Paired ablation on the same events. No writes, network or dependency on the private control socket.
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { merge } from './diagnostics.mjs';
const median=values=>{
    const v=values.toSorted((a,b)=>a-b);
    return v.length?+((v[Math.floor(v.length/2)]+v[Math.floor((v.length-1)/2)])/2).toFixed(3):null;
};
for (const path of process.argv.slice(2)) {
    const streams=readdirSync(path).filter(f=>/^[ABN]-[0-9a-f]{32}\.ndjson$/.test(f)).map(f=>readFileSync(join(path,f),'utf8'));
    const all=merge(streams);
    const rows=all.files.flat();
    const without=merge(all.files.map(file=>file.filter(e=>e.route!=='calibrate').map(e=>JSON.stringify(e)+'\n').join('')));
    const metrics=a=>{
        const phone=a.order.filter(x=>!x.ref.startsWith('N/'));
        const widths=phone.flatMap(x=>x.aligned?[x.aligned.high-x.aligned.low]:[]);
        return {matched:a.effects.length,medianMs:median(a.effects.map(x=>x.high-x.low)),
            unaligned:phone.length-widths.length,medianRowMs:median(widths)};
    };
    const times=a=>a.map(x=>x.elapsedMs).filter(Number.isFinite).map(n=>+n.toFixed(2));
    const {analysis}=all;
    const stops=analysis.delays.filter(x=>x.stage==='cancel');
    console.log(JSON.stringify({run:all.manifest.run.slice(0,8),events:rows.length,
        bytes:streams.reduce((n,x)=>n+Buffer.byteLength(x),0),probes:analysis.samples.filter(x=>x.route==='calibrate').length,
        full:metrics(analysis),noProbes:metrics(without.analysis),approvalsMs:times(analysis.approvals),
        startupToGrantMs:all.files.filter(f=>f[0].source==='N').map(f=>f.find(e=>e.kind==='approved' && e.granted)?.ms),
        permissionToPacketsMs:times(analysis.delays.filter(x=>x.stage?.startsWith('permission to first observed incoming'))),
        localStopMs:times(stops),drops:rows.filter(e=>e.kind==='end').reduce((n,x)=>n+x.drops,0)}));
}
