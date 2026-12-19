// Read-only check of local, operator-selected revision directories. Never print evidence or input paths.
import { basename, join } from 'node:path';
import { lstatSync, readdirSync } from 'node:fs';
import { digest, hex, regular, requireOK } from '../DiagnosticsCollector/private.mjs';
import { parse } from './diagnostics.mjs';

let references=0, observations=0;
function audit(folder) {
    const files=readdirSync(folder);
    const read=name=>{
        requireOK(files.includes(name) && /^[\w.-]+$/.test(name),'path');
        const path=join(folder,name);
        requireOK(!(lstatSync(path).mode & 0o077),'permissions');
        return regular(path,256000000);
    };
    requireOK(!(lstatSync(folder).mode & 0o077),'permissions');
    const manifest=JSON.parse(read('manifest.json'));
    requireOK(hex(manifest.run) && Object.keys(manifest.hashes).length+1===files.length,'manifest');
    const events=new Set();
    for (const item of manifest.sources) {
        requireOK(['A','B','N'].includes(item.source) && hex(item.epoch),'identity');
        const data=read(item.source+'-'+item.epoch+'.ndjson');
        requireOK(digest(data)===item.sha256,'source-digest');
        const rows=parse(data.toString(),[]);
        requireOK(rows.length===item.count,'count');
        for (const row of rows) {
            requireOK(row.run===manifest.run && row.source===item.source && row.epoch===item.epoch,'ownership');
            const ref=row.source+'/'+row.epoch.slice(0,10)+'/'+row.seq;
            requireOK(!events.has(ref),'duplicate');
            events.add(ref);
        }
    }
    const positions=JSON.parse(read('analysis.json')).order.map(x=>x.ref);
    requireOK(positions.length===events.size && new Set(positions).size===events.size &&
        positions.every(x=>events.has(x)),'order');
    observations+=events.size;
    for (const name of files) {
        const data=read(name);
        if (name!=='manifest.json') requireOK(digest(data)===manifest.hashes[name],'digest');
        const text=data.toString();
        requireOK(!/FAKE-CREDENTIAL|Bearer [a-zA-Z0-9]|\/Users\/|\/private\/tmp|BEGIN .*PRIVATE KEY|setup-codes\.json|sessionHash|tokenHash|X-SC-Observation|https?:\/\/127\.0\.0\.1/.test(text),'disclosure-check');
        for (const [key] of text.matchAll(/[ABN]\/[a-f0-9]{10}\/[0-9]+/g)) {
            requireOK(events.has(key),'reference');
            references++;
        }
        if (name==='Report.html') for (const [,target] of text.matchAll(/href="([^"]+)"/g))
            requireOK(target.startsWith('#')?text.includes('id="'+target.slice(1)+'"'):
                basename(target)===target && files.includes(target),'link');
    }
}
const directories=process.argv.slice(2);
try {
    requireOK(directories.length>0,'select-revisions');
    for (const path of directories) audit(path);
    console.log({revisions:directories.length,observations,references});
} catch (error) {
    console.error(error.safe??'audit-failed');
    process.exitCode=1;
}
