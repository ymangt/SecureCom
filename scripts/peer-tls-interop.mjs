import { suite } from './peer-tls-profile.mjs';
// Independent approval codec and stdio relay. Synthetic test keys only.
// Do not log child output, signatures, transcripts or wire data, even on failure.
import { spawn } from 'node:child_process';
import { createHash, generateKeyPairSync, createPublicKey, randomUUID, sign, verify } from 'node:crypto';
import { createInterface } from 'node:readline';
import { resolve } from 'node:path';
import { readFileSync, realpathSync } from 'node:fs';
import { ApprovalWindow } from './peer-tls-service.mjs';

const reference=process.argv.includes('--reference');
const simulator=process.argv.slice(2).find(arg=>arg!=='--reference');
const check=(condition,stage)=>{ if(!condition) throw new Error(stage); };
const concat=(...items)=>Buffer.concat(items.map(item=>Buffer.from(item)));
const hash=(...items)=>createHash('sha256').update(concat(...items)).digest();
const uuid=s=>Buffer.from(s.replaceAll('-',''),'hex');
const u64=n=>{ const bytes=Buffer.alloc(8); bytes.writeBigUInt64BE(BigInt(n)); return bytes; };
const field=value=>{
    const bytes=Buffer.from(value);
    const size=Buffer.alloc(2);
    size.writeUInt16BE(bytes.length);
    return concat(size,bytes);
};
const der=Buffer.from('308207b2300b0609608648016503040312038207a100','hex');
const publicKey=raw=>createPublicKey({key:concat(der,raw),format:'der',type:'spki'});

// Public NIST ACVP examples in the authenticated 3.5.10 source, version 42.
function vectors() {
    const dir=resolve(realpathSync('build/PeerTLS/macosx'),'../openssl-3.5.10/test/recipes/30-test_evp_data');
    const file=readFileSync(resolve(dir,'evppkey_ml_dsa_sigver.txt'),'utf8');
    return [31,33].flatMap(n=>{
        const part=file.split('PublicKeyRaw = ML_DSA_65_'+n+':ML-DSA-65:')[1].split('PublicKeyRaw')[0];
        check(part.includes('Result = VERIFY_ERROR')===(n===31),'ACVP verdict');
        return [part.split('\n')[0],part.match(/^Output = (\w+)$/m)[1],part.match(/^Input = (\w+)$/m)[1],
            part.match(/^Ctrl = hexcontext-string:(\w+)$/m)[1]].map(hex=>Buffer.from(hex,'hex'));
    });
}
const published=vectors();

if(reference) {
    const rfc=readFileSync('build/PeerTLS/rfc9881.txt');
    check(hash(rfc).toString('hex')==='20ae3b519bc69e32989fa6e625ab8746453eddf457e20ddbfd79d841a44237a2','RFC hash');
    const keys=[...rfc.toString().matchAll(/-----BEGIN PUBLIC KEY-----([\s\S]*?)-----END PUBLIC KEY-----/g)];
    const bytes=Buffer.from(keys[1][1],'base64');
    check(bytes.length===1974 && bytes.subarray(0,22).equals(der) &&
        publicKey(bytes.subarray(22)).export({type:'spki',format:'der'}).equals(bytes),'RFC 9881 C.2');
    console.log('RFC 9881 C.2 ML-DSA-65 DER round trip passed');
}

function endpoint(slot,initiator) {
    const ios=slot===2 && simulator;
    const path=resolve(process.env.SC_PEER_BIN ?? 'build/PeerTLS',ios?'iphonesimulator-peer':
        reference && slot===1 ? 'reference-peer' : 'macosx-peer');
    const args=[String(slot),String(initiator)];
    const proc=ios ? spawn('xcrun',['simctl','spawn',simulator,path,...args]) : spawn(path,args);
    const finished=new Promise(resolve=>{
        proc.once('error',()=>resolve(-1));
        proc.once('close',code=>resolve(code));
    });
    proc.stderr.resume();
    proc.stdin.on('error',()=>{}); // EOF/exit checked on read and teardown
    const lines=createInterface({input:proc.stdout})[Symbol.asyncIterator]();
    async function read(){
        const {done,value}=await lines.next();
        check(!done && value.length<=16384,'endpoint EOF or overrun');
        return value;
    }
    function write(data) {
        proc.stdin.write((Buffer.isBuffer(data)?data.toString('base64'):data)+'\n');
    }
    async function bytes(n) {
        const encoded=await read();
        const b=Buffer.from(encoded,'base64');
        check(b.length===n && b.toString('base64')===encoded,'field encoding');
        return b;
    }
    return {proc,finished,write,read,bytes};
}

