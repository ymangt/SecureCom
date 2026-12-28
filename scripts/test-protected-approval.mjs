// Public package consumer with either the independent encoder or a real
// loopback service. Only synthetic fixture data crosses the pipes. The
// Swift process keeps both sets of private keys.
import { spawn } from 'node:child_process';
import { createHash, createPublicKey, randomUUID, verify } from 'node:crypto';
import { createInterface } from 'node:readline';
import { isAbsolute } from 'node:path';
import { isDeepStrictEqual } from 'node:util';

function requireCheck(ok, stage) {
    if (!ok) throw Error('Approval fixture failed at ' + stage);
}
const [id, executable, mode] = process.argv.slice(2);
requireCheck(!mode || mode === '--service','test mode');
requireCheck(/^[0-9a-f-]{36}$/i.test(id) && isAbsolute(executable), 'consumer selection');
const child = spawn('xcrun', ['simctl', 'spawn', id, executable, ...(mode ? [mode] : [])], {timeout: 120000});
const exited = new Promise(resolve => {
    child.on('error', () => resolve(-1));
    child.on('close', code => resolve(code));
});
child.stderr.resume();
child.stdin.on('error', () => {});
const lines = createInterface({input:child.stdout})[Symbol.asyncIterator]();
async function read(size) {
    const {done, value} = await lines.next();
    requireCheck(!done && value.length <= 21848, 'framing');
    const data = Buffer.from(value, 'base64');
    requireCheck((size === undefined || data.length === size) && data.length <= 16384 &&
        value === data.toString('base64'), 'canonical base64');
    return data;
}
async function request() {
    return JSON.parse(new TextDecoder('utf-8', {fatal:true}).decode(await read()));
}
async function expectRequest(expected) {
    requireCheck(isDeepStrictEqual(await request(),expected), 'exact client request');
}
function write(object) {
    const line = JSON.stringify(object);
    requireCheck(Buffer.byteLength(line) <= 16384, 'line limit');
    child.stdin.write(line + '\n');
}
const join = (...parts) => Buffer.concat(parts.map(part => Buffer.from(part)));
function field(data) {
    const length = Buffer.alloc(2);
    length.writeUInt16BE(Buffer.byteLength(data));
    return join(length, data);
}
const hash = (...parts) => createHash('sha256').update(join(...parts)).digest();
const uuid = text => Buffer.from(text.replaceAll('-', ''), 'hex');
function u64(n) {
    const out = Buffer.alloc(8);
    out.writeBigUInt64BE(BigInt(n));
    return out;
}
const prefix = Buffer.from('308207b2300b0609608648016503040312038207a100', 'hex');

