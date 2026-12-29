// Only called for a fresh pair enrolled by test-initial-audio.sh.
// This controller never reads, saves or generates any audio samples.
import assert from 'node:assert/strict';
import {execFileSync, spawn} from 'node:child_process';
import {createHash, randomBytes, randomUUID} from 'node:crypto';
import {once} from 'node:events';
import {closeSync, mkdtempSync, openSync, readFileSync, readdirSync, realpathSync,
    statSync, writeFileSync} from 'node:fs';
import {homedir} from 'node:os';
import {basename, dirname, join, resolve} from 'node:path';
import {setTimeout as delay} from 'node:timers/promises';
import {createService} from '../Backend/server.mjs';
import {createMedia} from '../Backend/media.mjs';
import {verifyFiles} from './verify-initial-audio.mjs';
import {observeCall, secondsFor, verifyMonitoring} from './monitor-audio.mjs';

process.umask(0o077);
const [work, option] = process.argv.slice(2);
const localInput = ['--microphone','--microphone-reversed'].includes(option);
assert(localInput || ['--denied-only','--monitor-smoke','--monitor-faults','--monitor-startup','--sustained'].includes(option));
assert(realpathSync(work) === work && dirname(work) === resolve('build') &&
    /^AudioSetup\.[A-Za-z0-9]{8}$/.test(basename(work)) && !(statSync(work).mode & 0o077));
const execute = (cmd,...args)=>execFileSync(cmd,args,{encoding:'utf8',stdio:['ignore','pipe','pipe']}).trim();
const devices = ['A','B'].map((side,i)=>{
    const id = readFileSync(join(work,'sim'+side),'utf8').trim();
    assert(/^[A-F0-9-]{36}$/.test(id));
    const root = join(homedir(),'Library/Developer/CoreSimulator/Devices',id);
    assert.equal(execute('/usr/libexec/PlistBuddy','-c','Print :name',join(root,'device.plist')),
                 'SecureCom-'+basename(work)+'-sim'+side);
    return {side, id, role:['John','Mark'][i], root};
});
const directory = join(work,'isolated/approval-v2');
assert.equal(realpathSync(directory), directory);
const products = join(work,'ui-developer/Build/Products');
const specs = readdirSync(products).filter(f=>f.startsWith('SecureComChecks_') && f.endsWith('.xctestrun'));
assert.equal(specs.length,1);
const spec = join(products,specs[0]);
const bundle = 'com.ymangt.SecureCom';
const profile = {approval:'http://127.0.0.1:18787', media:'ws://127.0.0.1:17880'};
const serverPath = resolve('Backend/private/bin/livekit-server');
assert.equal(createHash('sha256').update(readFileSync(serverPath)).digest('hex'),
    'ab94922d3e452d7fec79e44ebfa9d84d77e3fdcf1b4326d57e4b15eccca4f94c');
const children = new Set();

async function run(cmd, args, log, env, timeout=90000) {
    const fd = openSync(log,'wx',0o600);
    const child = spawn(cmd,args,{env,timeout,stdio:['ignore',fd,fd]});
    closeSync(fd);
    children.add(child);
    try {
        const [code] = await once(child,'close');
        assert.equal(code,0,'Check private log '+basename(log));
    } finally { children.delete(child); }
}

function verifyPermission(device, granted) {
    const db = join(device.root,'data/Library/TCC/TCC.db');
    const query = "select auth_value from access where service='kTCCServiceMicrophone' and client='"+bundle+"'";
    assert.equal(execute('/usr/bin/sqlite3','-readonly',db,query),granted?'2':'0','microphone setting');
}

async function probe(dir, device, scenario, initiator) {
    const env = Object.fromEntries(Object.entries(process.env).filter(([key])=>!key.startsWith('TEST_RUNNER_')));
    Object.assign(env, {TEST_RUNNER_SC_ROLE:device.role, TEST_RUNNER_SC_AUDIO_SIDE:device.side,
        TEST_RUNNER_SC_AUDIO_CASE:scenario, TEST_RUNNER_SC_INITIAL_AUDIO:dir, TEST_RUNNER_SC_INITIATOR:initiator});
    if (localInput && scenario!=='denied') env.TEST_RUNNER_SC_ALLOW_LOCAL_MICROPHONE='yes';
    if (Object.hasOwn(secondsFor,scenario)) {
        assert(!localInput);
        env.TEST_RUNNER_SC_MANUAL_AUDIO='yes';
    }
    const method = 'testInitialAudioOnInstalledSimulator';
    const log = join(dir,device.side+'.log');
    await run('xcodebuild',['-xctestrun',spec,'-destination','id='+device.id,'-parallel-testing-enabled','NO',
        '-collect-test-diagnostics','never','-resultBundlePath',join(dir,device.side+'.xcresult'),
        '-only-testing:SecureComTests/SimulatorMicrophoneTests/'+method,'test-without-building'],log,env,
        100000 + (secondsFor[scenario] ?? 0)*1000);
    const output = readFileSync(log,'utf8');
    assert(output.includes('TEST EXECUTE SUCCEEDED') && output.includes(method+"]' passed"),'test did not run');
}