export async function records(peers,id,initiator,first,window,setTime,mediaPort=7880,approvalPort=8787) {
    check([mediaPort,approvalPort].every(n=>Number.isInteger(n) && n>=1024 && n<=65535),'fixture ports');
    const devices=await Promise.all(peers.map(p=>p.bytes(1952)));
    const spkis=await Promise.all(peers.map(p=>p.bytes(1974)));
    const approvalStarted=performance.now();
    let submissionBytes=0, receiptBytes=0;
    check(!devices[0].equals(devices[1]) && !spkis[0].equals(spkis[1]),'distinct keys');
    for(const spki of spkis) {
        check(spki.subarray(0,22).equals(der) &&
            publicKey(spki.subarray(22)).export({type:'spki',format:'der'}).equals(spki),'SPKI');
    }
    const domain=concat(field('http://127.0.0.1:'+approvalPort),field('ws://127.0.0.1:'+mediaPort));
    const context=hash(field('SecureCom call v3'),[0,Number(suite)],field(domain),uuid(id),[initiator],
        ...devices.map((d,i)=>concat([i+1],hash(d),uuid('00000000-0000-4000-8000-00000000000'+(i+1)))),
        field('securecom-'+id));
    // Provision an independent test anchor from the two original endpoint
    // outputs before constructing the directory presented to either peer.
    const compared=hash(field('SecureCom pair v1'),field(domain),[1],field(devices[0]),[2],field(devices[1]));
    const approvals=[];
    for(const i of [0,1]) {
        const challengeID='00000000-0000-4000-9000-00000000000'+(i+1);
        const nonce=Buffer.alloc(32,i+1);
        const payload=concat(field('SecureCom consent v3'),context,[i+1],uuid(challengeID),
            u64(1799999995000),u64(1800000055000),nonce,hash(spkis[i]));
        const message=concat('SecureCom approval v3\n',payload.toString('base64url'));
        check(payload.length===151 && message.length===224,'codec sizes');
        // Separate synthetic P-256 comparisons. An optional mismatch must not
        // affect either peer's required signature or the final transcript.
        const comparison=generateKeyPairSync('ec',{namedCurve:'prime256v1'});
        const ecdsaSignature=sign('sha256',i===0 ? message : concat(message,[10]),
            comparison.privateKey).toString('base64');
        approvals[i]={challengeID,issuedAt:1799999995000,expires:1800000055000,
            nonce,spki:spkis[i],message,device:publicKey(devices[i]),ecdsa:comparison.publicKey,ecdsaSignature};
        window.issue(i+1,approvals[i]);
    }
    for(const i of [first-1,2-first]){
        const p=peers[i];
        for(const input of [...published,id,compared,...devices,...spkis]) p.write(input);
        const {challengeID,message}=approvals[i];
        p.write(message);
        check((await p.bytes(32)).equals(context)
            && (await p.bytes(224)).equals(message),'approval bytes');
        const sig=await p.bytes(3309);
        const key=publicKey(devices[i]);
        check(verify(null,message,key,sig) && !verify(null,concat(message,[10]),key,sig)
            && !verify(null,message,publicKey(devices[1-i]),sig),'Swift signature');
        setTime(i+1===first ? 1799999999500 : 1799999999900);
        const body=Buffer.from(JSON.stringify({protocol:'sc3',suite,callID:id,
            challengeID,mlDsaSignature:sig.toString('base64'),audioLease:'v2',ecdsaSignature:approvals[i].ecdsaSignature}));
        submissionBytes+=body.length;
        const comparison=window.approve(i+1,body);
        check(comparison===(i===0?'valid':'invalid'),'optional signature disposition');
        approvals[i]=concat(field(message),field(sig),field(spkis[i]));
        const node=generateKeyPairSync('ml-dsa-65');
        p.write(node.publicKey.export({type:'spki',format:'der'}).subarray(22));
        p.write(sign(null,message,node.privateKey));
    }
    setTime(1800000000000, true);
    const transcript=hash(field('SecureCom accepted v3'),context,...approvals);
    const generation=hash(field(suite==='0002'?'SecureCom SFrame media v3':'SecureCom media v3'),transcript,[0,0,0,1,0]);
    for(const p of peers){
        p.write('accepted:'+window.acceptedSlots.join(','));
        for(const row of window.records()) {
            const json=JSON.stringify(row);
            receiptBytes+=Buffer.byteLength(json);
            p.write(json);
        }
        check((await p.bytes(32)).equals(transcript) && (await p.bytes(32)).equals(generation),'T or G');
    }
    return {submissionBytes,receiptBytes,approvalFixtureMs:+(performance.now()-approvalStarted).toFixed(2)};
}

