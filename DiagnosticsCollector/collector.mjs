import { createServer } from 'node:https';
import { execFileSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync, writeFileSync, statfsSync } from 'node:fs';
import { isIPv4 } from 'node:net';
import { join } from 'node:path';
import { X509Certificate } from 'node:crypto';
import { atomic, body, childPath, directory, digest, hex, id, requireOK, regular } from './private.mjs';
import { parse } from '../scripts/diagnostics.mjs';

const MAX = 32_000_000;
export const bytesUsed = r => r.launches.reduce((n,l)=>n+(l.receipt?.bytes ?? 0),0);
export const name = l => l.source + '-' + l.epoch + '.ndjson';
export const space = path => { const s = statfsSync(path); return s.bavail * s.bsize; };

export class Library {
    constructor(root) {
        this.root = directory(root);
        this.runs = new Map();
        this.broken = [];
        for (const run of readdirSync(root).filter(hex)) {
            try {
                const dir = childPath(this.root,run);
                const r = JSON.parse(regular(join(dir,'run.json'),4_000_000));
                requireOK(r.run === run && Number.isSafeInteger(r.number));
                this.runs.set(run,r);
                for (const l of r.launches) {
                    if (!l.epoch || r.retired) continue;
                    requireOK(hex(l.epoch) && ['A','B','N'].includes(l.source));
                    const file = join(dir,'accepted',name(l));
                    if (existsSync(file) && !l.receipt) this.admit(r,l,regular(file),l.sealed);
                    if (l.receipt && (!existsSync(file) || digest(regular(file)) !== l.receipt.sha256)) {
                        l.error = 'altered-or-missing';
                    }
                }
            } catch { this.broken.push(run); }
        }
    }
    dir(r) { return childPath(this.root,r.run); }
    save(r,l,event) {
        if (event) {
            r.history.push({at:Date.now(),launch:l?.launch,event});
            if (r.history.length > 2000) { r.history.shift(); r.historyPruned = true; }
        }
        atomic(join(this.dir(r),'run.json'),JSON.stringify(r));
    }
    create(profile,minutes,description='') {
        requireOK(Number.isInteger(minutes) && minutes >= 1 && minutes <= 240);
        requireOK(space(this.root)>256_000_000,'low-space');
        const path = join(this.root,'counter');
        const number = Math.max(existsSync(path) ? Number(regular(path)) : 0,...[...this.runs.values()].map(r=>r.number))+1;
        requireOK(Number.isSafeInteger(number));
        atomic(path,String(number));
        const r = {run:id(), number, profile, description:description.slice(0,512), start:Date.now(), conflictBytes:0,
            until:Date.now()+minutes*60000, expected:['A','B','N'], launches:[], history:[], revisions:[]};
        this.save(r,null,'reserved');
        this.runs.set(r.run,r);
        return r;
    }
    reserve(r,source,attach=false) {
        requireOK(!r.stop && r.until>Date.now() && r.expected.includes(source) && r.launches.length < 64);
        const l = {source,launch:id(),attach,at:Date.now(),epoch:source==='N'?undefined:id()};
        r.launches.push(l);
        this.save(r,l,'expected');
        return l;
    }
    stop(r) {
        if (!r.stop) {
            r.stop = {id:id(), at:Date.now()};
            this.save(r,null,'stop-requested');
        }
        return r.stop.id;
    }
    issue(r,l,recovery=false) {
        requireOK(l.source !== 'N' && (recovery ? !!r.stop : !r.stop));
        const token = id()+id();
        l.tokenHash = digest(token);
        l.recovery = recovery;
        l.expires = recovery ? Date.now()+900000 : r.until+900000;
        if (recovery) l.recoveryCommand = id();
        this.save(r,l,recovery?'recovery-authorized':'armed');
        return {v:1,run:r.run,source:l.source,launch:l.launch,epoch:l.epoch,token,until:r.until,
            expires:l.expires,recovery,approval:r.profile.approval,probes:!!r.profile.probes,
            destination:r.profile.destination,command:l.recoveryCommand};
    }
    admit(r,l,data,expected) {
        const sha256 = digest(data), bytes = data.length;
        requireOK(bytes && bytes <= MAX && expected?.sha256 === sha256 && expected.bytes === bytes,'integrity');
        if (l.receipt && l.receipt.sha256 === sha256) {
            requireOK(digest(regular(join(this.dir(r),'accepted',name(l))))===sha256,'altered-or-missing');
            return l.receipt;
        }
        const warnings = [];
        let rows;
        try { rows = parse(new TextDecoder('utf-8',{fatal:true}).decode(data),warnings); }
        catch { requireOK(false,'malformed'); }
        const first = rows[0], end = rows.at(-1);
        requireOK(first && first.run===r.run && first.source===l.source && first.epoch===l.epoch,'identity');
        requireOK((!l.build || first.build===l.build) && (!first.mode || first.mode === (l.source==='N'?'node':r.profile.mode)), 'build');
        const dir = this.dir(r);
        const file = join(directory(join(dir,'accepted')),name(l));
        if (l.receipt || (existsSync(file) && digest(regular(file)) !== sha256)) {
            const quarantine = join(directory(join(dir,'conflicts')),name(l));
            if (!existsSync(quarantine) && r.conflictBytes + bytes < 64000000) {
                writeFileSync(quarantine,data,{flag:'wx',mode:0o600,flush:true});
                r.conflictBytes += bytes;
            }
            l.conflict = true;
            this.save(r,l,'conflict');
            requireOK(false,'conflict');
        }
        requireOK(bytes+bytesUsed(r)<64000000 && space(dir)>bytes+5000000,'capacity');
        requireOK(!r.launches.some(other=>other!==l && other.epoch?.slice(0,10)===l.epoch.slice(0,10)), 'collision');
        requireOK((end.kind==='end' && end.reason!=='privacy') || (l.interrupted && end.kind!=='end' && !l.withheld) || l.recovery || l.source==='N','recovery-required');
        if (!existsSync(file)) atomic(file,data);
        l.receipt = {run:r.run,source:l.source,epoch:l.epoch,sha256,bytes,seq:end.seq,count:rows.length,
            clean:end.kind==='end',loss:warnings.some(w=>/gap|drops|truncated|missing/.test(w)),at:Date.now()};
        l.error = undefined;
        this.save(r,l,'verified');
        return l.receipt;
    }
}

