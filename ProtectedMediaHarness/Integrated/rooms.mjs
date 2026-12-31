// Loopback only. The parent sees fixture approvals, opaque TLS chunks and
// synthetic acceptance evidence. It cannot install, confirm or export keys.
import {createServer,createConnection} from 'node:net';
import {once} from 'node:events';
import {createRequire} from 'node:module';
import {spawn} from 'node:child_process';
import {createHash, randomBytes, randomInt, randomUUID} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';
import {createInterface} from 'node:readline';
import {setTimeout as sleep} from 'node:timers/promises';
import {createMedia} from '../../Backend/media.mjs';
import {ApprovalWindow} from '../../scripts/peer-tls-service.mjs';
import {records} from '../../scripts/peer-tls-interop.mjs';
import {suite} from '../../scripts/peer-tls-profile.mjs';
import {syntheticAudio} from '../../scripts/synthetic-audio.mjs';
import {audit,auditPackage,delivery,PackageCheckpoint,requireComplete,requireStopped} from './ledger.mjs';
import {decodeMarkers} from '../Mandatory/markers.mjs';

const [work,id,...requested]=process.argv.slice(2);
function check(value,reason) { if(!value) throw Error(reason); }
check(suite==='0002' && /^[a-f0-9-]{36}$/i.test(id) && work && requested.length,'arguments');
const observed=process.env.SC_AUDIT==='1';
const packaged=process.env.SC_PACKAGE==='1';
const external=process.env.SC_EXTERNAL==='1';
check(!external || (packaged && !observed),'external scope');
const receipts=observed||external;
const stopChecks=process.env.SC_STOP_CHECKS==='1';
check(!stopChecks || receipts,'stop observer required');
const abrupt=process.env.SC_ABRUPT==='1';
const probes=process.env.SC_SDK_PROBES==='1';
const restartClock=process.env.SC_RESTART_CLOCK==='1';
check(!restartClock || (probes && !receipts && !packaged && requested.length===1 && requested[0]==='recover'),'restart scope');
// Only a synthetic feed requests scheduling. Keep the restart-only server
// policy and elapsed-time report separate from the ordinary observer.
const scheduleFeed=restartClock || observed;
const sdkEvents=('quick-reconnect full-reconnect republish none-track gcm-track participant new-track new-owner '+
    'second-track wrong-source lost-track token-change token-grant-change token-kind-change token-room-change '+
    'token-identity-change token-join-change token-extra-attribute token-issuer-change token-source-change '+
    'token-missing-expiry token-rollback token-shortened token-invalid-time token-extra-claim token-malformed '+
    'permission-denial wrong-removal room-moved').split(' ');
const sdkRefresh='token-refresh token-refresh-repeated'.split(' ');
const sdkRefreshCases=[...sdkRefresh,...sdkRefresh.map(m=>'paused-'+m)];
const sdkCases=[...sdkEvents,...sdkEvents.map(m=>'paused-'+m),...sdkRefreshCases];
check(!probes || (!packaged && !receipts),'sdk test scope');
check(!packaged || !observed,'product scope');
const barriers='confirming accepting accepted matching tracking binding arming probes ready activating receipt pausing parking replacing replaced available'.split(' ');
const disturbances=['withhold','tamper','delay'].flatMap(action=>barriers.map(stage=>action+'-'+stage));
const standard=[
    'smoke','recover','defer','fragment','alert','truncated','altered','denied','expired','stale',
    'no-foreground','no-intent','no-presence',
    'stale-activate','denied-activate','expired-activate','wrong-activate','late-denied-activate',
    'expired-release','late-denied-release','expired-renew','wrong-order','stale-release','denied-release','wrong-session','delayed-release','expiry','renew',
    'stale-renew','deny-renew','long-renew','eof','revoke','repeated-token','close','out-of-order',
    'missing-receipt','hold-receipt','wrong-recovery','cancel','busy-close','overlap','redirect',
    'wrong-identity','cut','mute','delete','takeover','replacement','stall','duplicate-receipt','pause-close','paused-replacement'
];
const allowed=probes ? [...sdkCases,'token-before-watch','token-refresh-expiry','close','recover','tamper-available','shorter-preflight'] :
    receipts ? ['smoke','recover','fragment','defer','renew',...observed?['markers']:[]] :
    [...standard,...disturbances,...packaged?[]:['markers','pause','drop','interrupt','block',
        'block-main-lease','block-main-progress']];
if(stopChecks) {
    check(!requested.includes('all'),'name each matched stop');
    allowed.push('delay-parking','delay-accepting','delay-binding','delay-probes',
        'delay-receipt','hold-receipt','delay-ready','delay-confirming','delay-matching',
        'delay-tracking','delay-activating','delay-pausing','delay-available');
}
const modes=requested.length===1 && requested[0]==='all' ? allowed : requested;
check(modes.every(m=>allowed.includes(m)),'unsupported trial');
const initiator=Number(process.env.SC_INITIATOR??1),first=Number(process.env.SC_FIRST??2);
check([1,2].includes(initiator) && [1,2].includes(first),'roles');
const binary=resolve(work,probes?'sdk-probe-client':packaged?'shipment/consumer-iphonesimulator':observed?'observed-client':'protected-client');
check(readFileSync(binary).includes('sc_fixture_observe')===observed,'client type');
check(readFileSync(binary).includes('fixtureSDKEvent')===probes,'SDK probe type');
const serverPath=resolve('Backend/private/bin/livekit-server');
check(createHash('sha256').update(readFileSync(serverPath)).digest('hex')===
    'ab94922d3e452d7fec79e44ebfa9d84d77e3fdcf1b4326d57e4b15eccca4f94c','server pin');
