// Use structured runner summaries. A successful process alone can mean
// that a filter matched nothing, or that a file was entirely skipped.
import assert from 'node:assert/strict';
import {relative} from 'node:path';
import {pipeline} from 'node:stream/promises';
import {run} from 'node:test';
import {spec} from 'node:test/reporters';

const peer = {
    'scripts/peer-tls-relay.test.mjs': 6,
    'scripts/peer-tls-service.test.mjs': 9,
};
const baseline = {
    'Backend/test.mjs': 31,
    'Backend/service-v3.test.mjs': 38,
    'DiagnosticsCollector/runtime.test.mjs': 7,
    'scripts/phone-readiness.test.mjs': 3,
    'scripts/release-acceptance.test.mjs': 24,
    'scripts/synthetic-audio.test.mjs': 4,
    'scripts/diagnostic-score.test.mjs': 1,
    'scripts/diagnostic-attempt.test.mjs': 12,
    'scripts/initial-audio.test.mjs': 8,
    'scripts/monitor-audio.test.mjs': 11,
    'ProtectedMediaHarness/Mandatory/markers.test.mjs': 6,
    'ProtectedMediaHarness/Mandatory/receipts.test.mjs': 17,
    'ProtectedMediaHarness/Integrated/ledger.test.mjs': 46,
    ...peer,
};

async function group(name, expected, testNamePatterns) {
    const files = Object.keys(expected);
    const total = Object.values(expected).reduce((a,b)=>a+b,0);
    console.log(`Running ${name} (${total} tests)`);
    const tests = run({files, isolation:'process', testNamePatterns});
    const summaries = [];
    tests.on('test:summary', summary=>summaries.push(summary));
    await pipeline(tests, new spec(), process.stdout, {end:false});
    const results = new Map();
    for (const summary of summaries) {
        const key = summary.file ? relative(process.cwd(),summary.file) : name;
        assert(!results.has(key), 'Duplicate test summary for '+key);
        results.set(key,summary);
    }
    for (const [key,count] of [...Object.entries(expected), [name,total]]) {
        assert(results.has(key), 'Missing test summary for '+key);
        const {success,counts} = results.get(key);
        assert(success && counts.tests===count && counts.passed===count &&
            counts.failed===0 && counts.cancelled===0 && counts.skipped===0 && counts.todo===0,
            `${key} expected ${count} passing tests, received ${JSON.stringify(counts)}`);
        results.delete(key);
    }
    assert.deepEqual([...results.keys()],[], 'Unexpected test summaries');
}

process.env.SC_TEST_SUITE='0001';
await group('Backend, diagnostics and media',baseline);
process.env.SC_TEST_SUITE='0002';
await group('Signed SFrame profile',peer);
delete process.env.SC_TEST_SUITE;
// Do not start the collector's opt-in simulator or live service cases.
await group('Offline collector',{'DiagnosticsCollector/test.mjs':14},
    /Mac observations|pause cannot|Live windows|observer shares|rejoin time|performance rows|CPU windows|standard launch uses|retired simulator builds|installed Debug sessions|ready crossing|screen quality|recovery order/);
