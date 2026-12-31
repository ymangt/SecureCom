// Deliberately clear Opus belongs only in the separate synthetic host
// control. The protected clients have no way to select this mode.
import {spawn} from 'node:child_process';
import {createHash,randomBytes,randomInt,randomUUID} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';
import {setTimeout as sleep} from 'node:timers/promises';
import {createMedia} from '../Backend/media.mjs';
import {auditPackage} from '../ProtectedMediaHarness/Integrated/ledger.mjs';
import {syntheticAudio} from './synthetic-audio.mjs';

function check(ok,reason) { if(!ok) throw Error(reason); }
const root=process.argv[2];
check(root?.startsWith('/') && process.argv.length===3,'private build directory required');
const serverPath=resolve(root,'receipts/receipt-server');
const clientPath=resolve('build/Phase1B/forward');
const hash=path=>createHash('sha256').update(readFileSync(path)).digest('hex');
check(hash(serverPath)==='d5b35e7e30aae9bf7630928db1988c9a0d72356ab11141ce2e4cd7c6b212973d','observer pin');
console.log('Host control binary SHA-256',hash(clientPath));

async function trial(profile) {
    const port=randomInt(50000,55000),name=randomUUID();
    const apiKey=randomBytes(12).toString('hex'), apiSecret=randomBytes(32).toString('hex');
    const media=createMedia({url:'ws://127.0.0.1:'+port,apiKey,apiSecret});
    const slots=['A','B'],records=[],packets=[];
    const server=spawn(serverPath,['--config','/dev/stdin'],{timeout:40000,
        stdio:['pipe','ignore','ignore','pipe','pipe'],env:{...process.env,SC_LOOPBACK_RECEIPTS:'1'}});
    const ended=new Promise(done=>server.once('close',done));
    server.stdio[3].on('data',b=>records.push(b));
    server.stdio[4].on('data',b=>packets.push(b));
    server.stdin.on('error',()=>{});
    server.stdin.end([
        'port: '+port,'bind_addresses: ["127.0.0.1"]','rtc:','  tcp_port: 0','  udp_port: '+(port+5000),
        '  use_external_ip: false','  node_ip: 127.0.0.1','  enable_loopback_candidate: true',
        '  interfaces:','    includes: ["lo0"]','room:','  auto_create: false','logging:','  level: error',
        'keys:','  '+apiKey+': '+apiSecret,''
    ].join('\n'));
    try {
        let ready=false;
        for(let i=0;i<50 && server.exitCode===null;i++) {
            try {await media.open(name);ready=true;break;} catch {await sleep(100);}
        }
        check(ready,'control room');
        const tokens=await Promise.all(slots.map(async slot=>(await media.issue(name,slot)).token));
        const samples=slots.map(slot=>syntheticAudio(slot).toString('base64'));
        const client=spawn(clientPath,[],{timeout:30000,stdio:['pipe','pipe','ignore']});
        const completed=new Promise(done=>client.once('close',done));
        let summary='';
        client.stdout.on('data',chunk=>{ if(summary.length<4096) summary+=chunk; });
        client.stdin.on('error',()=>{});
        client.stdin.end(JSON.stringify({port,tokens,samples,profile}));
        check(await completed===0 && summary.includes('FORWARD passed') &&
            slots.every((_,i)=>summary.includes('DELIVERY slot='+i+' frames=55 ')),'host forwarding control');
        const cleanup=await media.end(name,slots);
        check(['confirmed','absent'].includes(cleanup.room),'control shutdown');
    } finally {
        server.kill();
        const kill=setTimeout(()=>server.kill('SIGKILL'),4000);
        await ended;
        clearTimeout(kill);
    }
    const data=Buffer.concat(records),headers=Buffer.concat(packets);
    check(data.length%39===0 && headers.length>0 && headers.length%12===0,'record boundaries');
    const streams=new Map(),shape=new Map(),inputs=new Map();
    const add=(map,id)=>map.set(id,(map.get(id)??0)+1);
    for(let i=0;i<data.length;i+=39) {
        const kind=data[i],a=data.readUInt32BE(i+1),b=data.readUInt16BE(i+5);
        const id=data.toString('hex',i+7,i+39);
        if(kind===7) add(inputs,id);
        if(kind<9) continue;
        if(profile==='clear') check(kind===11 && a===1 && b===160,'undetected clear control');
        else check((kind===9 || kind===10) && a>=1 && a<=55 && b===(a<=8?177:178),'canonical control');
        add(streams,kind);
        add(shape,id);
    }
    check([...inputs.values()].reduce((s,n)=>s+n,0)===110 &&
        inputs.size===shape.size && [...inputs].every(([id,n])=>shape.get(id)===n),'classification coverage');
    if(profile==='clear') {
        let refused=false;
        try { auditPackage(data,headers,[]); }
        catch(e) { refused=e.receiptStage==='clear-or-unsupported'; }
        check(refused && streams.get(11)===110,'clear acceptance');
        console.log('Detected all 110 clear host Opus frames and rejected the run.');
    } else {
        check(streams.get(9)===55 && streams.get(10)===55,'direction coverage');
        console.log('Matched 55 canonical host SFrames per direction. Header shape only.');
    }
}
await trial('clear');
await trial('sframe');
