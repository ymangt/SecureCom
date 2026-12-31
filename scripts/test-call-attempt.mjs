// Only disposable simulators provisioned by scripts/test-call-attempt.sh.
// Run in a private directory. Never print or copy the fixture's credentials.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { spawn, execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { closeSync, existsSync, mkdirSync, mkdtempSync, openSync, readFileSync, readdirSync,
    realpathSync, statSync, lstatSync, writeFileSync, copyFileSync } from 'node:fs';
import { basename, join } from 'node:path';
import { homedir } from 'node:os';
import { pathToFileURL } from 'node:url';
import { createServer } from 'node:net';
import { createSocket } from 'node:dgram';
import { Library, identity, collector, name as logName } from '../DiagnosticsCollector/collector.mjs';
import { privacyCheck, verifyCallAttempt, verifyMicrophoneSettings, verifyResponses } from './verify-call-attempt.mjs';
import { createService } from '../Backend/server.mjs';
import { capture, randomID } from '../Backend/diagnostics.mjs';

process.umask(0o077);
const [work, variant, action, permission='revoke', first='John', approval=first] = process.argv.slice(2);
const audioSetup = /^AudioSetup\.[A-Za-z0-9]{8}$/.test(basename(work)) &&
    variant==='developer' && ['enroll','compare'].includes(action);
assert(realpathSync(work) === work && (audioSetup || /^Phase23\.[A-Za-z0-9]{8}$/.test(basename(work))) &&
    (statSync(work).mode & 0o077) === 0, 'Expected a private simulator test root');
assert(['developer','standard','instrumented'].includes(variant) ||
    (variant==='legacy' && action==='enroll'));
const calls=['end','collected','large-end','pending-end','expire','withhold','lost-approval',
    'hold-challenge','hold-submit','hold-relay','overlap','offline-end'];
assert(['fresh','enroll','compare','accessibility','logs','upgrade',...calls].includes(action));
if (action==='offline-end') assert.equal(variant,'standard');
if (action==='withhold') assert(variant==='developer');
if (action==='overlap') assert(variant==='developer');
assert(['grant','revoke','reset'].includes(permission));
const people = ['John','Mark'];
assert(people.includes(first) && people.includes(approval));
const profile = {approval:'http://127.0.0.1:18787', media:'ws://127.0.0.1:17880'};
const bundle = 'com.ymangt.SecureCom';
const execute = (cmd,...args) => execFileSync(cmd,args,{encoding:'utf8',stdio:['ignore','pipe','pipe']}).trim();
const sim = (...args) => execute('xcrun','simctl',...args);
const devices = ['A','B'].map((label,i) => {
    const id = readFileSync(join(work,'sim'+label),'utf8').trim();
    assert(/^[A-F0-9-]{36}$/.test(id));
    const root = join(homedir(),'Library/Developer/CoreSimulator/Devices',id);
    const name = execute('/usr/libexec/PlistBuddy','-c','Print :name',join(root,'device.plist'));
    assert.equal(name,'SecureCom-'+basename(work)+'-sim'+label);
    return {id, label, role:people[i], root};
});
const products = join(work,'ui-'+variant,'Build/Products');
const runs = readdirSync(products).filter(x=>x.endsWith('.xctestrun'));
assert.equal(runs.length,1);
const spec = join(products,runs[0]);
const fixture = join(work,'isolated');
mkdirSync(fixture,{recursive:true,mode:0o700});
assert.equal(realpathSync(fixture),fixture);
const directory = join(fixture,'approval-v2');
const result = mkdtempSync(join(work,variant+'-'+action+'-'));
console.log(result);
// Exercise the unmodified instrumented Release UI and the real pinned
// transfer path. Only the opaque launch selector enters launch arguments.
const collected = action==='collected';
if (collected) assert.equal(variant,'instrumented');
const recording = collected || (variant==='developer' && calls.includes(action));
function prepareCollection() {
    const root=mkdtempSync(join(fixture,'collector-'));
    const library=new Library(root);
    const destination='https://127.0.0.1:18446';
    const tls=identity(root,'127.0.0.1');
    const run=library.create({mode:'simulator',destination,approval:profile.approval,probes:false},5);
    const host=collector(library,tls,destination);
    for (const device of devices) {
        const slot=library.reserve(run,device.label);
        const data=sim('get_app_container',device.id,bundle,'data');
        const ticket=join(data,'tmp','sc-'+slot.launch+'.json');
        writeFileSync(ticket,JSON.stringify({...library.issue(run,slot),pin:tls.pin}),{flag:'wx',mode:0o600});
        device.launch=slot.launch;
    }
    return {library,host,run};
}
const collection=collected ? prepareCollection() : undefined;
const session = recording ? (collection?.run.run ?? randomID()) : undefined;
const privacy = recording ? privacyCheck() : undefined;
const observations = join(result,'observations');
mkdirSync(observations,{mode:0o700});
const diagnostics = recording ? capture(observations,session) : undefined;
const media = {open:0,issue:0,end:0,tcp:0,udp:0};
const provider = Object.fromEntries(['open','issue','end'].map(name=>[name,async()=>{
    media[name]++;
    throw Error('Media unavailable');
}]));
const tcp = createServer(socket=>{ media.tcp++; socket.destroy(); });
const udp = createSocket('udp4');
udp.on('message',()=>media.udp++);
// Test a new installation against the actual previous service. Keep
// the archive and its separate copy of this synthetic store in the fixture.
const oldRevision='4f35fa2ce25390c080380588075a906e36253f0f';
async function oldService() {
    const folder=mkdtempSync(join(fixture,'previous-'));
    for (const file of ['server.mjs','phone-policy.mjs']) {
        const source=execFileSync('git',['show',oldRevision+':Backend/'+file]);
        writeFileSync(join(folder,file),source,{flag:'wx',mode:0o600});
    }
    const {createService:previous}=await import(pathToFileURL(join(folder,'server.mjs')));
    copyFileSync(join(directory,'state.json'),join(folder,'state.json'));
    return {folder,...previous({directory:folder,media:provider})};
}
const server = action==='upgrade' ? await oldService() : createService({directory,profile,media:provider,diagnostics});
const activity = () => server.activity?.() ?? {};
const before = readFileSync(join(directory,'state.json'));
const users = () => JSON.parse(readFileSync(join(directory,'state.json'))).users;
const routeCounts = {};
const statuses = {};
const traffic = {renew:0, links:0, withheld:0, lost:0, offline:0, session:0, setupLinks:0, peak:0, requests:[]};
const overlap = action==='overlap' ? Promise.withResolvers() : undefined;
let endDigest;
const tcc = ({root}) => execute('/usr/bin/sqlite3','-readonly',join(root,'data/Library/TCC/TCC.db'),
    `select auth_value from access where service='kTCCServiceMicrophone' and client='${bundle}'`) || 'absent';