// One leaf per explicitly selected address, delivered out of band by the paired Xcode adapter.
export function identity(root, host) {
    requireOK(isIPv4(host) && host!=='0.0.0.0');
    const dir = directory(join(root,'tls-'+host));
    const key = join(dir,'key.pem'), cert = join(dir,'certificate.pem');
    // No live ticket spans five hours. Rotate ahead of expiry on the next new listener.
    if (!existsSync(cert) || Date.parse(new X509Certificate(regular(cert)).validTo)<=Date.now()+18000000) {
        if (existsSync(key)) regular(key);
        const bin = ['/opt/homebrew/bin/openssl','/usr/local/bin/openssl','/usr/bin/openssl'].find(existsSync);
        atomic(join(dir,'config'), '[req]\nprompt=no\ndistinguished_name=name\nx509_extensions=ext\n[name]\nCN='+host+
            '\n[ext]\nsubjectAltName=IP:'+host+'\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nbasicConstraints=critical,CA:FALSE\n');
        execFileSync(bin,['req','-x509','-newkey','rsa:2048','-nodes','-days','30','-sha256','-config',join(dir,'config'),
            '-out',cert,'-keyout',key],{stdio:'ignore',timeout:10000});
    }
    const leaf = new X509Certificate(readFileSync(cert));
    requireOK(Date.parse(leaf.validTo)>Date.now()+18000000,'renew-certificate');
    return {cert:regular(cert),key:regular(key),pin:digest(leaf.raw)};
}

