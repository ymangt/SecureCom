import { test } from 'node:test';
import assert from 'node:assert/strict';
import { generateKeyPairSync, randomBytes, sign } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync, statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { once } from 'node:events';
import { TokenVerifier } from 'livekit-server-sdk';
import { createService } from './server.mjs';
import { createMedia } from './media.mjs';

async function fixture(t, overrides = {}) {
    const directory = mkdtempSync(join(tmpdir(), 'securecom-'));
    const { server } = createService({ directory, ...overrides });
    t.after(async () => {
        await new Promise(resolve => server.close(resolve));
        rmSync(directory, { recursive: true, force: true });
    });
    server.listen(0, '127.0.0.1');
    await once(server, 'listening');

    const path = join(directory, 'setup-codes.json');
    const codes = JSON.parse(readFileSync(path, 'utf8'));
    assert.equal(statSync(path).mode & 0o777, 0o600);
    assert.notEqual(codes.John, codes.Mark);
    const keys = {}, registrations = {};
    const url = `http://127.0.0.1:${server.address().port}`;
    async function request(route, body, session) {
        const headers = { 'Content-Type': 'application/json' };
        if (session) headers.Authorization = `Bearer ${session}`;
        const response = await fetch(`${url}${route}`, { method: 'POST', headers, body: JSON.stringify(body) });
        assert.equal(response.headers.get('Cache-Control'), 'no-store');
        const result = await response.json();
        if (!response.ok) throw Object.assign(new Error(result.error), { status: response.status });
        return result;
    }
    for (const user of ['John', 'Mark']) {
        keys[user] = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
        const publicKey = keys[user].publicKey.export({ format: 'der', type: 'spki' }).toString('base64');
        const session = randomBytes(32).toString('hex');
        const registration = { user, code: codes[user], publicKey, session };
        const other = user === 'John' ? 'Mark' : 'John';
        await assert.rejects(request('/register', { ...registration, code: codes[other] }), /invalid/);
        assert.equal((await request('/register', registration)).session === session, true);
        // A network retry can recover the same enrollment. The original setup code cannot
        // enroll an installation with a different session, even with the same public key.
        assert.equal((await request('/register', registration)).session === session, true);
        await assert.rejects(request('/register', { ...registration, session: '0'.repeat(64) }), /already used/);
        registrations[user] = session;
    }
    return {
        invoke: (user, route, body = {}) => request(route, body, registrations[user]),
        signature: (user, challenge) => sign('sha256', Buffer.from(challenge.payload), keys[user].privateKey).toString('base64'),
    };
}

test('signed approvals gate microphone access and reject wrong key, expiry, and replay', async t => {
    const apiKey = 'test-api-key';
    const apiSecret = randomBytes(32).toString('hex');
    const tokens = createMedia({ url: 'ws://127.0.0.1:7880', apiKey, apiSecret });
    const verifier = new TokenVerifier(apiKey, apiSecret);
    let clock = 1000;
    let opened = 0;
    let ended = 0;
    const { invoke, signature } = await fixture(t, {
        now: () => clock, ttl: 100,
        media: {
            open: async () => { opened++; },
            issue: tokens.issue,
            end: async () => { ended++; },
        },
    });
    let previous;
    const missingApproval = { status: 403, message: 'Both approvals required' };
    for (const caller of ['John', 'Mark']) {
        const { callID } = await invoke(caller, '/call');
        const body = { callID };
        const roomsOpenedBeforeCall = opened;
        if (previous) await assert.rejects(invoke('John', '/approve', previous), /no longer active/);
        await assert.rejects(invoke('John', '/token', body), missingApproval);
        const approval = (user, challenge) => ({
            ...body, challengeID: challenge.challengeID, signature: signature(user, challenge),
        });
        const wrong = await invoke('John', '/challenge', body);
        await assert.rejects(invoke('John', '/approve', approval('Mark', wrong)), /Signature rejected/);
        assert.equal((await invoke('Mark', '/state')).results.John, 'Wrong key / invalid signature');
        await assert.rejects(invoke('John', '/approve', approval('John', wrong)), /Replay rejected/);

        const expired = await invoke('John', '/challenge', body);
        clock += 101;
        assert.equal((await invoke('Mark', '/state')).results.John, 'Expired');
        await assert.rejects(invoke('John', '/approve', approval('John', expired)), /expired/);
        for (const user of ['John', 'Mark']) {
            const challenge = await invoke(user, '/challenge', body);
            const other = user === 'John' ? 'Mark' : 'John';
            await assert.rejects(invoke(other, '/approve', approval(other, challenge)), /Unknown challenge/);
            const signed = approval(user, challenge);
            await invoke(user, '/approve', signed);
            await assert.rejects(invoke(user, '/approve', signed), /Replay rejected/);
            if (user === 'John') {
                await assert.rejects(invoke(user, '/token', body), missingApproval);
                assert.equal(opened, roomsOpenedBeforeCall);
            }
            previous = signed;
        }
        assert.equal((await invoke('John', '/state')).roomAccess, true);

        const access = await Promise.all(['John', 'Mark'].map(user => invoke(user, '/token', body)));
        const claims = await Promise.all(access.map(item => verifier.verify(item.token)));
        assert.notEqual(claims[0].sub, claims[1].sub);
        for (const claim of claims) {
            assert.equal(claim.exp - claim.nbf, 60);
            assert.deepEqual(claim.video, {
                room: `securecom-${callID}`, roomJoin: true, canSubscribe: true,
                canPublish: true, canPublishSources: ['microphone'], canPublishData: false,
            });
        }
        const termination = { by: caller, reason: 'hungUp' };
        const peer = caller === 'John' ? 'Mark' : 'John';
        assert.deepEqual((await invoke(caller, '/hangup', { ...body, action: 'hangup' })).termination, termination);
        assert.deepEqual((await invoke(peer, '/state')).termination, termination);
        assert.deepEqual((await invoke(peer, '/hangup', body)).termination, termination);
        assert.equal((await invoke('John', '/state')).roomAccess, false);
        await assert.rejects(invoke('Mark', '/token', body), /no longer active/);
    }
    assert.equal(opened >= 2 && opened <= 4, true);
    assert.equal(ended, 2);
    t.diagnostic('Room token denied with HTTP 403 before both approvals');
    t.diagnostic('Room token verified after both approvals: microphone only, 60-second lifetime');
});

