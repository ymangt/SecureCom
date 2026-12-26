// Local, ephemeral SFU and no-device clients. Never emit tokens, keys,
// packet data, PCM, SDP, service logs or child diagnostics.
import { RelayReceipts, SocketReceipts } from '../ProtectedMediaHarness/Mandatory/receipts.mjs';
import { createRequire } from 'node:module';
import { spawn } from 'node:child_process';
import { createHash, randomBytes, randomInt, randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { createMedia } from '../Backend/media.mjs';
import { syntheticAudio } from './synthetic-audio.mjs';

const id=process.argv[2];
const forwarding = id === '--forward';
const comparison = ['--compare','--impaired'].includes(process.argv[3]);
const barriers = process.argv[3] === '--barriers';
const extended = barriers || process.argv[3] === '--recovery';
const rebuilt = process.argv[3]==='--rebuilt';
const jobs = process.argv[3]==='--jobs';
const gcmMatrix = process.argv[3]==='--gcm-matrix';
const network = ['reorder','nack','blackout','serverBlank','serverMute','earlyMute','obsolete','token',
    'encoderJob','workerJob','networkJob'];
const target = process.argv[3];
const transport = target==='--transport' || [...network,'signal'].some(test=>target==='--'+test);
const replacements=target==='--replacements';
const disconnects=target==='--disconnects';
const cutoff=target==='--cutoff';
const ivChecks=target==='--probe-iv';
const instrumented = replacements || disconnects || cutoff || ivChecks || transport || jobs || gcmMatrix || rebuilt || comparison || extended || process.argv[3] === '--sframe-strict';
const mandatory = instrumented || process.argv[3] === '--sframe';
const observe = mandatory && !comparison && process.argv[4]==='--receipts';
if (process.argv.length > (observe ? 5 : mandatory ? 4 : 3) || (forwarding && mandatory)) throw Error('Unknown room mode');
if (!forwarding && !/^[a-f0-9-]{36}$/i.test(id??'')) throw Error('Supply a disposable simulator UUID');
const executable=resolve('Backend/private/bin/livekit-server');
const digest=createHash('sha256').update(readFileSync(executable)).digest('hex');
if (digest!=='ab94922d3e452d7fec79e44ebfa9d84d77e3fdcf1b4326d57e4b15eccca4f94c') throw Error('Check the local server pin');
const port=randomInt(30000,39000), udp=port+10000;
const apiKey=randomBytes(12).toString('hex'), apiSecret=randomBytes(32).toString('hex');
const socket=observe ? new SocketReceipts() : null;
const relay=observe ? new RelayReceipts(socket) : null;
const observed=resolve('build/Phase1B/mandatory/receipt-server');
if (observe) {
    const pins=[observed,'ProtectedMediaHarness/Mandatory/relay.py'].map(path=>
        createHash('sha256').update(readFileSync(path)).digest('hex'));
    if (pins[1]!=='bd43190c499dd2ef09389a01fd46b33af823d15865a01c42f22c456d856ebad1' ||
        pins[0]!=='6139f98f8566833dab72089968ffab865ccbb8803b29688b7d53d897bd155703') throw Error('Check the SFU observer pin');
    if (pins.join('\n')+'\n'!==readFileSync(observed+'.sha256','utf8')) throw Error('Rebuild the SFU observer');
}
const server=spawn(observe?observed:executable,['--config','/dev/stdin'],observe?
    {stdio:['pipe','ignore','ignore','pipe','pipe'],env:{...process.env,SC_LOOPBACK_RECEIPTS:'1'}} :
    {stdio:['pipe','ignore','ignore']});
if (observe) {
    server.stdio[3].on('data',bytes=>relay.ingest(bytes));
    server.stdio[4].on('data',bytes=>socket.ingest(bytes));
}
server.stdin.on('error',()=>{});
server.stdin.end([
    `port: ${port}`, 'bind_addresses: ["127.0.0.1"]', 'rtc:', '  tcp_port: 0',
    `  udp_port: ${udp}`,'  use_external_ip: false','  node_ip: 127.0.0.1',
    '  enable_loopback_candidate: true','  interfaces:', '    includes: ["lo0"]',
    'room:', '  auto_create: false','logging:','  level: error','keys:',`  ${apiKey}: ${apiSecret}`,''
].join('\n'));
const exited=new Promise(resolve=>server.once('close',resolve));
const children=new Set([server]);
function stop() { for (const child of children) child.kill(); }
process.once('SIGINT',stop);
process.once('SIGTERM',stop);

const media=createMedia({url:'ws://127.0.0.1:'+port,apiKey,apiSecret});
// During a deliberate leave and rejoin, do not reuse the two identities
// while the server still has a participant from the preceding connection.
async function membership(name,expected) {
    const {RoomServiceClient,ParticipantInfo_State}=createRequire(new URL('../Backend/package.json',import.meta.url))('livekit-server-sdk');
    const client=new RoomServiceClient('http://127.0.0.1:'+port,apiKey,apiSecret,{requestTimeout:5});
    for (let n=0;n<100;n++) {
        const roster=await client.listParticipants('securecom-'+name);
        if (roster.length===expected.length && expected.every(identity=>roster.some(p=>
            p.identity===identity && p.sid && p.state===ParticipantInfo_State.ACTIVE && !p.tracks.length)))
            return expected.map(identity=>roster.find(p=>p.identity===identity).sid);
        await sleep(25);
    }
    throw Error('binding');
}
async function mute(name,tracks) {
    const {RoomServiceClient}=createRequire(new URL('../Backend/package.json',import.meta.url))('livekit-server-sdk');
    const client=new RoomServiceClient('http://127.0.0.1:'+port,apiKey,apiSecret,{requestTimeout:5});
    await Promise.all(['A','B'].map(async (identity,i)=>{
        const result=await client.mutePublishedTrack('securecom-'+name,identity,tracks[i].sid,true);
        if (!result.muted || result.sid!==tracks[i].sid) throw Error('transport');
    }));
}
function runClient(input) {
    return new Promise((resolvePeer, reject)=>{
        const child = forwarding ? spawn(resolve('build/Phase1B/forward'), [], {timeout:30000})
            : spawn('xcrun',['simctl','spawn',id,resolve('build/Phase1B/room')],{timeout:30000});
        children.add(child);
        child.once('error', reject);
        let stdout='';
        child.stderr.resume();
        child.stdout.setEncoding('utf8');
        child.stdout.on('data',s=>{if(stdout.length<32768) stdout+=s;});
        child.stdin.on('error',()=>{});
        child.stdin.end(JSON.stringify(input));
        child.on('close',code=>{
            children.delete(child);
            if (forwarding) {
                const lines = stdout.split('\n').filter(s=>/^(DELIVERY slot=[01] frames=55 extra=\d+ excluded=\d+ firstUs=\d+ p50Us=\d+ p95Us=\d+ p99Us=\d+|FORWARD passed|STOP stage=[a-z]+|COUNT slot=[01] received=\d+)$/.test(s));
                for (const line of lines) console.log(input.profile, line);
                const complete = [0,1].every(slot=>lines.some(line=>line.startsWith('DELIVERY slot='+slot+' ')));
                resolvePeer(code === 0 && complete && lines.includes('FORWARD passed'));
                return;
            }
            const summary=stdout.split('\n').find(s=>/^(RESULT publishMs=\d+ localOKAtPublish=\d+ localOK=\d+ remoteOK=\d+ errors=\d+ buffers=\d+ signal=\d+ stopped=true|STOP stage=[a-z]+)$/.test(s));
            console.log(input.parked?'parked':'manual',input.slot,summary??'no callback result',code);
            const result = / localOK=[1-9]\d* remoteOK=[1-9]\d* errors=0 buffers=(\d+) signal=(\d+) stopped=true$/.exec(summary ?? '');
            // Liveness only. A handful of peaks during a two-second feed is insufficient.
            const buffers = Number(result?.[1]), active = Number(result?.[2]);
            resolvePeer(code === 0 && buffers >= 100 && active >= buffers / 2 && active <= buffers);
        });
    });
}
let stage='startup';
try {
    let passed=true;
    const scenarios = mandatory ? ['duplex','negative','sender','receiver','expiry','disconnect'] :
        forwarding ? ['clear','liveKit','sframe'] : ['parked','manual'];
    if (instrumented) scenarios.push('loss');
    const faults=['changed','shortened','duplicate','blank','revoke','signal','probeLoss'];
    const withdrawals=['earlyNone','beforeArm','beforeFreeze','beforeActive','beforeCommit',
        'identity','sid','source','none','muted','extra','manager','permission'];
    if (extended) scenarios.splice(0,scenarios.length,...(barriers ? withdrawals : faults));
    if (rebuilt) scenarios.push('signal','probeLoss','markers','impaired');
    const held=Array.from({length:12},(_,i)=>'hold'+(i+1)).flatMap(s=>[s+'A',s+'B']);
    if (jobs) scenarios.splice(0,scenarios.length,...held);
    if (gcmMatrix) scenarios.push(...faults,...withdrawals,...held);
    if (transport) scenarios.splice(0,scenarios.length,...(process.argv[3]==='--transport'?network:[process.argv[3].slice(2)]));
    if (replacements) scenarios.splice(0,scenarios.length,'duplex');
    if (disconnects) scenarios.splice(0,scenarios.length,...Array(4).fill('disconnect'));
    if (cutoff) scenarios.splice(0,scenarios.length,...Array(6).fill('negative'));
    if (ivChecks) scenarios.splice(0,scenarios.length,'ivMissing','ivSource','ivCounter','ivMissingErased','ivSourceErased','ivCounterErased','probeLoss');
    if (comparison) scenarios.splice(0,scenarios.length,'markers','impaired');
    if (process.argv[3]==='--impaired') scenarios.splice(0,scenarios.length,'impaired');
    for (const scenario of scenarios) {
      for (const profile of replacements ? ['room','strict','gcm','rebuilt'] : cutoff || disconnects ? ['strict','gcm','rebuilt'] : transport ? ['strict','gcm'] : comparison ? ['clear','gcm','strict'] : [(gcmMatrix||ivChecks)?'gcm':rebuilt?'rebuilt':instrumented?'strict':'room']) {
        const name=randomUUID();
        let ready=false;
        for(let i=0;i<50 && server.exitCode===null;i++) {
            try {await media.open(name);ready=true;break;} catch {await sleep(100);}
        }
        if(!ready) throw Error();
        stage='publish';
        if (mandatory) {
            try {
                const {experiment} = await import('../ProtectedMediaHarness/Mandatory/verify-room.mjs');
                const mirrored=['negative','sender','receiver','changed','shortened'].includes(scenario);
                for (const fault of mirrored?[0,1]:[0])
                    await experiment({id,children,port,media,mute,membership,name,instrumented:profile!=='room',scenario,profile,relay,fault});
            } finally {
                const ended=await media.end(name,['A','B']);
                if (!['confirmed','absent'].includes(ended.room)) throw Error();
            }
            continue;
        }
        const slots = ['A','B'];
        const tokens = await Promise.all(slots.map(async slot=>(await media.issue(name,slot)).token));
        const samples = slots.map(slot=>syntheticAudio(slot).toString('base64'));
        if (forwarding) {
            if (!await runClient({port,tokens,samples,profile:scenario})) passed=false;
        } else {
            const keyA=randomBytes(32).toString('base64'), keyB=randomBytes(32).toString('base64');
            const result=await Promise.all(slots.map((slot,i)=>runClient({
                port,token:tokens[i],slot,keyA,keyB,parked:scenario==='parked',samples:samples[i]
            })));
            if (!result.every(Boolean)) passed=false;
        }
        stage='cleanup';
        const ended=await media.end(name,['A','B']);
        if (!['confirmed','absent'].includes(ended.room)) throw Error();
      }
    }
    if (!passed) process.exitCode=1;
} catch {
    console.error('Disposable SFU check failed at '+stage);
    process.exitCode=1;
} finally {
    stop();
    const kill=setTimeout(()=>server.kill('SIGKILL'),4000);
    await exited;
    clearTimeout(kill);
    relay?.finish();
}