// Disposable devices only. SQLite returns hashes of the opaque stored
// representation for this app group. No account, session or signing bytes
// leave the simulator store. A new comparison adds exactly two records.
function enrollmentSnapshot({root}) {
    const path = join(root,'data/Library/Keychains/keychain-2-debug.db');
    const digest = execute('/usr/bin/sqlite3','-readonly',path,
        "select hex(sha3(data,256)) from genp where agrp like '%.com.ymangt.SecureCom' order by rowid");
    const items = digest ? digest.split('\n') : [];
    assert(items.every(v=>/^[A-F0-9]{64}$/.test(v)));
    return items;
}
// The UI test deletes only a newly created local run. Compare every
// existing copy by content on the disposable pair, with no paths in output.
function savedLogs(device) {
    const app=sim('get_app_container',device.id,bundle,'data');
    const root=join(app,'Library/Application Support/Diagnostics');
    const digest=createHash('sha256');
    if (!existsSync(root)) return digest.digest();
    assert(lstatSync(root).isDirectory(),'Unexpected diagnostics location');
    for (const run of readdirSync(root).filter(r=>/^[a-f0-9]{32}$/.test(r)).sort()) {
        assert(lstatSync(join(root,run)).isDirectory(),'Unexpected log folder');
        digest.update(run);
        for (const file of readdirSync(join(root,run)).sort()) {
            const path=join(root,run,file);
            assert(lstatSync(path).isFile(),'Unexpected log entry');
            digest.update(file).update(createHash('sha256').update(readFileSync(path)).digest());
        }
    }
    return digest.digest();
}
const initial = [], final = [];
const handled = server.server.listeners('request')[0];
server.server.removeListener('request',handled);
server.server.on('request',(req,res)=>{
    const route = req.url.slice(1);
    assert(/^(register|directory|call|state|changes|approve|challenge|approvalRecord|relayPush|relayPull|token|presence|hangup|calibrate)$/.test(route));
    routeCounts[route] = 1+(routeCounts[route]??0);
    const link = req.headers['x-sc-observation'];
    if (link) {
        traffic.links++;
        if (['register','directory'].includes(route)) traffic.setupLinks++;
    }
    const log = {route, time: performance.now()};
    if (link && /^[a-f0-9]{32}\.[AB]\.[a-f0-9]{32}$/.test(link)) log.source = link.split('.')[1];
    traffic.requests.push(log);
    if (overlap && route==='relayPull' && routeCounts.relayPull===1) {
        // Disconnect the app only. The real service keeps its original
        // reader without the client socket's abort signal. No credentials,
        // call IDs or relay bytes are retained in the test evidence.
        const chunks=[];
        req.on('data',chunk=>chunks.push(chunk));
        req.once('end',()=>{
            const body=JSON.parse(Buffer.concat(chunks));
            assert.equal(body.after,0);
            const started=performance.now();
            const pending=server.handle('/relayPull',body,req.headers.authorization);
            assert.equal(activity().pulls,1);
            log.disconnected=true;
            res.destroy();
            pending.then(reply=>{
                if (reply.idle) log.waitMs=performance.now()-started;
                overlap.resolve(reply.idle===true);
            },()=>overlap.resolve(false));
        });
        return;
    }
    const end = res.end.bind(res);
    res.end = (bytes,...options)=>{
        if (overlap && route==='relayPull' && res.statusCode===409) {
            const reply=JSON.parse(bytes);
            if (reply.code==='RELAY_PULL_PENDING') {
                assert.equal(reply.after,0);
                assert.equal(res.getHeader('Retry-After'),'1');
                log.pending=true;
            }
        }
        if (res.statusCode===200) {
            if (privacy && ['challenge','approvalRecord','relayPull'].includes(route)) {
                privacy.observe(JSON.parse(bytes));
            }
            if (action==='lost-approval' && route==='approve' && !traffic.lost) {
                // The service committed the first signed approval. Lose its
                // reply so the real client must read back that exact record.
                traffic.lost++;
                res.destroy();
                return res;
            }
            if ((action==='hold-challenge' && route==='challenge') ||
                (action==='hold-submit' && route==='approve') ||
                (action==='hold-relay' && route==='relayPull' && JSON.parse(bytes).seq===1)) {
                traffic.withheld++;
                const who=action==='hold-relay'?first:approval;
                writeFileSync(join(result,who+'-0-held'),'');
                return res;
            }
        }
        if (route==='relayPull' && action==='withhold' && res.statusCode===200 &&
            log.source === (first==='John'?'B':'A') && JSON.parse(bytes).seq===3) {
            // The initiator's final ACCEPT is the third outbound chunk in
            // this qualified build. Hold delivery without modifying a byte.
            traffic.withheld++;
            return res;
        }
        return end(bytes,...options);
    };
    res.once('finish',()=>{
        statuses[res.statusCode] = (statuses[res.statusCode]??0)+1;
        log.status = res.statusCode;
        traffic.peak = Math.max(traffic.peak, activity().queuedBytes??0);
    });
    if (route==='state') {
        const body=[];
        req.on('data',b=>body.push(b));
        req.once('end',()=>{
            const state = JSON.parse(Buffer.concat(body));
            if (state.audioCall !== undefined) traffic.renew++;
            if (state.audioSession !== undefined) traffic.session++;
        });
    }
    if (action==='offline-end' && route==='hangup') {
        const digest=createHash('sha256');
        req.on('data',b=>digest.update(b));
        req.once('end',()=>{
            const checked=digest.digest();
            if (endDigest) assert(endDigest.equals(checked),'Retry changed the original End request');
            endDigest=checked;
        });
        if (!existsSync(join(result,first+'-0-restored'))) {
            traffic.offline++;
            req.resume();
            res.writeHead(503,{'Cache-Control':'no-store'});
            res.end();
            return;
        }
    }
    // Hold peer bytes until the real six-second wait completes. Install
    // the status observer first so delayed writes also enter the evidence.
    if (overlap && route==='relayPush') {
        return overlap.promise.then(idle=>idle && !res.destroyed ? handled(req,res) : res.destroy());
    }
    return handled(req,res);
});

