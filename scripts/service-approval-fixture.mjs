// Simulator-only interop. Temp directories are unique per call. No installed
// profiles, persistence shared with the app, media server or external origin.
import {createPublicKey, randomBytes, verify} from 'node:crypto';
import {once} from 'node:events';
import {mkdtempSync, readFileSync, rmSync} from 'node:fs';
import {createServer} from 'node:http';
import {tmpdir} from 'node:os';
import {join as path} from 'node:path';
import {capture, randomID} from '../Backend/diagnostics.mjs';
import {createService} from '../Backend/server.mjs';
import {parse} from './diagnostics.mjs';

const protocol = {protocol:'sc3',suite:'0002'};
const fresh = () => randomBytes(32).toString('hex');
async function listen(server,port=0) {
    server.listen(port,'127.0.0.1');
    await once(server,'listening');
    return server.address().port;
}
async function ports() {
    const a=createServer(), b=createServer();
    try {
        return {approvalPort:await listen(a),mediaPort:await listen(b)};
    } finally {
        a.close();
        b.close();
    }
}

async function exercise(io, recording, initiator, first) {
    const {requireCheck:check,read,write,join,field,hash,uuid,u64,prefix}=io;
    const devices=[await read(1952),await read(1952)];
    const spkis=[await read(1974),await read(1974)];
    const {approvalPort,mediaPort}=await ports();
    const profile={approval:`http://127.0.0.1:${approvalPort}`,media:`ws://127.0.0.1:${mediaPort}`};
    const domain=join(field(profile.approval),field(profile.media));
    const pair=hash(field('SecureCom pair v1'),field(domain),[1],field(devices[0]),[2],field(devices[1]));
    const sessions=[fresh(),fresh()];
    const directory=mkdtempSync(path(tmpdir(),'sc-consent-'));
    const diagnostics=recording ? capture(directory,randomID()) : undefined;
    let mediaCalls=0, peak=0;
    const forbidden=()=>{ mediaCalls++; throw Error('Unexpected provider dependency'); };
    const service=createService({profile,directory,diagnostics,now:()=>1800000000000,
        media:{open:forbidden,issue:forbidden,end:forbidden}});
    const requests=[];
    const readView=(slot,route,params={})=>service.handle('/'+route,{...protocol,...params},'Bearer '+sessions[slot]);
    try {
        const codes=JSON.parse(readFileSync(path(directory,'setup-codes.json')));
        for (const [i,user] of ['John','Mark'].entries()) {
            await service.handle('/register',{user,code:codes[user],session:sessions[i],
                mlDsaPublicKey:devices[i].toString('base64')});
        }
        const saved=readFileSync(path(directory,'state.json'));
        service.server.prependListener('request',(req,res)=>{
            const actor=sessions.findIndex(s=>'Bearer '+s===req.headers.authorization);
            requests.push({path:req.url,actor,method:req.method});
            res.once('finish',()=>{ peak=Math.max(peak,service.activity().queuedBytes); });
        });
        await listen(service.server,approvalPort);
        write({approvalPort,mediaPort,sessions,pair:pair.toString('base64')});
        const original=[];
        for (const i of [first-1,2-first]) {
            original[i]={message:await read(224),signature:await read(3309),envelope:await read(5513)};
        }
        const flights=[0,0];
        for (;;) {
            const sender=(await read(1))[0];
            if (!sender) break;
            check(sender<=2 && ++flights[sender-1]<=128,'relay bounds');
        }
        const view=await readView(0,'state');
        const {callID,descriptor:d}=view;
        check(view.roomAccess && d?.initiatorSlot===initiator && view.audioLeaseRemainingMs===35000,'service authority');
        const context=hash(field('SecureCom call v3'),[0,2],field(domain),uuid(callID),[initiator],
            [1],hash(devices[0]),uuid(d.participant1),[2],hash(devices[1]),uuid(d.participant2),field('securecom-'+callID));
        for (const [i,{message,signature,envelope}] of original.entries()) {
            const receipt=await readView(1-i,'approvalRecord',{callID,slot:i+1});
            const data=join(field('SecureCom consent v3'),context,[i+1],uuid(receipt.challengeID),u64(receipt.issuedAt),
                u64(receipt.expires),Buffer.from(receipt.nonce,'base64url'),hash(spkis[i]));
            const expected=Buffer.from('SecureCom approval v3\n'+data.toString('base64url'));
            check(message.equals(expected) && receipt.spki===spkis[i].toString('base64') &&
                receipt.mlDsaSignature===signature.toString('base64') && receipt.acceptedAt===1800000000000 &&
                envelope.equals(join(field(expected),field(signature),field(spkis[i]))),'exact service/consumer bytes');
            const key=createPublicKey({key:join(prefix,devices[i]),type:'spki',format:'der'});
            check(verify(null,expected,key,signature),'independent signature');
        }
        write(true);
        check((await read(12)).toString()==='accepted-off','bilateral ACCEPT, no audio');
        const ended=await readView(1,'state',{callID});
        check(ended.ended && !ended.roomAccess && !ended.descriptor && !mediaCalls &&
            !service.activity().queuedBytes && !service.activity().pulls,'revoked without media');
        check(readFileSync(path(directory,'state.json')).equals(saved),'enrollment unchanged');
        check(requests.every(r=>r.actor>=0 && r.method==='POST' && ['/directory','/call','/challenge','/approve',
            '/approvalRecord','/relayPush','/relayPull','/hangup','/state'].includes(r.path)),'service route allowlist');
        check(requests.filter(r=>r.path==='/approve').map(r=>r.actor).join(',')===[first-1,2-first].join(',') &&
            requests.filter(r=>r.path==='/approvalRecord').length===4,'receipt while pending');
        for (const i of [0,1]) {
            check(flights[i]>0 && requests.filter(r=>r.path==='/relayPush' && r.actor===i).length===flights[i]+1 &&
                requests.filter(r=>r.path==='/relayPull' && r.actor===1-i).length===flights[i]+1,'retry accounting');
        }
        check(peak>0 && peak<=2*8*8192,'bounded relay');
        if (diagnostics) {
            check(await diagnostics.close(),'capture sealed');
            const raw=readFileSync(diagnostics.file,'utf8'), warnings=[];
            const evidence=parse(raw,warnings);
            check(!warnings.length && !evidence.at(-1).drops &&
                evidence.filter(e=>e.kind==='approved').length===2 &&
                evidence.filter(e=>e.kind==='recordServed').length===4 &&
                evidence.filter(e=>e.kind==='relay' && e.reason==='retry').length===2 &&
                evidence.filter(e=>e.kind==='revoked').length===1,'service evidence');
            check(![callID,profile.approval,profile.media,'directory','register',...sessions,
                ...[pair,...devices,...spkis].map(x=>x.toString('base64')),
                ...original.flatMap(x=>[x.message.toString(),x.signature.toString('base64')])].some(s=>raw.includes(s)),
                'private service fields excluded');
        }
        console.log('HTTP',recording?'capture':'ordinary',initiator,first,'both accepted, audio off, ended',
            'chunks',flights.join('/'),'peak bytes',peak);
    } finally {
        await service.shutdown(1000);
        service.server.closeAllConnections();
        await diagnostics?.close();
        rmSync(directory,{recursive:true,force:true});
    }
}