const port=randomInt(30000,39000), url='ws://127.0.0.1:'+port;
const approvalPort=randomInt(20000,29000);
const apiKey=randomBytes(12).toString('hex'), apiSecret=randomBytes(32).toString('hex');
const testServer=external?resolve(work,'receipts/receipt-server'):resolve('build/Phase1B/mandatory/receipt-server');
const recordsSFU=[],headers=[];
if(receipts) {
    const hash=path=>createHash('sha256').update(readFileSync(path)).digest('hex');
    const expected=external?'d5b35e7e30aae9bf7630928db1988c9a0d72356ab11141ce2e4cd7c6b212973d':
        '6139f98f8566833dab72089968ffab865ccbb8803b29688b7d53d897bd155703';
    check(hash(testServer)===expected && (!external ||
        hash('ProtectedMediaHarness/Integrated/relay.py')==='247630c7d7f2cac5a31e87b2f7b7ba40829c7c858e8208ea53bfd488a120d072') &&
        hash('ProtectedMediaHarness/Mandatory/relay.py')==='bd43190c499dd2ef09389a01fd46b33af823d15865a01c42f22c456d856ebad1','receipts');
}
// Only the restart fixture treats the loopback forwarder as an application.
// taskpolicy executes the same pinned server with the same stdin and PID.
const forwarder=receipts?testServer:serverPath;
const server=spawn(restartClock?'/usr/sbin/taskpolicy':forwarder,
    [...(restartClock?['-a',forwarder]:[]),'--config','/dev/stdin'],receipts?
    {stdio:['pipe','ignore','ignore','pipe','pipe'],env:{...process.env,SC_LOOPBACK_RECEIPTS:'1'}}:
    {stdio:['pipe','ignore','ignore']});
if(receipts) {
    server.stdio[3].on('data',data=>recordsSFU.push(data));
    server.stdio[4].on('data',data=>headers.push(data));
}
const exited=new Promise(done=>server.once('close',done));
server.stdin.on('error',()=>{});
server.stdin.end([
    'port: '+port,'bind_addresses: ["127.0.0.1"]','rtc:','  tcp_port: 0','  udp_port: '+(port+10000),
    '  use_external_ip: false','  node_ip: 127.0.0.1','  enable_loopback_candidate: true',
    '  interfaces:','    includes: ["lo0"]','room:','  auto_create: false','logging:','  level: error',
    'keys:','  '+apiKey+': '+apiSecret,''
].join('\n'));
const media=createMedia({url,apiKey,apiSecret});
const identities=[1,2].map(i=>'00000000-0000-4000-8000-00000000000'+i);
const children=new Set([server]);
const end=()=>{for (const child of children) child.kill();};
process.once('SIGINT',end);
process.once('SIGTERM',end);

// All destinations are synthetic and local. No user credentials, traffic
// interception or real service are involved in these failure scenarios.
async function signaling(mode) {
    if(!['cut','cancel','overlap','busy-close','redirect'].includes(mode)) {
        return {port,close(){}};
    }
    const held=new Set();
    let count=0, redirected=0;
    const pending=Promise.withResolvers();
    const sink=createServer(s=>{redirected++;s.destroy();});
    sink.listen(0,'127.0.0.1');
    await once(sink,'listening');
    const relay=createServer(client=>{
        count++;
        held.add(client);
        client.on('error',()=>client.destroy());
        client.on('close',()=>held.delete(client));
        if(mode==='cut') {
            const upstream=createConnection({host:'127.0.0.1',port});
            upstream.on('error',()=>upstream.destroy());
            client.on('close',()=>upstream.destroy());
            upstream.on('close',()=>client.destroy());
            client.pipe(upstream).pipe(client);
        } else if(mode==='redirect') {
            client.once('data',()=>client.end('HTTP/1.1 307 Temporary Redirect\r\nLocation: ws://127.0.0.1:'+
                sink.address().port+'/rtc\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'));
        } else {
            client.once('data',()=>pending.resolve(true));
            client.resume();
            client.setTimeout(3500,()=>client.destroy());
        }
    });
    relay.listen(0,'127.0.0.1');
    await once(relay,'listening');
    function cut(){for(const s of held)s.destroy();}
    async function waitForRequest(){
        const arrived=await Promise.race([pending.promise,sleep(5000,false,{ref:false})]);
        check(arrived && count===1 && held.size===1,'no pending connection');
    }
    return {port:relay.address().port,waitForRequest,stats:()=>[count,redirected],cut,close(){cut();relay.close();sink.close();}};
}