function comparison() {
    const field = value => {
        const bytes = Buffer.from(value);
        const length = Buffer.alloc(2);
        length.writeUInt16BE(bytes.length);
        return Buffer.concat([length,bytes]);
    };
    const domain = Buffer.concat([field(profile.approval),field(profile.media)]);
    const digest = createHash('sha256').update(field('SecureCom pair v1')).update(field(domain));
    for (const [i,name] of people.entries()) {
        const key = Buffer.from(users()[name].mlDsaPublicKey,'base64');
        assert.equal(key.length,1952);
        digest.update(Buffer.of(i+1)).update(field(key));
    }
    writeFileSync(join(fixture,'comparison'),digest.digest(),{mode:0o600});
}

async function test({id,label,role,launch},methods) {
    const log = join(result,label+'.log');
    const out = openSync(log,'wx',0o600);
    const clean=Object.fromEntries(Object.entries(process.env).filter(([key])=>!key.startsWith('TEST_RUNNER_')));
    const env = {...clean,TEST_RUNNER_SC_ROLE:role,TEST_RUNNER_SC_FIXTURE:fixture,
        TEST_RUNNER_SECURECOM_SMOKE_DIR:result,TEST_RUNNER_SC_CALL_CASE:action,
        TEST_RUNNER_SC_INITIATOR:first,TEST_RUNNER_SC_FIRST:approval};
    if (action==='fresh' || action==='enroll') env.TEST_RUNNER_SC_EXPECT_FRESH_SETUP='1';
    if (action==='upgrade') env.TEST_RUNNER_SC_EXPECT_UPGRADE='1';
    if (launch) env.TEST_RUNNER_SC_TICKET_LAUNCH=launch;
    else if (session) env.TEST_RUNNER_SECURECOM_SMOKE_RUN=session;
    const proc=spawn('xcodebuild',['-xctestrun',spec,'-destination','id='+id,'-parallel-testing-enabled','NO',
        // Keep XCTest results and attachments local. A host-wide diagnostic
        // archive is unnecessary here and may include unrelated activity.
        '-collect-test-diagnostics','never','-resultBundlePath',join(result,label+'.xcresult'),
        ...methods.map(method=>'-only-testing:SecureComSmokeTests/TwoSimulatorCallTests/'+method),
        'test-without-building'],{stdio:['ignore',out,out],env});
    closeSync(out);
    const [code]=await once(proc,'exit');
    const output=readFileSync(log,'utf8');
    // Disposable comparison logs can contain the verification words and
    // must be deleted. Preserve only fixed test locations on failure.
    if (action==='compare' && code!==0) {
        const locations=[...output.matchAll(/TwoSimulatorCallTests\.swift:(\d{1,5}): error:/g)];
        const lines=[...new Set(locations.map(match=>match[1]))];
        console.error(label,'comparison stopped',lines.length?'at source line '+lines.join(','):'outside an assertion');
    }
    assert(code===0 && output.includes('TEST EXECUTE SUCCEEDED') &&
        methods.every(method=>output.includes(method+"]' passed")), 'Check the private '+label+' test log');
    console.log(label,methods.join(', '),'passed');
}