async function transport({requireCheck:check,write,read}) {
    const idle=JSON.stringify({...protocol,ended:false,roomAccess:false,results:{}});
    const cases=[
        ...[16383,16384,16385].map(size=>({body:idle.padEnd(size)})),
        {body:Buffer.concat([Buffer.from(idle),Buffer.of(0xff)])},
        // Duplicate "suite" with an escaped key in the outer object only.
        {body:'{"\\u0073uite":"0002",'+idle.slice(1)},
        {body:idle.replace('false','1e0')},
        {body:JSON.stringify({ended:false,roomAccess:false,results:{}})},
        {body:idle.replace('"roomAccess":false','"roomAccess":true')},
        {headers:{'content-encoding':'unexpected'}},
        {headers:{'cache-control':'public'}},
        {status:302,headers:{location:'/should-never-follow'}},
        {status:409,body:JSON.stringify({error:'Audio protocol upgrade required'})},
        {status:429,headers:{'retry-after':'10'}},
        {status:503,headers:{'retry-after':'1'}},
        {status:429,headers:{'retry-after':'-1'}},
    ];
    const {approvalPort,mediaPort}=await ports();
    const sessions=[fresh(),fresh()];
    let count=0, bad=false;
    const expected=new Set(['/relayPull','/relayPush','/state','/approvalRecord','/hangup','/changes','/presence']);
    const waiting=new Map();
    const server=createServer((req,res)=>{
        const concurrent=count===2*cases.length;
        if (req.method!=='POST' || req.headers.authorization!=='Bearer '+sessions[0] ||
            req.headers['accept-encoding']!=='identity' ||
            (concurrent ? !expected.has(req.url) || waiting.has(req.url) : req.url!=='/state')) {
            bad=true;
            return res.writeHead(400).end();
        }
        req.resume();
        if (concurrent) {
            waiting.set(req.url,res);
            if (waiting.size===expected.size) {
                // Never release the relay first to make room for an End.
                for (const [route,reply] of waiting) {
                    const watch=route==='/changes' || route==='/presence';
                    reply.writeHead(watch ? 204 : 409,{'cache-control':'no-store'}).end();
                }
            }
            return;
        }
        const streamed=count>=cases.length;
        const {body=idle,headers={},status=200}=cases[count++ % cases.length];
        const bytes=Buffer.from(body);
        res.writeHead(status,{'cache-control':'no-store','content-type':'application/json; charset=utf-8',
            ...(streamed ? {'transfer-encoding':'chunked'} : {'content-length':bytes.length}),...headers});
        if (streamed) {
            res.write(bytes.subarray(0,1));
            res.write(bytes.subarray(1,bytes.length-1));
            setImmediate(()=>res.end(bytes.subarray(-1)));
        } else res.end(bytes);
    });
    try {
        await listen(server,approvalPort);
        write({approvalPort,mediaPort,sessions,pair:''});
        check((await read(12)).toString()==='transport-ok' && count===cases.length*2 && !bad,'bounded HTTP replies');
        check(waiting.size===expected.size,'control capacity while relay is busy');
        console.log(count,'length and streamed Swift responses checked, no redirects and all seven requests admitted');
    } finally {
        server.close();
        server.closeAllConnections();
    }
}

export async function runServiceChecks(io) {
    for (const recording of [false,true]) {
        for (const initiator of [1,2]) for (const first of [1,2]) await exercise(io,recording,initiator,first);
    }
    await transport(io);
}
