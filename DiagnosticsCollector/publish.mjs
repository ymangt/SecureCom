import { join } from 'node:path';
import { merge, parse } from '../scripts/diagnostics.mjs';
import { publish } from '../scripts/report.mjs';
import { digest, regular, hex, requireOK } from './private.mjs';

const [dir,out]=process.argv.slice(2);
requireOK(/^review-[0-9]{3,}$/.test(out));
const spec=JSON.parse(regular(join(dir,'publication.json'),500000));
if (spec.performance) {
    const data=regular(join(dir,'performance.json'));
    requireOK(digest(data)===spec.performance);
    spec.observations=JSON.parse(data);
    requireOK(spec.observations.run===spec.run && spec.observations.variant===spec.variant);
}
const inputs=[];
let size=0;
for (const l of spec.inventory) {
    if (!l.received) continue;
    try {
        requireOK(hex(l.epoch) && ['A','B','N'].includes(l.source));
        const data=regular(join(dir,'accepted',l.source+'-'+l.epoch+'.ndjson'));
        requireOK(digest(data)===l.received && size+data.length<64000000);
        const raw=data.toString('utf8');
        const [first]=parse(raw,[]);
        requireOK(first.run===spec.run && first.epoch===l.epoch && first.source===l.source);
        inputs.push(raw);
        size+=data.length;
    } catch { l.status='altered'; }
}
const result=inputs.length ? merge(inputs,spec.annotations) : {
    files:[],manifest:{version:1,run:spec.run,sources:[],warnings:['No valid evidence']},
    analysis:{approvals:[],effects:[],findings:[],samples:[],rejected:[],delays:[],observations:[],offsets:[],order:[]},
    summary:'# Collection failure\nNo validated events. Recover retained files.\n'
};
publish(join(dir,out),result,spec);
