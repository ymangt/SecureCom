import assert from 'node:assert/strict';

// Expected identities come from the original phone exports, never a reviewer's output.
export function approvalStarts(events) {
    return ['A','B'].flatMap(source => events
        .filter(e => e.source === source && e.kind === 'send' && e.route === 'approve')
        .map(e => source + '/' + e.epoch.slice(0, 10) + '/' + e.seq));
}

export function requireCoverage(attempts, phones, starts, expectedPhones) {
    assert.ok(starts.length && new Set(starts).size === starts.length, 'Missing or ambiguous expected attempts');
    assert.deepEqual(attempts.map(x => x.start), starts, 'Missing, repeated or substituted approval attempts');
    assert.deepEqual([...phones].sort(), expectedPhones, 'Incomplete or repeated phone coverage');
}
