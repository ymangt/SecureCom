// Recheck keyless counters and local runner status. Never print log contents.
import assert from 'node:assert/strict';
import {readFileSync, readdirSync} from 'node:fs';
import {basename, dirname, join, resolve} from 'node:path';
import {pathToFileURL} from 'node:url';

export function onlyFields(row, fields) {
    const allowed = new Set(fields.split(' '));
    assert(row && typeof row === 'object' && !Array.isArray(row) &&
        Object.keys(row).every(k=>allowed.has(k)), 'unexpected field in counters');
}

const checkpointFields = {
    ready:'ms permission', accepted:'ms off', denied:'ms off', joining:'ms', refused:'ms',
    input:'ms probeSends probeReceives sealed cutoffReceived confirmed beforeCapture beforeSystem beforeRender beforeInserted sent received inserted permission',
    progress:'ms sent received inserted render inputRoute outputRoute monitored',
    closed:'ms off reason checkpoint outcome generation released sealed sent received inserted'
};
const stageFields = 'ms generation capture system render sent received probes inserted';

export function verifyRetirement(closed, generation, released, last) {
    onlyFields(closed, checkpointFields.closed);
    assert.equal(closed.off, true, 'local retirement');
    assert.equal(closed.generation, generation, 'retired generation');
    assert.equal(closed.released, released, 'retired release state');
    assert(['fresh','handshake','confirming','accepting','accepted','matching','matched','tracking','binding',
        'arming','probes','ready','refreshing','activating','receipt','confirmed','released','connection',
        'publication','peerTrack','subscription','senderSource','initialTransport','attachment','attachmentMatch',
        'arm','probe','activation',
        'release','renewal'].includes(closed.checkpoint), 'retirement checkpoint');
    assert(['closed','cancelled','interrupted','busy','stage','room','track','grant','attachment','timeout',
        'engine','progress','state','expired','channel','approval','control','media','recovery','operation']
        .includes(closed.outcome), 'retirement outcome');
    for (const key of ['sent','received','inserted']) requireCount(closed[key], last?.[key] ?? 0);
    requireCount(closed.sealed, closed.sent);
    assert(closed.inserted <= closed.received && (released || closed.inserted===0), 'retired insertions');
    if (generation===0) assert(closed.received===0 && closed.sealed===0, 'unexpected media');
}

export function requireCount(n, lower = 0) {
    assert(Number.isSafeInteger(n) && n >= lower, 'missing or invalid count');
}