function endpoint(slot,initiator,target) {
    const program=slot===3?resolve(work,'protected-client'):binary;
    check([target,approvalPort].every(n=>Number.isInteger(n) && n>=1024 && n<=65535),'fixture ports');
    const proc=spawn('xcrun',['simctl','spawn',id,program,String(slot),String(initiator),String(target),String(approvalPort)],{
        timeout:48000,env:{...process.env,SIMCTL_CHILD_SC_STOP_TIMING:observed?'1':'0'}
    });
    children.add(proc);
    proc.stdin.on('error',()=>{});
    proc.stderr.resume();
    const done=new Promise(finish=>proc.once('close',code=>{children.delete(proc);finish(code);}));
    const lines=createInterface({input:proc.stdout})[Symbol.asyncIterator]();
    let last;
    async function read() {
        const {done:closed,value}=await lines.next();
        if(closed) {
            // Record only process disposition. stderr and reply bodies can contain secrets.
            const status=await Promise.race([done,sleep(250,'pending',{ref:false})]);
            console.error('endpoint ended',slot,status,proc.signalCode??'');
            throw Error('endpoint EOF');
        }
        check(value.length<=24000,'oversized response');
        return value;
    }
    const write=data=>proc.stdin.write((Buffer.isBuffer(data)?data.toString('base64'):data)+'\n');
    async function bytes(n) {
        const text=await read(),raw=Buffer.from(text,'base64');
        check(raw.length===n && raw.toString('base64')===text,'fixture bytes');
        return raw;
    }
    async function command(cmd,data={},signal) {
        write(JSON.stringify({cmd,...data}));
        if(signal) {
            await signal.waitForRequest();
            write('request-observed');
        }
        let result=JSON.parse(await read());
        const measurements={};
        if(cmd==='feed') for (const side of ['input','samples']) {
            check(result.phase===side && result.early===0 && result.frames<=480*1500 && result.width===480 &&
                result.blocks===result.times?.length && result.frames===result.blocks*480,'manual rendering');
            if(scheduleFeed) {
                check(result.restartClock===true && result.times.every((t,i)=>
                    Number.isSafeInteger(t) && t>0 && (!i || t>result.times[i-1])),'feed clock');
            }
            const pcm=Buffer.alloc(result.frames*4);
            for (let i=0;i<pcm.length;i+=8192) (await bytes(Math.min(8192,pcm.length-i))).copy(pcm,i);
            const blocks=Math.floor(result.frames/480);
            const mixed=Buffer.alloc(pcm.length/2);
            let peak=0;
            for(let i=0;i<result.frames;i++) peak=Math.max(peak,Math.abs(pcm.readFloatLE(i*4)));
            check(peak>0 && Number.isFinite(peak),'empty playout');
            for(let i=0;i<result.frames;i++) {
                const value=pcm.readFloatLE(i*4)*(peak<=1.5?32768:1);
                mixed.writeInt16LE(Math.max(-32768,Math.min(32767,Math.round(value))),i*2);
            }
            const origin=data.reverse?slot-1:2-slot;
            const summary=decodeMarkers(mixed,result.times,side==='input'?1-origin:origin);
            const gap=Math.max(...result.times.slice(1).map((t,i)=>t-result.times[i]));
            console.log(side==='input'?'source':'markers',slot,summary.count,summary.wrong,summary.stray,
                summary.duration,summary.min);
            console.log('callbackGapUs',slot,side,gap,blocks);
            measurements[side]=summary;
            result=JSON.parse(await read());
        }
        if(cmd==='feed') result.measurements=measurements;
        if(observed && result.phase==='closed') {
            const n=result.evidence;
            check(Number.isSafeInteger(n) && n>0 && n<=42*24000,'missing ledger');
            result.records=Buffer.alloc(n);
            for(let i=0;i<n;i+=8192) (await bytes(Math.min(8192,n-i))).copy(result.records,i);
        }
        check(typeof result.phase==='string' && /^[a-zA-Z-]+$/.test(result.phase),'state');
        last=result;
        return result;
    }
    return {proc,done,read,write,bytes,command,get last() { return last; }};
}

// Categories only. A reading without a release ticket is unobserved.
const fence=v=>['unobserved','closed',null,'capture',null,'render',null,'both'][v] ?? 'invalid';

// A failed SDK run always names where each phone refused, whichever command it
// was answering, along with the permissions around any early sound.
function explain(slot,result) {
    if(result?.phase.startsWith('refused-')) {
        const stages=['connection','publication','peerTrack','subscription','senderSource',
            'initialTransport','attachment','attachmentMatch','arm','probe','activation','release'];
        console.log('startup checkpoint',slot,stages.includes(result.checkpoint)?result.checkpoint:'other');
    }
    if(['invalid-earlyCapture','invalid-earlyRender'].includes(result?.phase)) {
        const readings=Array.isArray(result.permissions) && result.permissions.length===3?result.permissions:[0,0,0];
        console.log('startup fence',slot,result.phase,...readings.map(fence));
    }
}