export function collector(lib, tls, destination, hooks={}) {
    let active = 0, window = 0, hits = 0;
    const waiting = new Map();
    const wake = r => { for (const l of r.launches) waiting.get(l.launch)?.(); };
    const server = createServer({...tls,minVersion:'TLSv1.2',headersTimeout:5000,requestTimeout:30000,
        maxHeaderSize:2048,keepAliveTimeout:3000}, async (req,res)=>{
        const send = (value,status=200) => {
            if (!res.destroyed) res.writeHead(status,{'Content-Type':'application/json','Cache-Control':'no-store'}).end(JSON.stringify(value));
        };
        let l,r;
        active++;
        try {
            if (Date.now()-window>60000) { hits=0; window=Date.now(); }
            requireOK(++hits<=360 && active<=12 && req.method==='POST' && ['/control','/file'].includes(req.url),'limit');
            const h=req.headers, run=h['x-run'], launch=h['x-launch'];
            r=lib.runs.get(run);
            const candidate=r?.launches.find(x=>x.launch===launch);
            requireOK(r?.profile.destination===destination && candidate?.tokenHash && candidate.expires>Date.now()
                && h['x-source']===candidate.source && h['x-epoch']===candidate.epoch
                && candidate.tokenHash===digest(h.authorization??''),'unauthorized');
            l=candidate;
            const n=Number(h['content-length']);
            requireOK(!h['transfer-encoding'] && Number.isInteger(n) && n>0 && n<=(req.url==='/file'?MAX:2048),'size');
            const auth = l.tokenHash;
            const data=await body(req,n);
            requireOK(auth===l.tokenHash && l.expires>Date.now() && n===data.length,'unauthorized');
            l.contact=Date.now();
            const command=l.recovery?l.recoveryCommand:r.stop?.id;
            if (req.url==='/file') {
                requireOK(command && h['x-command']===command && l.sealed && (!l.withheld || l.recovery),'not-sealed');
                requireOK(data.at(-1)===10,'malformed');
                if (!l.receipt) lib.save(r,l,'received');
                requireOK(h["x-digest"]===digest(data), "integrity");
                const receipt=lib.admit(r,l,data,l.receipt ? {sha256:h["x-digest"],bytes:n} : l.sealed);
                requireOK(receipt.sha256===l.sealed.sha256 && receipt.bytes===l.sealed.bytes,'integrity');
                if (hooks.dropReceipt?.(receipt)) return res.destroy();
                return send(receipt);
            }
            const m=JSON.parse(data);
            requireOK(m.v===1 && ['recording','ack','sealed','withheld','failed'].includes(m.state));
            const reply=()=>{
                if (auth!==l.tokenHash || Date.now()>=l.expires) return send({error:'expired'},403);
                send({run,launch,epoch:l.epoch,command:l.recovery?l.recoveryCommand:r.stop?.id,mark:r.mark});
            };
            l.controlBytes=(l.controlBytes??0)+n;
            if (m.state==='recording') {
                requireOK(!l.recovery && !l.sealed && !l.withheld && !l.ack && /^[a-f0-9]{64}$/.test(m.build)
                    && (!l.build || l.build===m.build) && Number.isSafeInteger(m.seq) && m.seq>=0
                    && Number.isSafeInteger(m.drops) && m.drops>=0 && m.mode===r.profile.mode);
                const first=!l.build;
                if (first && l.timings?.length) l.timings.at(-1).recordingAt=Date.now();
                Object.assign(l,{build:m.build,seq:m.seq,drops:m.drops});
                lib.save(r,l,first?'recording':undefined);
                if (first || r.stop || m.mark!==r.mark && r.mark) return reply();
                waiting.get(launch)?.();
                const timer=setTimeout(()=>waiting.get(launch)?.(),12000);
                const finish=()=>{clearTimeout(timer); if (waiting.get(launch)===finish) waiting.delete(launch); reply();};
                waiting.set(launch,finish);
                res.once('close',()=>{clearTimeout(timer);if(waiting.get(launch)===finish)waiting.delete(launch);});
                return;
            }
            if (m.state==='withheld' || m.state==='failed') {
                l.withheld=true;
                if (m.state==='failed') l.failed=true;
            } else {
                requireOK(command && command===m.command && (!l.withheld || l.recovery));
                if (m.state==='ack') {
                    if (l.ack) return reply();
                    l.ack=Date.now();
                }
                else {
                    requireOK((l.ack || l.recovery) && Number.isInteger(m.bytes) && m.bytes>0 && m.bytes<=MAX
                        && /^[a-f0-9]{64}$/.test(m.sha256));
                    if (!l.receipt) l.sealed={bytes:m.bytes,sha256:m.sha256,at:Date.now()};
                    if (r.launches.some(x=>x!==l && x.build && !x.ack && !x.withheld)) l.overlap=true;
                }
            }
            lib.save(r,l,m.state);
            reply();
        } catch (e) {
            if (l && !l.receipt) { l.error=e.safe??'invalid'; try { lib.save(r,l,'retry-pending'); } catch {} }
            send({error:e.safe??'invalid'},400);
        } finally { active--; }
    });
    server.maxConnections=24;
    server.setTimeout(35000);
    return {server,wake};
}