async function exercise(approval, media, initiator, first) {
    const devices = [await read(1952), await read(1952)];
    const spkis = [await read(1974), await read(1974)];
    const id = randomUUID(), participants = [randomUUID(),randomUUID()], ids = [randomUUID(),randomUUID()];
    const domain = join(field('http://127.0.0.1:' + approval), field('ws://127.0.0.1:' + media));
    const pair = hash(field('SecureCom pair v1'),field(domain),[1],field(devices[0]),[2],field(devices[1]));
    const context = hash(field('SecureCom call v3'), [0,2], field(domain), uuid(id), [initiator],
        [1],hash(devices[0]),uuid(participants[0]), [2],hash(devices[1]),uuid(participants[1]), field('securecom-'+id));
    const issuedAt = 1799999995000, expires = issuedAt + 60000;
    const nonces = [Buffer.alloc(32,1),Buffer.alloc(32,2)];
    const messages = spkis.map((spki,i) => {
        requireCheck(spki.subarray(0,22).equals(prefix), 'public key encoding');
        const bytes = join(field('SecureCom consent v3'),context,[i+1],uuid(ids[i]),
            u64(issuedAt),u64(expires),nonces[i],hash(spki));
        requireCheck(bytes.length === 151, 'payload size');
        return 'SecureCom approval v3\n' + bytes.toString('base64url');
    });
    const version = {protocol:'sc3',suite:'0002'}, base = {...version,callID:id};
    await expectRequest(version);
    write({...version,approvalOrigin:'http://localhost:'+approval,mediaOrigin:'ws://localhost:'+media,
        entries:devices.map((key,i)=>({slot:i+1,mlDsaPublicKey:key.toString('base64')}))});
    // Out-of-band comparison control for synthetic identities only.
    write(pair.toString('base64'));
    await expectRequest(version);
    const names = ['John','Mark'];
    function view(acceptedSlots) {
        const results = Object.fromEntries(names.map((name,i)=>[name,acceptedSlots.includes(i+1)
            ? {mlDsa:'verified',ecdsa:'missing'} : {mlDsa:'pending',ecdsa:'pending'}]));
        write({...base,initiator:names[initiator-1],results,ended:false,acceptedSlots,
            roomAccess:acceptedSlots.length===2,
            descriptor:{callID:id,initiatorSlot:initiator,participant1:participants[0],participant2:participants[1]},
            approvalRemainingMs:acceptedSlots.length===1?59000:undefined,
            audioLeaseRemainingMs:acceptedSlots.length===2?34000:undefined});
    }
    view([]);
    for (const i of [0,1]) {
        await expectRequest({...base,spki:spkis[i].toString('base64')});
        write({...base,challengeID:ids[i],issuedAt,expires,nonce:nonces[i].toString('base64url'),payload:messages[i]});
    }
    const records = [];
    for (const i of [first-1,2-first]) {
        const bytes = await read(224), signature = await read(3309);
        const envelope = await read(224 + 3309 + 1974 + 6);
        requireCheck(bytes.equals(Buffer.from(messages[i])), 'message bytes');
        requireCheck(envelope.equals(join(field(bytes),field(signature),field(spkis[i]))), 'retained submission');
        const key = createPublicKey({key:join(prefix,devices[i]),type:'spki',format:'der'});
        requireCheck(verify(null,bytes,key,signature) && !verify(null,join(bytes,[10]),key,signature), 'signature');
        await expectRequest({...base,challengeID:ids[i],audioLease:'v2',mlDsaSignature:signature.toString('base64')});
        records[i] = {...base, slot:i+1, challengeID:ids[i], issuedAt, expires,
            acceptedAt:issuedAt+(i+1===first ? 4500 : 4900), nonce:nonces[i].toString('base64url'),
            spki:spkis[i].toString('base64'), mlDsaSignature:signature.toString('base64')};
        view(i+1===first ? [first] : [1,2]);
        await expectRequest({...base,slot:i+1});
        write(records[i]);
    }
    for (const record of records) {
        await expectRequest({...base,slot:record.slot});
        write(record);
    }
    // This pipe only checks framing and the Swift codec, without a service
    // or a room. It never interprets the opaque peer traffic.
    const counts = [0,0];
    while (true) {
        const sender=(await read(1))[0];
        if (!sender) break;
        requireCheck([1,2].includes(sender),'sender');
        const push=await request(), chunk=Buffer.from(push.data,'base64'), seq=++counts[sender-1];
        requireCheck(seq<=128 && isDeepStrictEqual(push,{...base,seq,data:chunk.toString('base64')}) &&
            chunk.length>0 && chunk.length<=8192,'push');
        write({...base,acceptedThrough:seq});
        await expectRequest({...base,after:seq-1});
        write({...base,seq,data:push.data});
    }
    requireCheck(counts.every(n=>n>0),'duplex wire traffic');
    requireCheck((await read(12)).toString() === 'accepted-off', 'bilateral ACCEPT without audio');
}

try {
    if (mode) {
        const {runServiceChecks} = await import('./service-approval-fixture.mjs');
        await runServiceChecks({requireCheck,read,write,join,field,hash,uuid,u64,prefix});
    } else for (const [label,approval,media] of [['default',8787,7880],['iphone17',8787,7880],['disposable',49120,49220]]) {
        for (const initiator of [1,2]) for (const first of [1,2]) {
            await exercise(approval, media, initiator, first);
            console.log(label, initiator, first, 'both submissions matched, both accepted, audio off');
        }
    }
    child.stdin.end();
    requireCheck((await lines.next()).done && await exited === 0, 'consumer exit');
} finally {
    if (child.exitCode === null) child.kill();
}