async function trial(mode,initiator,first) {
    const call=randomUUID();
    let open=false;
    for(let i=0;i<60 && server.exitCode===null;i++) {
        try { await media.open(call); open=true; break; } catch { await sleep(100); }
    }
    check(open,'room creation');
    const signal=await signaling(mode);
    const peers=[endpoint(1,initiator,signal.port),endpoint(2,initiator,signal.port)];
    const lead=initiator-1, other=1-lead;
    async function refuse(i,cmd,fields,causes) {
        const r=await peers[i].command(cmd,fields);
        if(process.env.SC_TRACE) console.log('verdict',i+1,r.phase,!!r.capture,!!r.render);
        check(r.phase.startsWith('refused-') && !r.wire.length && causes.includes(r.phase.slice(8)),
            'unexpected refusal');
        check(await peers[i].done===0,'unclean refusal');
        console.log('refusal',mode,i+1,r.phase);
    }
    async function quiet(indices=[0,1]) {
        await Promise.all(indices.map(async i=>{
            const r=await peers[i].command('quiet');
            check(r.phase==='quiet','unconfirmed stop');
        }));
    }
    async function exitPeer(i) {
        const r=await peers[i].command('close');
        check(r.phase==='closed' && await peers[i].done===0,'unclean stop');
    }
    let now=1799999995000,since;
    const clock=()=>now+(since===undefined?0:Math.floor(performance.now()-since));
    const window=new ApprovalWindow(call,clock);
    const state=['initial','initial'], cursors=[0,0],seq=[0,0],output=[];
    const counters=result=>['sealed','sent','received','probes','inserted','ignored'].map(k=>result[k]);
    const retired=[], checkpoints=[];
    const injected=disturbances.includes(mode)||mode==='duplicate-receipt';
    const [action,target]=injected ? mode.split('-') : [];
    const recoveryFault=['pausing','parking','replacing','replaced','available'].includes(target);
    const expectedStop=Symbol('rejected');
    let intercepted=false;
    let step='credentials';
    try {
        await records(peers,call,initiator,first,window,(t,start)=>{now=t;if(start)since=performance.now();},signal.port,approvalPort);
        const lanes=[window.lane(1),window.lane(2)];
        async function send(i,cmd,fields) {
            const result=await peers[i].command(cmd,fields);
            const old=state[i];
            state[i]=result.phase;
            output[i]=result;
            if(old!==result.phase && process.env.SC_TRACE) console.log('phase',i+1,cmd,result.phase);
            if(probes && result.phase.startsWith('refused')) console.log('retirement cause',result.blocks);
            if(probes && cmd==='release' && result.phase==='released') for(const sound of result.permitted) {
                const readings=sound.permissions.map(fence);
                // Only capture depends on the previous callback.
                const needed=readings.slice(sound.side==='capture'?0:1);
                check(['capture','render'].includes(sound.side) && sound.count>0 && readings.length===3 &&
                    !readings.includes('invalid') && needed.every(v=>v===sound.side || v==='both'),'early input');
                console.log('permittedSound',result.generation,i+1,sound.side,sound.count,...readings);
            }
            check(!result.phase.startsWith('refused') && !result.phase.startsWith('invalid'),'refusal');
            if(cmd==='activate') check(result.sealed>=2 && result.sealed===result.submitted &&
                result.sealed===result.sent,'unsettled probe');
            check(result.phase==='released' || (!result.capture && !result.render),'early input');
            for(const data of result.wire) {
                const packet={protocol:'sc3',suite,callID:call,seq:++seq[i],data};
                lanes[i].push(packet);
                check(lanes[i].push(packet)===seq[i],'retry changed');
            }
        }
        const both=(cmd,fields=()=>({}))=>Promise.all([0,1].map(i=>send(i,cmd,fields(i))));
        async function pump() {
            for(let round=0;round<100;round++) {
                if(cursors.every((v,i)=>v===seq[i])) return;
                const pending=[0,1].filter(i=>cursors[i]<seq[i]);
                // Hold the entire outgoing TLS flight before either side's next
                // read. A flight can contain several controls. Stages here are
                // the *sender's* state at its actual return to the caller.
                if(injected && !intercepted) {
                    const i=pending.find(i=>state[i]===target || (target==='ready' && state[i]==='refreshing'));
                    if(i!==undefined) {
                        const j=1-i;
                        step='barrier '+target;
                        intercepted=true;
                        const packet=await lanes[i].pull(call,cursors[i]);
                        check(packet.seq===cursors[i]+1,'relay ordering');
                        await sleep(125);
                        await both('poll');
                        check(output.every(o=>!o.capture && !o.render && (recoveryFault || !o.inserted)),
                              'premature active');
                        if(action==='withhold') {
                            await refuse(j,'early-release',{},['stage']);
                        } else if(action==='tamper') {
                            const bytes=Buffer.from(packet.data,'base64');
                            bytes[bytes.length-1]^=1;
                            await refuse(j,'wire',{data:bytes.toString('base64')},['channel']);
                        } else if(action==='duplicate') {
                            await send(j,'wire',{data:packet.data});
                            check(state[j]==='confirmed','receipt not delivered');
                            await refuse(j,'wire',{data:packet.data},['channel']);
                        }
                        console.log('barrier',mode,i+1);
                        if(action!=='delay') {
                            await exitPeer(i);
                            throw expectedStop;
                        }
                    }
                }
                await Promise.all(pending.map(async i=>{
                    const a=await lanes[i].pull(call,cursors[i]);
                    const b=await lanes[i].pull(call,cursors[i]);
                    check(a.seq===cursors[i]+1 && a.data===b.data,'relay ordering');
                    if(mode==='fragment' && !['closed','released'].includes(state[i])) {
                        const bytes=Buffer.from(a.data,'base64');
                        for (const chunk of [bytes.subarray(0,1),bytes.subarray(1,5),bytes.subarray(5)]) {
                            if(chunk.length) await send(1-i,'wire',{data:chunk.toString('base64')});
                        }
                    } else await send(1-i,'wire',{data:a.data});
                    cursors[i]++;
                }));
            }
            throw Error('unbounded relay');
        }
        async function waitFor(phase) {
            for(let i=0;i<300;i++) {
                await pump();
                if(state.every(s=>s===phase)) return;
                await sleep(15);
                await both('poll');
            }
            throw Error('barrier timeout');
        }
        async function closeOverTLS() {
            step='authenticated shutdown';
            await send(lead,'finish');
            const outbound=output[lead];
            check(outbound.end==='local' && outbound.phase==='closed' &&
                outbound.wire.length===1 && !outbound.capture && !outbound.render,'local close');
            const record=await lanes[lead].pull(call,cursors[lead]);
            check(record.seq===seq[lead] && record.data===outbound.wire[0],'terminal lane');
            const bytes=Buffer.from(record.data,'base64');
            if(mode==='truncated') {
                await send(other,'wire',{data:bytes.subarray(0,-1).toString('base64')});
                await refuse(other,'eof',{},['channel']);
            } else if(mode==='altered') {
                bytes[bytes.length-1]^=1;
                await refuse(other,'wire',{data:bytes.toString('base64')},['channel']);
            } else {
                await send(other,'wire',{data:bytes.subarray(0,4).toString('base64')});
                await send(other,'wire',{data:bytes.subarray(4).toString('base64')});
                check(state[other]==='closed' && output[other].wire.length===1 &&
                    output[other].end===(outbound.generation?'peerControlAndAlert':'peerAlert'),'peer close');
            }
            check((await Promise.all(peers.map(p=>p.done))).every(n=>n===0),'close exit');
            console.log('termination',mode,output[other].end??'refused');
        }
        step='mutual TLS';
        await both('start');
        await waitFor('accepted');
        if(['alert','truncated','altered'].includes(mode)) return await closeOverTLS();
        const credentials=()=>Promise.all(identities.map(identity=>media.issue(call,identity)));
        step='admission';
        const tokens=await credentials();
        if(probes && mode==='token-before-watch') {
            step='pre-subscription notification';
            await both('grant',i=>({token:tokens[i].token}));
            const start=await lanes[lead].pull(call,cursors[lead]);
            await send(other,'wire',{data:start.data});
            check(state[other]==='tracking' && !output[other].sent,'unexpected publication stage');
            const r=await peers[other].command('sdk-before-watch');
            check(r.phase==='retired','unconfirmed stop');
            await refuse(other,'poll',{},['room']);
            await exitPeer(lead);
            console.log('sdk-event',mode,other+1);
            return;
        }
        if(['cancel','busy-close','overlap','redirect','wrong-identity'].includes(mode)) {
            if(mode==='wrong-identity') tokens[other]=await media.issue(call,randomUUID());
            await both('grant',i=>({token:tokens[i].token}));
            const start=await lanes[lead].pull(call,cursors[lead]);
            step='connecting';
            if(['redirect','wrong-identity'].includes(mode)) {
                const r=await peers[other].command('wire',{data:start.data});
                check(r.phase.startsWith('refused-') && await peers[other].done===0,'unexpected refusal');
                if(mode==='redirect') {
                    const [attempts,redirects]=signal.stats();
                    check(attempts===1 && !redirects,'redirect followed');
                }
                console.log('refusal',mode,r.phase);
            } else {
                const race=mode==='busy-close'?'close':mode;
                const r=await peers[other].command('wire',{data:start.data,race},signal);
                check(r.phase==='interrupted' && await peers[other].done===0 && signal.stats()[0]===1,
                      'no pending connection');
                console.log('interrupted',race,r.blocks,'ms');
                check(r.blocks<1500,'slow cancellation');
            }
            return await exitPeer(lead);
        }
        if(['denied','expired','stale','wrong-order','no-foreground','no-intent','no-presence'].includes(mode)) {
            const fields={token:tokens[lead].token};
            if(mode==='denied') fields.deny=true;
            if(mode.startsWith('no-')) fields[mode.slice(3)]=false;
            if(mode==='expired') fields.lifetime=0;
            if(mode==='stale') fields.stale=true;
            await refuse(lead,mode==='wrong-order'?'activate':'grant',fields,
                         [mode==='wrong-order'?'stage':'grant']);
            return await exitPeer(other);
        }
        if(mode==='defer') {
            await send(lead,'grant',{token:tokens[lead].token});
            await pump();
            check(state[other]==='accepted' && !output[other].sealed,'start before grant');
            await sleep(150);
            await send(other,'grant',{token:tokens[other].token});
        } else await both('grant',i=>({token:tokens[i].token}));
        let activated=0;
        async function activate() {
            step='protected silence';
            await waitFor('refreshing');
            activated++;
            check(output.length===2 && output.every(o=>o.generation===activated &&
                Number.isSafeInteger(o.probes) && o.probes>=2 && o.sent>=2 && !o.inserted),'invalid probes');
            step='activation';
            if(mode.endsWith('-activate')) {
                const fields={stale:mode==='stale-activate',deny:mode.endsWith('denied-activate')};
                if(mode==='expired-activate') fields.lifetime=-1;
                if(mode==='wrong-activate') fields.session=randomUUID();
                if(mode==='late-denied-activate') await sleep(1110);
                await refuse(lead,'activate',fields,['grant']);
                await exitPeer(other);
                return false;
            }
            if(mode==='defer') {
                await send(lead,'activate');
                await pump();
                check(state[other]==='refreshing' && !output[other].inserted,'premature active');
                await sleep(110);
                await send(other,'activate');
            } else await both('activate');
            if(mode==='missing-receipt'||mode==='hold-receipt') {
                // Deliver each ACTIVE but withhold both of the receipts it triggers.
                const active=await Promise.all(lanes.map((lane,i)=>lane.pull(call,cursors[i])));
                await Promise.all(active.map(async (packet,i)=>{
                    check(packet.seq===++cursors[i],'relay ordering');
                    await send(1-i,'wire',{data:packet.data});
                }));
                await sleep(135);
                await both('poll');
                check(output.every(o=>o.phase==='receipt' && !o.capture && !o.render && !o.inserted),
                    'premature active');
                if(mode==='missing-receipt') {
                    await refuse(lead,'early-release',{},['stage']);
                    await exitPeer(other);
                    return false;
                }
            }
            await waitFor('confirmed');
            check(output.every(o=>!o.capture && !o.render && !o.inserted),'early playout');
            if(['stale-release','denied-release','expired-release','late-denied-release','wrong-session','delayed-release'].includes(mode)) {
                const fields={stale:mode==='stale-release',deny:mode.endsWith('denied-release')};
                if(mode==='expired-release') fields.lifetime=-1;
                if(mode==='wrong-session') fields.session=randomUUID();
                if(mode==='delayed-release'||mode==='late-denied-release') await sleep(1110);
                await refuse(lead,'release',fields,[mode==='delayed-release'?'progress':'grant']);
                await exitPeer(other);
                return false;
            }
            await sleep(240);
            await both('release',()=>['expiry','renew','block-main-lease'].includes(mode)?{lifetime:1050}:{});
            check(output.every(o=>o.phase==='released' && o.capture),'not released');
            await sleep(320);
            await both('poll');
            check(output.every(o=>o.inserted>0 && o.render),'no decoder progress');
            return true;
        }
        if(!await activate()) return;
        const markers=[];
        async function play(reverse) {
            await both('feed',i=>({blocks:362,reverse,restartClock:scheduleFeed || undefined,
                data:syntheticAudio(Boolean(i)!==reverse?'B':'A').toString('base64')}));
            // Keep both clients running to collect the full independent ledger
            // even on a failed marker sequence. The verdict is mandatory below.
            for(const [i,client] of output.entries()) {
                const a=client.measurements.input,b=output[1-i].measurements.samples;
                const first=b.first-a.first,last=b.last-a.last;
                if(restartClock) console.log('markerSpanUs',client.generation,i+1,a.last-a.first,b.last-b.first);
                console.log('markerLatencyUs',client.generation,i+1,first,last);
                markers.push(a.ok && b.ok && first>=0 && last>=0 && first<=250000 && last<=250000);
            }
        }
        if(mode==='pause-close') {
            step='coalesced shutdown';
            await send(lead,'pause');
            const pause=output[lead];
            check(pause.phase==='pausing' && pause.wire.length===1,'local close');
            await send(lead,'poll');
            check(!output[lead].wire.length,'duplicate pause');
            check(server.kill('SIGSTOP'),'stall');
            try {
                await send(lead,'finish');
                const close=output[lead];
                check(close.phase==='closed' && close.wire.length===1,'local close');
                const flight=Buffer.concat([pause,close].map(o=>Buffer.from(o.wire[0],'base64')));
                await send(other,'wire',{data:flight.toString('base64')});
                const response=output[other];
                check(response.phase==='closed' && response.end==='peerControlAndAlert' &&
                      response.wire.length===1,'peer close');
                // The terminal reply contains just the TLS alert. Any preceding
                // PAUSE (or PARKED) application record is a separate TLS record.
                const bytes=Buffer.from(response.wire[0],'base64');
                check(bytes.length>5 && bytes[0]===23 && 5+bytes.readUInt16BE(3)===bytes.length,
                      'extra response at close');
                check((await Promise.all(peers.map(p=>p.done))).every(n=>n===0),'close exit');
            } finally { server.kill('SIGCONT'); }
            console.log('termination',mode,output[other].end);
            return;
        }
        if(probes && sdkRefreshCases.includes(mode)) {
            step='sdk '+mode;
            if(mode.startsWith('paused-')) {
                await send(lead,'pause');
                check(state[lead]==='pausing' && output[lead].wire.length===1,'local close');
            }
            const r=await peers[lead].command('sdk-event',{race:mode.replace(/^paused-/,'')});
            check(r.phase==='alive','refresh retired the call');
            if(mode.startsWith('paused-')) {
                await quiet([lead]);
                await waitFor('parked');
                await quiet();
            } else {
                await both('poll');
                const before=output.map(o=>({sent:o.sent,inserted:o.inserted}));
                await sleep(320);
                await both('poll');
                check(output.every((o,i)=>o.phase==='released' && o.capture && o.render &&
                    o.sent>before[i].sent && o.inserted>before[i].inserted),'no decoder progress');
            }
            await exitPeer(lead);
            await exitPeer(other);
            console.log('sdk-refresh',mode,lead+1);
            return;
        }
        if(probes && sdkCases.includes(mode)) {
            step='sdk '+mode;
            if(mode.startsWith('paused-')) {
                await send(lead,'pause');
                check(state[lead]==='pausing' && output[lead].wire.length===1,'local close');
            }
            const r=await peers[lead].command('sdk-event',{race:mode.replace(/^paused-/,'')});
            check(r.phase==='retired','unconfirmed stop');
            await sleep(110);
            await quiet([lead]);
            await refuse(lead,'poll',{},['media','track','room']);
            await exitPeer(other);
            console.log('sdk-event',mode,lead+1);
            return;
        }
        if(['drop','interrupt','block','cut','mute','delete','takeover','replacement','paused-replacement','stall'].includes(mode)) {
            step='live '+mode;
            if(mode==='drop') {
                const result=await peers[lead].command('drop');
                console.log('owner disposal',result.phase,result.capture);
                check(result.phase==='dropped' && result.capture===true && await peers[lead].done===0,'unconfirmed stop');
                await exitPeer(other);
            } else if(mode==='interrupt') {
                check((await peers[lead].command('interrupt')).phase==='revoking','unconfirmed stop');
                await sleep(130);
                await quiet([lead]);
                await refuse(lead,'poll',{},['interrupted']);
                await exitPeer(other);
            } else {
                if(mode==='block') {
                    check((await peers[lead].command('block')).phase==='blocked','unconfirmed stop');
                    await sleep(2520);
                } else if(mode==='stall') {
                    check(server.kill('SIGSTOP'),'stall');
                    try {
                        await sleep(2550);
                        if(!packaged) await quiet();
                    } finally { server.kill('SIGCONT'); }
                } else if(mode==='cut') {
                    check(signal.stats()[0]===2,'signaling count');
                    signal.cut();
                    await sleep(850);
                    check(signal.stats()[0]===2,'reconnect attempt');
                } else {
                    const {RoomServiceClient}=createRequire(new URL('../../Backend/package.json',import.meta.url))('livekit-server-sdk');
                    const admin=new RoomServiceClient('http://127.0.0.1:'+port,apiKey,apiSecret,{requestTimeout:5});
                    const name='securecom-'+call;
                    if(mode==='replacement'||mode==='paused-replacement') {
                        if(mode==='paused-replacement') {
                            await send(lead,'pause');
                            check(state[lead]==='pausing' && output[lead].wire.length===1,'local close');
                        }
                        const before=await admin.getParticipant(name,identities[lead]);
                        const guest=endpoint(3,lead+1,port);
                        try {
                            const {token}=await media.issue(call,identities[lead]);
                            const result=await guest.command('join',{token});
                            check(result.phase==='joined','replacement session');
                            const current=await admin.getParticipant(name,identities[lead]);
                            check(current.sid!==before.sid && current.tracks.length===0,'replacement identity');
                            await sleep(500);
                            if(!packaged) await quiet();
                            check((await guest.command('close')).phase==='closed' && await guest.done===0,'unclean stop');
                        } finally {
                            if(guest.proc.exitCode===null)guest.proc.kill();
                        }
                    } else if(mode==='delete') await admin.deleteRoom(name);
                    else if(mode==='takeover') await admin.removeParticipant(name,identities[lead]);
                    else {
                        const member=await admin.getParticipant(name,identities[lead]);
                        check(member.tracks.length===1,'SFU membership');
                        const track=await admin.mutePublishedTrack(name,identities[lead],member.tracks[0].sid,true);
                        check(track.muted,'SFU mute');
                    }
                    await sleep(850);
                }
                if(!packaged) await quiet();
                await Promise.all([0,1].map(i=>refuse(i,'poll',{},['media','track','room'])));
            }
            console.log('stopped',mode);
            return;
        }
        if(mode==='shorter-preflight' || mode==='token-refresh-expiry') {
            step='renewal preflight';
            const results=await Promise.all(peers.map(peer=>peer.command(mode,{lifetime:1450})));
            check(results.every(r=>r.phase==='expired'),'early expiry');
            await quiet();
            await Promise.all([0,1].map(i=>refuse(i,'poll',{},['expired','media'])));
            console.log('stopped',mode);
            return;
        }
        if(mode==='block-main-lease'||mode==='block-main-progress') {
            step='independent main actor stop';
            await sleep(150);
            await both('poll');
            const result=await Promise.all(peers.map(peer=>peer.command(mode)));
            check(result.every(o=>o.phase==='quiet'),'unconfirmed stop');
            await Promise.all([0,1].map(i=>refuse(i,'poll',{},
                mode==='block-main-lease'?['expired','media']:['media'])));
            console.log('stopped',mode);
            return;
        }
        if(mode==='expiry') {
            step='independent lease stop';
            await sleep(1100);
            if(!packaged) await quiet();
            await Promise.all([0,1].map(i=>refuse(i,'poll',{},['expired','media'])));
            return;
        }
        if(mode==='renew') {
            step='continuation';
            await both('renew',()=>({lifetime:5500}));
            await sleep(1100);
            await both('poll');
            check(output.every(o=>o.capture && o.inserted>=40),'early expiry');
        }
        if(['stale-renew','deny-renew','long-renew','expired-renew','eof','revoke'].includes(mode)) {
            step='revocation';
            if(mode==='eof') await refuse(lead,'eof',{},['channel']);
            else if(mode==='revoke') await refuse(lead,'revoke',{},['interrupted']);
            else await refuse(lead,'renew',{stale:mode==='stale-renew',deny:mode==='deny-renew',
                               lifetime:mode==='long-renew'?36000:mode==='expired-renew'?-1:30000},['grant']);
            return await exitPeer(other);
        }
        async function finishBoth() {
            const before=output.map(counters);
            await both('finish');
            check(output.every((o,i)=>o.phase==='closed' && o.end==='local' && o.wire.length===1 &&
                o.sent>=before[i][1] && o.inserted>=before[i][4] && !o.capture && !o.render),'terminal');
            check((await Promise.all(peers.map(p=>p.done))).every(code=>code===0),'client exit');
        }
        async function drain() {
            if(external) {
                // Public callers cannot suspend the manual source. Record a full
                // bidirectional progress checkpoint *before* local revocation.
                // The last callbacks after this checkpoint remain in the totals.
                const before=performance.now();
                await both('poll');
                const watch=new PackageCheckpoint(before,output);
                while(performance.now()<watch.limit) {
                    await sleep(1);
                    const start=performance.now();
                    if(start>=watch.limit) break;
                    await both('poll');
                    if(watch.observe(output,start,performance.now())) {
                        checkpoints.push(output.map(o=>o.sent));
                        return;
                    }
                }
                // Missing a simultaneous snapshot cannot identify a lost frame.
                // Retire both clients and fail the trial even on a clean exit.
                console.error('checkpoint timeout',mode,JSON.stringify(watch.counts()));
                await finishBoth();
                throw Error('checkpoint timeout');
            }
            if(!observed || abrupt) return;
            // End the synthetic input, then wait for a stable send count and
            // all matching receives before stopping either endpoint.
            await both('drain');
            for(let attempt=0;attempt<5;++attempt) {
                const before=output.map(o=>o.sent);
                await sleep(100);
                await both('poll');
                if(output.every((o,i)=>o.sent===before[i] && o.sent===output[1-i].received)) return;
            }
            console.error('drain timeout',mode,output.map(counters));
            await finishBoth();
            throw Error('drain timeout');
        }
        if(recoveryFault || ['recover','pause','repeated-token','close','out-of-order','wrong-recovery'].includes(mode)) {
            if(mode==='recover' && !packaged) { step='first markers'; await play(true); }
            await drain();
            step='retirement';
            if(mode==='pause') {
                await send(lead,'pause');
                await quiet([lead]);
                await sleep(220);
            } else await both('pause');
            if(external) retired.push([...output]);
            await waitFor('parked');
            if(!packaged) await quiet();
            if(['close','pause'].includes(mode)) return await closeOverTLS();
            if(mode==='repeated-token'||mode==='out-of-order') {
                const i=mode==='repeated-token'?lead:other;
                let token=tokens[i].token;
                if(i===other) {
                    // JWT timestamps are whole seconds. Issue in a later second
                    // so credential reuse cannot mask the ordering check.
                    await sleep(1001);
                    token=(await media.issue(call,identities[i])).token;
                    check(token!==tokens[i].token,'reused token');
                }
                await refuse(i,'replace',{token},[i===lead?'grant':'recovery']);
                return await exitPeer(1-i);
            }
            for(const i of [lead,other]) {
                const after=await media.issue(call,identities[i]);
                check(after.token!==tokens[i].token,'reused token');
                await send(i,'replace',{token:after.token});
                await pump();
            }
            check(state.every(s=>s==='replaced'),'token order');
            const recovery=randomUUID();
            if(mode==='wrong-recovery') {
                await both('available',i=>({recovery:i===lead?recovery:randomUUID()}));
                const responses=await Promise.all(lanes.map((lane,i)=>lane.pull(call,cursors[i])));
                await Promise.all(responses.map((packet,i)=>refuse(1-i,'wire',{data:packet.data},['prefix'])));
                return;
            }
            await both('available',()=>({recovery}));
            await waitFor('resuming');
            await both('resume');
            await activate();
            check(output.every(o=>o.generation===2),'generation');
        }
        if(!packaged && (mode==='markers'||mode==='recover')) {
            step='markers';
            await play(false);
        }
        check(!injected || (intercepted && action==='delay'),'missing barrier');
        step='end';
        await drain();
        await finishBoth();
        if(stopChecks && observed) {
            console.log('retired',mode,JSON.stringify(output.map(o=>({
                generation:o.generation,final:counters(o),callbacks:o.retired
            }))));
        }
        if(external) {
            await sleep(210);
            const result=auditPackage(Buffer.concat(recordsSFU.splice(0)),Buffer.concat(headers.splice(0)),
                [...retired,output]);
            for(const row of result.totals) {
                row.checkpoint=checkpoints[row.g-1][row.slot-1];
                check(row.received>=row.checkpoint && row.checkpoint>0,'downstream gap');
                row.afterCheckpoint=row.sent-row.checkpoint;
            }
            console.log('external',mode,JSON.stringify(result));
            check(result.totals.every(row=>row.unobservedAtClose===0),'downstream gap');
            check(result.totals.every(row=>row.received>=row.inserted+2),'invalid probes');
        }
        if(observed) {
            await sleep(210);
            const result=audit(output.map(o=>o.records),Buffer.concat(recordsSFU.splice(0)),
                Buffer.concat(headers.splice(0)),output[0].generation,true);
            for(const row of result.totals) {
                // Capture describes the sender. Render callbacks describe
                // the other device. Neither count is an Opus packet count.
                const tx=output[row.slot-1], rx=output[2-row.slot];
                const before=tx.retired?.[row.g-1], after=rx.retired?.[row.g-1];
                check(tx.retired?.length===tx.generation && before?.generation===row.g &&
                    after?.generation===row.g && before.captureCallbacks>0 && after.renderCallbacks>0,'terminal');
                row.captureCallbacks=before.captureCallbacks;
                row.renderCallbacks=after.renderCallbacks;
                row.delivery=delivery(row);
            }
            console.log('audit',mode,JSON.stringify(result));
            for(const row of result.totals) {
                check(row.withheld>=2,'invalid probes');
                if(!abrupt) check(row.heldAtSource>0,'missing ledger');
                const final=output[row.slot-1];
                if(row.g===final.generation) check(row.encoded===final.encoded &&
                    row.droppedBeforePacer===final.droppedBeforePacer && row.submitted===final.submitted &&
                    row.sent===final.sent && row.sealed===final.sealed &&
                    row.inserted===output[2-row.slot].inserted,'ledger mismatch');
            }
            (abrupt?requireStopped:requireComplete)(result);
        }
        const expectedMarkers=packaged?0:mode==='recover'?4:mode==='markers'?2:0;
        check(markers.length===expectedMarkers,'marker sequence');
        // Everything else passed. Keep the closing counters of a call whose only
        // failure is playback, without giving it the verdict of a complete call.
        const played=markers.every(Boolean);
        console.log(played?'duplex':'playback',mode,initiator,first,output.map(counters),seq,clock()-1800000000000);
        check(played,'marker sequence');
    } catch(error) {
        if(error===expectedStop) return;
        if(probes) for(const [i,p] of peers.entries()) explain(i+1,p.last);
        console.error('check stopped',mode,step,state,error.receiptStage??'');
        const safe=['unsettled probe','duplicate pause','extra response at close','missing barrier','receipt not delivered','stall','relay ordering','barrier timeout','refusal','early input','not released',
            'no decoder progress','invalid probes','manual rendering','empty playout','marker sequence','feed clock',
            'endpoint EOF','oversized response','fixture bytes','token order','state','lane closed',
            'replacement session','replacement identity','slow cancellation','no pending connection','redirect followed','signaling count','reconnect attempt',
            'ledger mismatch','downstream gap','checkpoint timeout','drain timeout','missing ledger','terminal','unexpected refusal','unclean refusal','unconfirmed stop','unclean stop','peer close',
            'local close','terminal lane','close exit','start before grant','premature active','early expiry','reused token',
            'refresh retired the call'];
        throw Error(safe.includes(error.message)?error.message:'room verification');
    } finally {
        window.close();
        signal.close();
        for(const p of peers) if(p.proc.exitCode===null)p.proc.kill();
        const ended=await media.end(call,identities);
        check(['confirmed','absent'].includes(ended.room),'cleanup');
    }
}

let finished=false;
try {
    for(const mode of modes) await trial(mode,initiator,first);
    console.log('trials',modes.length,initiator,first);
    finished=true;
} finally {
    end();
    const kill=setTimeout(()=>server.kill('SIGKILL'),4000);
    await exited;
    clearTimeout(kill);
    if(receipts && finished) check(!recordsSFU.length && !headers.length,'late observer event');
}