let observeTransfer;
async function main() {
    if (collection) {
        const {library,host,run}=collection;
        host.server.listen(18446,'127.0.0.1');
        await once(host.server,'listening');
        observeTransfer=setInterval(()=>{
            if (!run.stop && people.every(role=>existsSync(join(result,role+'-0-off')))) {
                library.stop(run);
                host.wake(run);
            }
            if (run.launches.every(l=>l.receipt?.clean && !l.receipt.loss)) {
                clearInterval(observeTransfer);
                writeFileSync(join(result,'transferred'),'');
            }
        },100);
    }
    tcp.listen(17880,'127.0.0.1');
    await once(tcp,'listening');
    udp.bind(17882,'127.0.0.1');
    await once(udp,'listening');
    server.server.listen(18787,'127.0.0.1');
    await once(server.server,'listening');
    if (action==='compare') comparison();
    const snapshots = devices.map(enrollmentSnapshot);
    const saved = action==='logs' ? devices.map(savedLogs) : undefined;
    if (action==='compare') for (const items of snapshots) assert.equal(items.length,4);
    const methods = {
        fresh:['testSetupControlsOnFreshSimulator','testPhoneLogControls'],
        enroll:['testEnrollDisposable'], compare:['testCompareDisposableInstallations'],
        accessibility:['testLargeTextCallControlsAndTrace','testCallScreenAccessibility'],
        logs:['testPhoneLogControls'], upgrade:['testIncompatibleServiceKeepsAudioOff']
    };
    const call = !Object.hasOwn(methods,action);
    if (call) {
        for (const d of devices) {
            sim('privacy',d.id,permission,'microphone',bundle);
            initial.push(tcc(d));
        }
        verifyMicrophoneSettings(permission,initial);
    }
    const tests = await Promise.allSettled(devices.map((d,i)=>test(d,
        methods[action] ?? [i===0?'testJohnStartsAndEndsCall':'testMarkSeesLockedRoomAndApproves'])));
    for (const [i,status] of tests.entries()) if (status.status !== 'fulfilled') {
        console.log(devices[i].label,'failed');
    }
    assert(tests.every(t=>t.status==='fulfilled'),'UI checks failed');
    if (saved) {
        for (const [i,d] of devices.entries()) assert(saved[i].equals(savedLogs(d)),'Saved log set changed');
        console.log('Prior phone log copies unchanged');
    }
    if (action==='enroll') for (const name of people) assert(users()[name].mlDsaPublicKey);
    else {
        assert(before.equals(readFileSync(join(directory,'state.json'))),'Server enrollment changed');
        for (const [i,d] of devices.entries()) {
            const items = enrollmentSnapshot(d);
            assert.equal(items.length,snapshots[i].length+(action==='compare'?2:0));
            assert(snapshots[i].every(digest=>items.includes(digest)), 'Existing enrollment bytes changed');
            console.log(d.label,'preserved',snapshots[i].length,'stored items');
        }
    }
    if (action==='upgrade') {
        assert(Object.keys(routeCounts).every(r=>r==='state') && routeCounts.state>=2 && (statuses[200]??0)>=2);
        assert(before.equals(readFileSync(join(server.folder,'state.json'))));
        console.log('Verified previous service at',oldRevision);
    }
    if (call) {
        for (const d of devices) {
            assert(existsSync(join(result,d.role+'-0-off')));
            final.push(tcc(d));
            const container = sim('get_app_container',d.id,bundle,'data');
            const root = join(container,'Library/Application Support/Diagnostics');
            if (recording) {
                const source = join(root,session);
                const files = readdirSync(source).filter(n=>n.startsWith(d.label+'-')&&n.endsWith('.ndjson'));
                assert.equal(files.length,1);
                if (collection) {
                    const {library,run}=collection;
                    const slot=run.launches.find(l=>l.source===d.label);
                    const receipt=join(library.dir(run),'accepted',logName(slot));
                    assert(slot.receipt?.clean && !slot.receipt.loss && files[0]===logName(slot));
                    assert(readFileSync(receipt).equals(readFileSync(join(source,files[0]))),'Transfer bytes changed');
                    copyFileSync(receipt,join(observations,files[0]));
                } else copyFileSync(join(source,files[0]),join(observations,files[0]));
            }
        }
        assert.deepEqual(final,initial);
        assert.equal(routeCounts.call,1);
        if (action==='offline-end') assert(endDigest && traffic.offline>=2);
        if (!recording) assert.equal(traffic.links,0);
        assert(!server.diagnosticState().running);
    }
    verifyResponses(action,traffic.requests,statuses);
    assert.deepEqual(media,{open:0,issue:0,end:0,tcp:0,udp:0});
    assert(!routeCounts.token && !routeCounts.presence && !traffic.session && !traffic.renew && !traffic.setupLinks);
    console.log('Verified independent service and provider observations'+(call?', unchanged microphone permission':''));
}

try { await main(); }
finally {
    const summary = {variant,action,permission,first,approval,initial,final,routeCounts,statuses,media,traffic,
        activity:activity(),state:server.diagnosticState()};
    writeFileSync(join(result,'external.json'),JSON.stringify(summary));
    if (collection) {
        clearInterval(observeTransfer);
        collection.host.server.close();
        collection.host.server.closeAllConnections();
    }
    server.server.closeAllConnections();
    await server.shutdown(500);
    if (diagnostics) assert(await diagnostics.close());
    if (tcp.listening) tcp.close();
    try { udp.close(); } catch {}
    console.log(JSON.stringify({routeCounts,statuses,media}));
}
if (calls.includes(action)) {
    if (privacy) {
        for (const name of people) privacy.observe(users()[name]);
        privacy.verify(readdirSync(observations).map(f=>readFileSync(join(observations,f),'utf8')),action);
    }
    console.log(JSON.stringify(verifyCallAttempt(result)));
}