export function verifyEndpoint(scenario, steps) {
    const live = scenario === 'cold' || scenario === 'warm';
    const {ready, accepted, denied, joining, refused, input, progress, closed} = steps;
    assert(['cold','warm','denied','replacement'].includes(scenario));
    assert(Object.keys(steps).every(key=>/^(ready|accepted|denied|joining|refused|input|progress|closed|stage-([0-9]|10))$/.test(key)),
        'unexpected observation');
    assert.equal(ready.permission, scenario !== 'denied');
    assert.equal(accepted.off, true);
    assert.equal(closed.off, true);
    assert.equal(closed.reason, live ? 'hungUp' : 'canceled', 'terminal action');
    for (const [key,sample] of Object.entries(steps)) {
        onlyFields(sample, checkpointFields[key] ?? stageFields);
        requireCount(sample.ms);
    }
    const stages = Object.keys(steps).filter(k=>k.startsWith('stage-')).sort((a,b)=>a.slice(6)-b.slice(6));
    let time = ready.ms;
    for (const step of [accepted, ...(scenario === 'denied' ? [denied] : [joining]),
        ...stages.map(k=>steps[k]),
        ...(live ? [input,progress] : scenario === 'replacement' ? [refused] : []), closed]) {
        assert(step && step.ms >= time, 'missing or out-of-order checkpoint');
        time = step.ms;
    }
    let last, previousSetup;
    for (const key of stages) {
        const sample = steps[key];
        const phase = Number(key.slice(6));
        assert(Number.isInteger(phase) && phase >= 0 && phase <= 10 && scenario !== 'denied', 'unexpected stage');
        assert.equal(sample.generation, 1, 'generation');
        const released = phase === 10;
        assert.equal(sample.capture, released, 'capture barrier');
        assert.equal(sample.system, released, 'input barrier');
        assert.equal(typeof sample.render,'boolean','renderer state');
        if (!released) {
            previousSetup = sample;
            assert.equal(sample.render, false, 'render barrier');
            assert.equal(sample.inserted, 0, 'early insertion');
        }
        for (const k of ['sent','received','probes','inserted']) {
            requireCount(sample[k]);
            assert(!last || sample[k] >= last[k], 'counter regression');
        }
        if (phase >= 5) assert(sample.sent >= 2 && sample.probes >= 2, 'probe boundary');
        last = sample;
    }
    if (!live) {
        assert(!input && !progress && !steps['stage-10'], 'unexpected input');
        if (scenario === 'denied') assert(denied.off === true && !joining && !refused, 'permission');
        else assert(scenario === 'replacement' && !denied && refused && joining &&
            stages.some(key=>Number(key.slice(6)) >= 5), 'replacement after probes');
        verifyRetirement(closed,scenario==='denied'?0:1,false,last);
        return;
    }
    assert(!denied && !refused && steps['stage-10'], 'release');
    assert(previousSetup, 'missing setup observation');
    assert.equal(input.permission, true, 'permission');
    requireCount(input.probeSends, 2);
    requireCount(input.probeReceives, 2);
    assert.equal(input.confirmed, true, 'authenticated receipt');
    assert.equal(input.sealed, input.probeSends, 'probe drain');
    requireCount(input.cutoffReceived, input.probeReceives);
    assert(input.beforeCapture === false && input.beforeSystem === false && input.beforeRender === false &&
        input.beforeInserted === 0, 'input before confirmation');
    assert(last.probes >= input.probeReceives && previousSetup.sent <= input.probeSends &&
        previousSetup.probes <= input.probeReceives && previousSetup.received <= input.cutoffReceived,
        'probe boundary');
    requireCount(input.sent, input.probeSends);
    requireCount(input.received, input.cutoffReceived);
    requireCount(input.inserted);
    for (const counter of ['sent','received','inserted']) {
        assert.equal(input[counter], steps['stage-10'][counter], 'release counters');
    }
    requireCount(progress.sent, input.sent + 2);
    requireCount(progress.inserted, input.inserted + 2);
    requireCount(progress.received, Math.max(progress.inserted, input.received + 2));
    assert.equal(progress.render, true, 'renderer admission');
    assert.equal(progress.monitored, true, 'authenticated monitoring');
    assert(progress.inputRoute === true && progress.outputRoute === true, 'system audio route');
    assert(progress.ms - input.ms < 4000, 'startup deadline');
    verifyRetirement(closed,1,true,progress);
}