test('ending a pending call records the authenticated actor and approval stage', async t => {
    const { invoke, signature } = await fixture(t);
    const scenarios = [
        { caller: 'John', actor: 'John', approved: [], reason: 'canceled' },
        { caller: 'Mark', actor: 'John', approved: ['Mark'], reason: 'declined' },
        { caller: 'John', actor: 'Mark', approved: ['Mark'], reason: 'withdrew' },
        { caller: 'John', actor: 'Mark', approved: ['John', 'Mark'], reason: 'canceled' },
    ];
    for (const { caller, actor, approved, reason } of scenarios) {
        const peer = actor === 'John' ? 'Mark' : 'John';
        const started = await invoke(caller, '/call');
        const { callID } = started;
        assert.equal(started.initiator, caller);
        assert.equal((await invoke(peer, '/state')).initiator, caller);
        for (const user of approved) {
            const challenge = await invoke(user, '/challenge', { callID });
            await invoke(user, '/approve', { callID, challengeID: challenge.challengeID, signature: signature(user, challenge) });
        }
        const body = { callID, action: 'cancel' };
        const termination = { by: actor, reason };
        const ended = await invoke(actor, '/hangup', body);
        assert.deepEqual(ended.termination, termination);
        assert.equal(ended.ended, true);
        assert.equal(ended.roomAccess, false);
        assert.deepEqual(await invoke(peer, '/state'), ended);
        assert.deepEqual(await invoke(peer, '/hangup', body), ended);
        await assert.rejects(invoke(peer, '/token', { callID }), /no longer active/);
        await assert.rejects(invoke(peer, '/challenge', { callID }), /no longer active/);
    }
});

test('canceling during room creation closes the room and withholds the token', async t => {
    let startOpen, finishOpen;
    const started = new Promise(resolve => { startOpen = resolve; });
    let closed = false;
    const { invoke, signature } = await fixture(t, {
        media: {
            open: () => new Promise(resolve => { finishOpen = resolve; startOpen(); }),
            issue: () => assert.fail('Issued a token after hang-up'),
            end: () => { closed = true; },
        },
    });
    const { callID } = await invoke('John', '/call');
    for (const user of ['John', 'Mark']) {
        const challenge = await invoke(user, '/challenge', { callID });
        await invoke(user, '/approve', { callID, challengeID: challenge.challengeID, signature: signature(user, challenge) });
    }
    const token = assert.rejects(invoke('John', '/token', { callID }), /no longer active/);
    await started;
    const cancel = invoke('Mark', '/hangup', { callID, action: 'cancel' });
    // Wait for the real HTTP handler to observe hang-up before unblocking the audio service.
    try {
        let ended = false;
        for (let attempt = 0; attempt < 20 && !ended; attempt++) {
            ended = (await invoke('John', '/state')).ended;
        }
        assert.equal(ended, true);
    } finally {
        finishOpen();
    }
    const [, ended] = await Promise.all([token, cancel]);
    assert.deepEqual(ended.termination, { by: 'Mark', reason: 'canceled' });
    assert.equal(closed, true);
});