async function run(initiator,first) {
    const callID=randomUUID();
    const peers=[endpoint(1,initiator),endpoint(2,initiator)];
    // Issuance and the two acceptances have deterministic timestamps. From
    // receipt retrieval onward, charge actual elapsed time even across awaits.
    let now=1799999995000, receiptStart;
    const clock=()=>now+(receiptStart===undefined ? 0 : Math.floor(performance.now()-receiptStart));
    const window=new ApprovalWindow(callID,clock);
    const timeout=setTimeout(()=>peers.forEach(p=>p.proc.kill()),30000);
    let bytes=0, pushes=0, bilateralMs, pullMs=0;
    const seq=[0,0], cursor=[0,0], stages=['',''];
    const commands=[{i:0,cmd:'step'},{i:1,cmd:'step'}];
    try {
        const approvals=await records(peers,callID,initiator,first,window,(t,startElapsedClock)=>{
            now=t;
            if(startElapsedClock) receiptStart=performance.now();
        });
        const deadline=Math.max(...window.records().map(row=>row.acceptedAt))+35000;
        const lanes=[window.lane(1),window.lane(2)];
        const started=performance.now();
        for(let turns=0;turns<512 && commands.length;turns++) {
            const {i,cmd,source}=commands.shift();
            const p=peers[i];
            let delivery;
            if(source!==undefined) {
                const lane=lanes[source];
                const beforePull=performance.now();
                delivery=await lane.pull(callID,cursor[source]);
                const duplicate=await lane.pull(callID,cursor[source]);
                pullMs+=performance.now()-beforePull;
                check(delivery.seq===cursor[source]+1 && duplicate.data===delivery.data,'duplicate pull');
                p.write(delivery.data);
            } else p.write(cmd);
            for(;;){
                const line=await p.read();
                if(line.startsWith('.')) { stages[i]=line.slice(1); break; }
                const packet={protocol:'sc3',suite,callID,seq:++seq[i],data:line};
                const lane=lanes[i];
                lane.push(packet);
                check(lane.push(packet)===seq[i],'lost push retry');
                commands.push({i:1-i,source:i});
                bytes+=Buffer.byteLength(line,'base64');
                pushes++;
            }
            // Advance only after the destination consumed the chunk and replied.
            if(delivery) cursor[source]=delivery.seq;
            if(bilateralMs===undefined && stages.every(s=>s==='accepted')) {
                check(clock()<deadline,'expired before bilateral acceptance');
                bilateralMs=performance.now()-started;
                commands.push({i:0,cmd:'grant'},{i:1,cmd:'grant'});
            }
        }
        check(bilateralMs!==undefined && !commands.length && stages.every(s=>s==='matched')
            && seq.every((n,i)=>n===cursor[i]),'incomplete exchange');
        const elapsed=performance.now()-started;
        const leaseRemainingMs=deadline-clock();
        check(leaseRemainingMs>0 && leaseRemainingMs<=34900 && pullMs<=elapsed && bilateralMs<=elapsed,
            'invalid timing or expired at MATCH');
        for(const p of peers) {
            p.write('end');
            p.proc.stdin.end();
            check(await p.read()==='done' && await p.finished===0,'endpoint exit');
        }
        console.log('Peer interop passed', {suite,initiator,first,reference,simulator:Boolean(simulator),...approvals,
            bytes,pushes,pullMs:+pullMs.toFixed(3),bilateralMs:+bilateralMs.toFixed(2),leaseRemainingMs,
            peakDepth:Math.max(...lanes.map(l=>l.peak)),handshakeAndControlsMs:+elapsed.toFixed(2)});
    } finally {
        clearTimeout(timeout);
        window.close();
        for(const p of peers) {
            p.proc.stdin.end();
            if(p.proc.exitCode===null) p.proc.kill();
        }
    }
}

if(import.meta.main) {
    if(simulator) check(/^[a-f0-9-]{36}$/i.test(simulator),'use an explicit disposable simulator UUID');
    for(const initiator of [1,2]) for(const first of [1,2]) await run(initiator,first);
}