function serviceFor(scenario, apiKey, apiSecret, observer) {
    // Opening is idempotent. Two callers can share one in-flight open or
    // open the same room serially. Count distinct rooms and issued identities.
    const rooms = new Set(), identities = new Set();
    const counts = {open:0,issue:0,closed:0};
    const media = createMedia({url:profile.media,apiKey,apiSecret});
    const provider = {
        async open(id) { rooms.add(id); counts.open++; return media.open(id); },
        async issue(id, identity) {
            assert(rooms.has(id) && identity);
            identities.add(identity);
            counts.issue++;
            return media.issue(id, identity);
        },
        async end(...args) {
            assert(rooms.has(args[0]) && args[1].length===2 && args[1].every(id=>identities.has(id)));
            const result = await media.end(...args);
            if (result.room==='confirmed') counts.closed++;
            return result;
        }
    };
    const service = createService({directory, profile, media:provider});
    const requests = Object.create(null);
    const byClient = new Map();
    let firstCall;
    let replacement, replaced = false;
    service.server.on('request',(req,res)=>{
        const path = req.url.slice(1);
        assert(['state','directory','changes','call','approve','challenge','approvalRecord','token','presence',
                'relayPull','relayPush','hangup'].includes(path),'unexpected route');
        requests[path] = 1 + (requests[path] ?? 0);
        if (path==='call') firstCall ??= Math.round(performance.now());
        const auth = req.headers.authorization;
        assert(auth);
        if (!byClient.has(auth)) byClient.set(auth,{tokens:0,grants:0,renewals:0});
        const client = byClient.get(auth);
        if (path==='token') client.tokens++;
        if (path==='presence') observer?.presence(client,req,res);
        if (path!=='state' && !(observer && path==='token')) return;
        const end = res.end.bind(res);
        res.end = (bytes,...options)=>{
            if (res.statusCode===200 && bytes) {
                const state = JSON.parse(bytes);
                if (path==='token') {
                    observer.issued(client,state.participant,state.presenceID);
                    return end(bytes,...options);
                }
                if (state.audioLeaseRenewed) client.renewals++;
                if (state.audioSessionCurrent && state.audioPresenceReady) client.grants++;
                // Replace the actual session after probes, before either
                // phone can observe a pair of ACTIVE controls. Let the
                // in-flight read finish late to exercise the real race.
                if (!replacement && ((scenario==='replacement' && client.grants===2 && state.audioPresenceReady)
                    || (scenario==='replaced' && state.audioLeaseRenewed))) {
                    replacement = service.handle('/token',{protocol:'sc3',suite:'0002',callID:state.callID,
                        requestID:randomUUID(),presence:'v1',recovery:'v1',audioLease:'v2'},auth)
                        .then(value=>{ replaced=Boolean(value.recoveryID); },()=>{ replaced=false; })
                        .finally(()=>{ if (!res.destroyed) end(bytes,...options); });
                    return res;
                }
                if (observer?.intercept(client,state,res,(success=true)=>end(success?bytes:undefined,...options))) return res;
            }
            return end(bytes,...options);
        };
    });
    observer?.start(rooms,identities);
    return {service, async results() {
        await replacement;
        // Snapshot before cleanup. A shutdown initiated by the runner cannot
        // substitute for the apps ending their call and releasing the room.
        const state = service.diagnosticState();
        const {watchers,...resources} = service.activity();
        const ended = !state.running && !state.granted && state.count===0 &&
            Object.values(resources).every(n=>n===0);
        const provider = {...counts, rooms:rooms.size, participants:identities.size};
        const clean = await service.shutdown(3000) && Object.values(service.activity()).every(n=>n===0);
        return {scenario, clients:[...byClient.values()],provider,requests,ended,clean,replacement:replaced,firstCall};
    }};
}