export function verifyRun(result) {
    onlyFields(result, 'scenario clients provider requests ended clean completed restart replacement bootToLaunchMs launchToCallMs');
    const {scenario, clients, provider, requests, restart, replacement, clean} = result;
    onlyFields(provider, 'open issue closed rooms participants');
    onlyFields(requests, 'state directory changes call approve challenge approvalRecord token presence relayPull relayPush hangup');
    for (const value of Object.values(requests)) requireCount(value);
    assert(Array.isArray(clients));
    for (const client of clients) onlyFields(client, 'tokens grants renewals');
    assert(['cold','warm','replacement','denied'].includes(scenario));
    assert.equal(restart, scenario === 'cold');
    requireCount(result.launchToCallMs);
    assert.deepEqual(Object.keys(result.bootToLaunchMs).sort(), restart ? ['A','B'] : [], 'boot boundary');
    for (const value of Object.values(result.bootToLaunchMs)) requireCount(value);
    assert.equal(replacement, scenario === 'replacement');
    assert.equal(result.completed, true, 'hosted executions');
    assert.equal(result.ended, true, 'app-initiated shutdown');
    assert.equal(clean, true, 'service shutdown');
    assert(requests.hangup === 1 || (replacement && requests.hangup === 2), 'client End');
    assert.equal(requests.call, 1);
    assert.equal(requests.approve, 2);
    assert.equal(requests.challenge, 2);
    assert.equal(requests.approvalRecord, 4);
    assert(requests.relayPull >= 2 && requests.relayPush >= 2);
    assert.equal(clients.length, 2);
    const allowed = scenario !== 'denied';
    assert.equal(requests.token ?? 0, allowed ? 2 : 0);
    assert.equal(requests.presence ?? 0, allowed ? 2 : 0);
    for (const side of clients) {
        requireCount(side.grants);
        assert.equal(side.tokens, allowed ? 1 : 0, 'token continuity');
        assert.equal(side.renewals, 0, 'unmonitored renewal');
        if (scenario === 'warm' || scenario === 'cold') assert.equal(side.grants, 3, 'missing fresh decision');
    }
    if (replacement) {
        assert(clients.every(c=>c.grants >= 1 && c.grants <= 2) && clients.some(c=>c.grants === 2),
            'replacement before release');
    } else if (!allowed) assert(clients.every(c=>c.grants === 0), 'unauthorized grant');
    assert(requests.directory >= 2 && requests.state >= Math.max(2, clients[0].grants + clients[1].grants),
        'missing service reads');
    assert.equal(provider.rooms, allowed ? 1 : 0, 'room continuity');
    assert.equal(provider.participants, allowed ? 2 : 0, 'participant continuity');
    requireCount(provider.open, provider.rooms);
    assert(provider.open <= provider.issue, 'unexpected room open');
    assert.equal(provider.issue, allowed ? replacement ? 3 : 2 : 0);
    assert.equal(provider.closed, allowed ? 1 : 0, 'room closure');
}

export function verifyFiles(dir) {
    const result = JSON.parse(readFileSync(join(dir,'outcome.json'),'utf8'));
    verifyRun(result);
    return verifyHosted(dir,result,(_,steps)=>verifyEndpoint(result.scenario,steps));
}

export function verifyHosted(dir, result, verifySide) {
    const data = name=>JSON.parse(readFileSync(join(dir,name),'utf8'));
    const files = readdirSync(dir);
    const root = basename(dirname(resolve(dir)));
    assert(basename(dir).startsWith(result.scenario+'-'), 'scenario directory');
    for (const name of files) {
        assert(name === 'outcome.json' || (name==='removed.json' && result.scenario==='refusal') ||
            /^[AB](?:\.(?:log|boot|xcresult)|-[\w-]+\.json)$/.test(name),
            'unexpected evidence');
    }
    const closed = {};
    for (const label of ['A','B']) {
        // The Xcode runner can succeed with zero matching methods. Require
        // the hosted check itself and both independent boot completions.
        const output = readFileSync(join(dir,label+'.log'),'utf8');
        assert(output.includes('TEST EXECUTE SUCCEEDED') &&
            output.includes("testInitialAudioOnInstalledSimulator]' passed"), 'hosted execution');
        const boot = label+'.boot';
        assert.equal(files.includes(boot), result.restart, 'boot evidence');
        if (result.restart) {
            const log = readFileSync(join(dir,boot),'utf8');
            assert(log.startsWith('Monitoring boot status for SecureCom-'+root+'-sim'+label+' (') &&
                log.includes('Booting device...') && log.includes('isTerminal=YES') &&
                log.trimEnd().endsWith('Finished'), 'boot evidence');
        }
        const steps = Object.create(null);
        for (const name of files) {
            if (name.startsWith(label+'-') && name.endsWith('.json')) steps[name.slice(2,-5)] = data(name);
        }
        verifySide(label,steps);
        closed[label] = steps.closed;
    }
    // The last progress sample can precede retirement. Compare each final
    // receive count with its peer's final sends. Untimed tails stay recorded.
    assert(closed.A.received <= closed.B.sent, 'receive surplus at A');
    assert(closed.B.received <= closed.A.sent, 'receive surplus at B');
    return result.scenario;
}

if (process.argv[1] && import.meta.url===pathToFileURL(process.argv[1]).href) {
    assert(process.argv.length > 2);
    for (const dir of process.argv.slice(2)) console.log('Verified',verifyFiles(dir));
}
