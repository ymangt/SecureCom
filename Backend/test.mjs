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

async function fixture(t, overrides = {}, withoutECDSA) {
    const directory = mkdtempSync(join(tmpdir(), 'securecom-'));
    const { server, shutdown, handle } = createService({ directory, ...overrides });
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
    async function request(route, body, session, inspect) {
        const headers = { 'Content-Type': 'application/json' };
        if (session) headers.Authorization = `Bearer ${session}`;
        const response = await fetch(`${url}${route}`, { method: 'POST', headers, body: JSON.stringify(body) });
        assert.equal(response.headers.get('Cache-Control'), 'no-store');
        inspect?.(response.headers);
        const result = await response.json();
        if (!response.ok) throw Object.assign(new Error(result.error), { status: response.status });
        return result;
    }
    for (const user of ['John', 'Mark']) {
        const mlDsa = generateKeyPairSync('ml-dsa-65');
        const ecdsa = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
        keys[user] = { mlDsa, ecdsa };
        const mlDsaPublicKey = mlDsa.publicKey.export({ format: 'der', type: 'spki' }).subarray(-1952).toString('base64');
        const ecdsaEnrolled = user !== withoutECDSA;
        const ecdsaPublicKey = ecdsaEnrolled ? ecdsa.publicKey.export({ format: 'der', type: 'spki' }).toString('base64') : undefined;
        const session = randomBytes(32).toString('hex');
        const registration = { user, code: codes[user], mlDsaPublicKey, ecdsaPublicKey, session };
        const other = user === 'John' ? 'Mark' : 'John';
        await assert.rejects(request('/register', { ...registration, code: codes[other] }), /invalid/);
        await assert.rejects(request('/register', { ...registration, mlDsaPublicKey: undefined }), /ML-DSA-65 public key required/);
        assert.deepEqual(await request('/register', registration), { session, ecdsaEnrolled });
        // A network retry can recover the same enrollment. The original setup code cannot
        // enroll an installation with a different session, even with the same public key.
        assert.deepEqual(await request('/register', { ...registration, ecdsaPublicKey: undefined }), { session, ecdsaEnrolled });
        await assert.rejects(request('/register', { ...registration, session: '0'.repeat(64) }), /already used/);
        registrations[user] = session;
    }
    return {
        shutdown, handle,
        invoke: (user, route, body = {}, inspect) => request(route, body, registrations[user], inspect),
        approval: (user, challenge) => {
            const payload = Buffer.from(challenge.payload);
            return {
                challengeID: challenge.challengeID,
                mlDsaSignature: sign(null, payload, keys[user].mlDsa.privateKey).toString('base64'),
                ecdsaSignature: sign('sha256', payload, keys[user].ecdsa.privateKey).toString('base64'),
            };
        },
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
    const { invoke, approval } = await fixture(t, {
        now: () => clock, ttl: 100,
        media: {
            open: async () => { opened++; },
            issue: tokens.issue,
            end: async () => { ended++; return { room: 'confirmed', removals: [] }; },
        },
    }, 'Mark');
    let previous;
    const missingApproval = { status: 403, message: 'Both approvals required' };
    for (const caller of ['John', 'Mark']) {
        const { callID } = await invoke(caller, '/call');
        const body = { callID };
        const roomsOpenedBeforeCall = opened;
        if (previous) await assert.rejects(invoke('John', '/approve', previous), /no longer active/);
        await assert.rejects(invoke('John', '/token', body), missingApproval);
        const wrong = await invoke('John', '/challenge', body);
        const correct = approval('John', wrong);
        const badRequired = { ...body, ...correct, mlDsaSignature: approval('Mark', wrong).mlDsaSignature };
        await assert.rejects(invoke('John', '/approve', badRequired), /ML-DSA-65 signature rejected/);
        assert.deepEqual((await invoke('Mark', '/state')).results.John, { mlDsa: 'invalid', ecdsa: 'verified' });
        await assert.rejects(invoke('Mark', '/token', body), missingApproval);
        await assert.rejects(invoke('John', '/approve', { ...body, ...correct }), /Replay rejected/);

        const missing = await invoke('John', '/challenge', body);
        await assert.rejects(invoke('John', '/approve', { ...body, ...approval('John', missing), mlDsaSignature: undefined }),
            /ML-DSA-65 signature rejected/);
        assert.deepEqual((await invoke('Mark', '/state')).results.John, { mlDsa: 'missing', ecdsa: 'verified' });

        const expired = await invoke('John', '/challenge', body);
        clock += 101;
        assert.deepEqual((await invoke('Mark', '/state')).results.John, { mlDsa: 'expired', ecdsa: 'notChecked' });
        await assert.rejects(invoke('John', '/approve', { ...body, ...approval('John', expired) }), /expired/);
        for (const user of ['John', 'Mark']) {
            const challenge = await invoke(user, '/challenge', body);
            const other = user === 'John' ? 'Mark' : 'John';
            await assert.rejects(invoke(other, '/approve', { ...body, ...approval(other, challenge) }), /Unknown challenge/);
            const signed = { ...body, ...approval(user, challenge) };
            signed.ecdsaSignature = user === 'John' ? approval(other, challenge).ecdsaSignature : undefined;
            const verified = await invoke(user, '/approve', signed, headers => {
                assert.match(headers.get('Server-Timing'), /^mldsa65;dur=\d+\.\d{3}/);
            });
            assert.deepEqual(verified.results[user], { mlDsa: 'verified', ecdsa: user === 'John' ? 'invalid' : 'unavailable' });
            assert.deepEqual((await invoke(other, '/state')).results[user], verified.results[user]);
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
    const { invoke, approval } = await fixture(t);
    const scenarios = [
        { caller: 'John', actor: 'John', approved: [], reason: 'canceled' },
        { caller: 'Mark', actor: 'Mark', approved: ['Mark'], reason: 'canceled' },
        { caller: 'Mark', actor: 'John', approved: ['Mark'], reason: 'declined' },
        { caller: 'John', actor: 'Mark', approved: ['Mark'], reason: 'withdrew' },
        { caller: 'John', actor: 'Mark', approved: ['John', 'Mark'], reason: 'canceled' },
    ];
    for (const { caller, actor, approved, reason } of scenarios) {
        const peer = actor === 'John' ? 'Mark' : 'John';
        const started = await invoke(caller, '/call');
        const { callID } = started;
        assert.equal(started.initiator, caller);
        assert.deepEqual(started.results, {
            John: { mlDsa: 'pending', ecdsa: 'pending' }, Mark: { mlDsa: 'pending', ecdsa: 'pending' },
        });
        assert.equal((await invoke(peer, '/state')).initiator, caller);
        const signed = {};
        for (const user of ['John', 'Mark']) {
            const challenge = await invoke(user, '/challenge', { callID });
            signed[user] = { callID, ...approval(user, challenge) };
            if (approved.includes(user)) {
                const result = await invoke(user, '/approve', signed[user]);
                assert.deepEqual(result.results[user], { mlDsa: 'verified', ecdsa: 'verified' });
            }
        }
        const body = { callID, action: 'cancel' };
        const termination = { by: actor, reason };
        const ended = await invoke(actor, '/hangup', body);
        assert.deepEqual(ended.termination, termination);
        assert.equal(ended.ended, true);
        assert.equal(ended.roomAccess, false);
        for (const user of approved) {
            assert.deepEqual(ended.results[user], { mlDsa: 'verified', ecdsa: 'verified' });
        }
        assert.deepEqual(await invoke(peer, '/state'), ended);
        assert.deepEqual(await invoke(peer, '/hangup', body), ended);
        for (const user of ['John', 'Mark']) {
            await assert.rejects(invoke(user, '/token', { callID }), /no longer active/);
            await assert.rejects(invoke(user, '/challenge', { callID }), /no longer active/);
            await assert.rejects(invoke(user, '/approve', signed[user]), /no longer active/);
        }
    }
});

test('canceling during room creation closes the room and withholds the token', async t => {
    let startOpen, finishOpen;
    const started = new Promise(resolve => { startOpen = resolve; });
    let closed = false;
    const { invoke, approval } = await fixture(t, {
        media: {
            open: () => new Promise(resolve => { finishOpen = resolve; startOpen(); }),
            issue: () => assert.fail('Issued a token after hang-up'),
            end: () => { closed = true; return { room: 'confirmed', removals: [] }; },
        },
    });
    const { callID } = await invoke('John', '/call');
    for (const user of ['John', 'Mark']) {
        const challenge = await invoke(user, '/challenge', { callID });
        await invoke(user, '/approve', { callID, ...approval(user, challenge) });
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
        assert.equal((await invoke('John', '/state')).roomClosurePending, true);
    } finally {
        finishOpen();
    }
    const [, ended] = await Promise.all([token, cancel]);
    assert.deepEqual(ended.termination, { by: 'Mark', reason: 'canceled' });
    assert.equal(ended.roomClosurePending, false);
    assert.equal((await invoke('John', '/state')).roomClosurePending, false);
    assert.equal(closed, true);
});

test('an unmatched approval expires and the next call requires fresh approvals', async t => {
    let clock = 1_000;
    const { invoke, approval } = await fixture(t, { now: () => clock, approvalWindow: 100 });
    const original = await invoke('John', '/call');
    const first = { callID: original.callID };
    const john = await invoke('John', '/challenge', first);
    await invoke('John', '/approve', { ...first, ...approval('John', john) });

    clock += 100;
    await assert.rejects(invoke('Mark', '/token', first), /no longer active/);
    const expired = await invoke('Mark', '/state');
    assert.equal(expired.ended, true);
    assert.equal(expired.roomAccess, false);
    assert.deepEqual(expired.termination, { reason: 'approvalExpired' });

    const next = await invoke('Mark', '/call');
    assert.notEqual(next.callID, original.callID);
    assert.equal(next.roomAccess, false);
    assert.equal(next.results.John.mlDsa, 'pending');
    assert.equal(next.results.Mark.mlDsa, 'pending');
    const body = { callID: next.callID };
    for (const user of ['John', 'Mark']) {
        const challenge = await invoke(user, '/challenge', body);
        await invoke(user, '/approve', { ...body, ...approval(user, challenge) });
    }
    clock += 100;
    assert.equal((await invoke('John', '/state')).roomAccess, true);
});

test('room cleanup can finish after a new call starts', { timeout: 3_000 }, async t => {
    const nextCallStarted = Promise.withResolvers();
    const closed = Promise.withResolvers();
    const cleanupCalls = [];
    const { invoke, approval } = await fixture(t, {
        cleanupRetryDelay: 15,
        media: {
            open: async () => {},
            issue: async () => ({ token: 'test-room-credential' }),
            end: async callID => {
                cleanupCalls.push(callID);
                if (cleanupCalls.length === 1) throw new Error('Simulated temporary audio-service failure');
                await nextCallStarted.promise;
                closed.resolve(callID);
                return { room: 'confirmed', removals: [] };
            },
        },
    });
    const { callID } = await invoke('John', '/call');
    const body = { callID };
    for (const user of ['John', 'Mark']) {
        const challenge = await invoke(user, '/challenge', body);
        await invoke(user, '/approve', { ...body, ...approval(user, challenge) });
    }
    await invoke('John', '/token', body);
    await assert.rejects(invoke('John', '/hangup', body), /did not confirm room closure/);
    const ended = await invoke('Mark', '/state');
    assert.equal(ended.ended, true);
    assert.equal(ended.roomAccess, false);
    assert.equal(ended.roomClosurePending, true);
    await assert.rejects(invoke('Mark', '/token', body), /no longer active/);

    const next = await invoke('Mark', '/call');
    nextCallStarted.resolve();
    assert.notEqual(next.callID, callID);
    assert.equal(next.roomAccess, false);
    assert.equal(await closed.promise, callID);
    assert.deepEqual(cleanupCalls, [callID, callID]);
    assert.equal((await invoke('Mark', '/state')).roomClosurePending, undefined);
    await assert.rejects(invoke('Mark', '/token', body), /no longer active/);
});

async function openApprovedCall({ invoke, approval }) {
    const { callID } = await invoke('John', '/call');
    for (const person of ['John', 'Mark']) {
        const challenge = await invoke(person, '/challenge', { callID });
        await invoke(person, '/approve', { callID, ...approval(person, challenge) });
    }
    await invoke('John', '/token', { callID });
    return { callID };
}

function controlledMedia(roomService) {
    return {
        ...createMedia({ url: 'wss://example.test', cloud: true,
            roomService: { createRoom: async () => {}, ...roomService } }),
        issue: async () => ({ token: 'test-only' }),
    };
}

const absent = () => { throw Object.assign(new Error('absent'), { code: 'not_found' }); };

test('partial removal does not block deletion and retries only the failed identity', { timeout: 3000 }, async t => {
    const attempts = [], deletions = [], events = [];
    const retry = Promise.withResolvers();
    const complete = Promise.withResolvers();
    t.after(() => retry.resolve());
    const media = controlledMedia({
        async removeParticipant(room, identity, { revokeTokenTs }) {
            assert.equal(typeof revokeTokenTs, 'bigint');
            attempts.push({ room, identity });
            if (attempts.length === 2) throw new Error('private provider detail');
            if (attempts.length === 3) await retry.promise;
        },
        async deleteRoom(room) {
            deletions.push(room);
            if (deletions.length > 1) absent();
        },
    });
    const service = await fixture(t, {
        media, cleanupRetryDelay: 10, reportCleanup(event) {
            events.push(event);
            if (event.status === 'complete') complete.resolve();
        },
    });
    const body = await openApprovedCall(service);
    const ended = await service.invoke('John', '/hangup', body);
    assert.equal(ended.roomAccess, false);
    assert.equal(ended.roomClosurePending, false);
    assert.equal(ended.participantRemovalPending, true);
    await assert.rejects(service.invoke('Mark', '/token', body), /no longer active/);
    assert.equal(events[0].removed, 1);
    assert.equal(events[0].removalPending, 1);
    assert.equal(events[0].status, 'pending');
    const next = await service.invoke('Mark', '/call');
    retry.resolve();
    await complete.promise;
    const name = 'securecom-' + body.callID;
    assert.deepEqual(deletions, [name, name]);
    assert.equal(attempts.length, 3);
    assert.deepEqual(attempts[2], attempts[1]);
    assert.notEqual(attempts[0].identity, attempts[1].identity);
    assert.equal(events[1].room, 'absent');
    assert.equal(events[1].cleanup, events[0].cleanup);
    assert.deepEqual(await service.invoke('John', '/state'), next);
    for (const value of [body.callID, ...attempts.map(entry => entry.identity), 'private provider detail']) {
        assert.equal(JSON.stringify(events).includes(value), false);
    }
});

test('absent participants and room are reported distinctly without another retry', async t => {
    const events = [];
    const service = await fixture(t, {
        media: controlledMedia({ removeParticipant: absent, deleteRoom: absent }),
        reportCleanup: event => events.push(event),
    });
    const body = await openApprovedCall(service);
    const ended = await service.invoke('Mark', '/hangup', body);
    assert.equal(ended.roomClosurePending, false);
    assert.equal(ended.participantRemovalPending, undefined);
    await service.invoke('John', '/hangup', body);
    assert.equal(events.length, 1);
    assert.equal(events[0].room, 'absent');
    assert.equal(events[0].absent, 2);
    assert.equal(events[0].removed, 0);
    assert.equal(events[0].status, 'complete');
});

test('failed deletion backs off to a cap and recovers without repeating removals', { timeout: 3000 }, async t => {
    const events = [];
    const done = Promise.withResolvers();
    let removals = 0, deletions = 0;
    const service = await fixture(t, {
        media: controlledMedia({
            removeParticipant() { removals++; },
            deleteRoom() { if (++deletions <= 4) throw new Error('failure'); },
        }),
        cleanupRetryDelay: 10, cleanupMaxDelay: 25,
        reportCleanup(event) {
            events.push(event);
            if (event.status === 'complete') done.resolve();
        },
    });
    const body = await openApprovedCall(service);
    await assert.rejects(service.invoke('Mark', '/hangup', body), { status: 502 });
    assert.equal((await service.invoke('John', '/state')).roomClosurePending, true);
    await done.promise;
    assert.deepEqual(events.map(e => e.retryMs), [10, 20, 25, 25, undefined]);
    assert.equal(removals, 2);
    assert.equal(deletions, 5);
    assert.equal((await service.invoke('John', '/state')).roomClosurePending, false);
});

test('slow cleanup returns pending status and shutdown drains old and active calls', { timeout: 3000 }, async t => {
    const release = Promise.withResolvers();
    const rooms = [];
    const service = await fixture(t, {
        media: controlledMedia({
            removeParticipant() {},
            async deleteRoom(room) {
                rooms.push(room);
                await release.promise;
            },
        }),
        cleanupResponseWait: 10,
    });
    const first = await openApprovedCall(service);
    const ended = await service.invoke('John', '/hangup', first);
    assert.equal(ended.ended, true);
    assert.equal(ended.roomClosurePending, true);
    assert.equal(ended.roomAccess, false);
    const second = await openApprovedCall(service);
    const drain = service.shutdown(1000);
    assert.equal(drain, service.shutdown(1000));
    await assert.rejects(service.handle('/register', {}), { status: 503 });
    release.resolve();
    assert.equal(await drain, true);
    assert.deepEqual(rooms, [first, second].map(({ callID }) => 'securecom-' + callID));
});

test('shutdown expedites pending retries and stops waiting at the deadline', { timeout: 3000 }, async t => {
    const events = [];
    let attempts = 0;
    const service = await fixture(t, {
        media: controlledMedia({
            removeParticipant() {},
            deleteRoom() {
                if (++attempts === 1) throw new Error('failure');
                return new Promise(() => {});
            },
        }),
        cleanupRetryDelay: 30_000, reportCleanup: event => events.push(event),
    });
    const body = await openApprovedCall(service);
    await assert.rejects(service.invoke('John', '/hangup', body), { status: 502 });
    assert.equal(await service.shutdown(30), false);
    assert.equal(attempts, 2);
    assert.deepEqual(events.at(-1), { status: 'incomplete', pending: 1 });
});