async function runPair(scenario, initiator, apiKey, apiSecret, host) {
    const dir = mkdtempSync(join(work,scenario+'-'));
    const observer = host && observeCall({scenario,dir,host,apiKey,apiSecret,initiator});
    assert.equal(Boolean(observer),Object.hasOwn(secondsFor,scenario));
    const {service, results} = serviceFor(scenario,apiKey,apiSecret,observer);
    const restart = scenario==='cold' || (scenario==='short' && option==='--monitor-startup');
    const granted = localInput && scenario!=='denied';
    console.log('Checking',scenario,initiator,'initiates');
    try {
        service.server.listen(18787,'127.0.0.1');
        await once(service.server,'listening');
        for (const d of devices) {
            execute('xcrun','simctl','privacy',d.id,granted?'grant':'revoke','microphone',bundle);
            verifyPermission(d,granted);
        }
        const boot = {};
        if (restart) {
            // No warm-up call, sleep or retry. Start the foreground app as
            // soon as bootstatus has returned on the two disposable phones.
            for (const d of devices) execute('xcrun','simctl','shutdown',d.id);
            await Promise.all(devices.map(async d=>{
                await run('xcrun',['simctl','bootstatus',d.id,'-b'],join(dir,d.side+'.boot'),process.env,180000);
                boot[d.side] = Math.round(performance.now());
            }));
        }
        const launched = Math.round(performance.now());
        const executions = await Promise.allSettled(devices.map(d=>probe(dir,d,scenario,initiator)));
        const {firstCall,...result} = await results();
        const bootToLaunchMs = Object.fromEntries(Object.entries(boot).map(([side,t])=>[side,launched-t]));
        const launchToCallMs = firstCall === undefined ? null : firstCall-launched;
        const completed = executions.every(e=>e.status==='fulfilled');
        const verdict = {...result,completed,restart,bootToLaunchMs,launchToCallMs};
        if (observer) verdict.observer = {...await observer.finish(),initiator};
        writeFileSync(join(dir,'outcome.json'),JSON.stringify(verdict)+'\n',{flag:'wx'});
        for (const d of devices) verifyPermission(d,granted);
        assert(completed,'Check the private '+scenario+' test logs');
        if (observer) verifyMonitoring(dir);
        else verifyFiles(dir);
        console.log(scenario,'passed');
    } finally {
        await observer?.finish();
        await service.shutdown(3000);
        service.server.closeAllConnections();
    }
}

async function main() {
    const key = randomBytes(12).toString('hex'), secret = randomBytes(32).toString('hex');
    await runPair('denied','John',key,secret);
    if (option==='--denied-only') return;
    // This is the pinned uninstrumented server, with no observers, external
    // address discovery, auto-creation, media file outputs or log collection.
    const host = spawn(serverPath,['--config','/dev/stdin'],{stdio:['pipe','ignore','ignore'],
        env:{PATH:process.env.PATH,HOME:work,TMPDIR:work}});
    children.add(host);
    const exited = once(host,'close');
    host.stdin.on('error',()=>{});
    host.stdin.end([
        'port: 17880','bind_addresses: ["127.0.0.1"]','rtc:','  tcp_port: 0','  udp_port: 17882',
        '  use_external_ip: false','  node_ip: 127.0.0.1','  enable_loopback_candidate: true',
        '  interfaces:','    includes: ["lo0"]','room:','  auto_create: false','logging:','  level: error',
        'keys:','  '+key+': '+secret,''
    ].join('\n'));
    try {
        const limit = performance.now()+10000;
        while (true) {
            assert(host.exitCode===null && !host.signalCode && performance.now()<limit,'local server unavailable');
            try {
                const sockets = execute('/usr/sbin/lsof','-nP','-a','-p',String(host.pid),'-iTCP:17880','-sTCP:LISTEN');
                if (sockets.includes('127.0.0.1:17880 (LISTEN)')) break;
            } catch { /* The local listener has not bound yet. */ }
            await delay(50);
        }
        if (localInput) {
            const caller = option==='--microphone' ? 'John' : 'Mark';
            await runPair('replacement',caller==='John'?'Mark':'John',key,secret);
            await runPair('cold',caller,key,secret);
            await runPair('warm',caller,key,secret);
        } else if (option==='--monitor-startup') {
            for (const caller of ['John','Mark']) {
                await runPair('short',caller,key,secret,host);
                await runPair('refusal',caller,key,secret,host);
            }
        } else {
            const scenarios = option==='--monitor-smoke' ? ['short'] :
                option==='--monitor-faults' ? ['denial','replaced','stall','expiry'] : ['minute','faults','soak'];
            for (const scenario of scenarios) {
                for (const caller of ['John','Mark']) await runPair(scenario,caller,key,secret,host);
            }
        }
    } finally {
        host.kill('SIGTERM');
        const kill = setTimeout(()=>host.kill('SIGKILL'),4000);
        await exited;
        clearTimeout(kill);
        children.delete(host);
    }
}

for (const signal of ['SIGTERM','SIGINT']) process.once(signal,()=>{
    for (const child of children) {
        if (child.spawnfile===serverPath) child.kill('SIGCONT');
        child.kill('SIGTERM');
    }
    process.exit(1);
});
await main();
