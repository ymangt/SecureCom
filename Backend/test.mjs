import { test } from 'node:test';
import assert from 'node:assert/strict';
import { generateKeyPairSync, randomBytes, randomInt, randomUUID, sign } from 'node:crypto';
import { request as httpsRequest } from 'node:https';
import { chmodSync, mkdirSync, writeFileSync, symlinkSync, mkdtempSync, readFileSync, rmSync, statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { once } from 'node:events';
import { TokenVerifier } from 'livekit-server-sdk';
import { phoneProfile, phoneAdmission, phoneAddresses, validOrigin } from './phone-policy.mjs';
import { identity as testTLS } from '../DiagnosticsCollector/collector.mjs';
import { createService } from './server.mjs';
import { managed } from './managed.mjs';
import { id, local, directory as secureDirectory } from '../DiagnosticsCollector/private.mjs';
import { createMedia } from './media.mjs';

test('phone profile binds one assigned private interface and checks private files before use', t => {
    const root = mkdtempSync(join(tmpdir(), 'sc-phone-'));
    t.after(() => rmSync(root, {recursive:true, force:true}));
    const bind = '192.168.10.5', approval = 'https://calls.example.test:8788', media = 'wss://audio.example.test';
    const addresses = phoneAddresses({en0:[bind,'172.16.0.1','172.32.0.1','10.0.0.9','0.0.0.0',
        '169.254.1.1','127.0.0.1','203.0.113.1'].map(address => ({family:'IPv4',address}))});
    assert.deepEqual(addresses,[bind,'172.16.0.1','10.0.0.9']);
    const write = (file, value) => writeFileSync(join(root,file),JSON.stringify(value),{mode:0o600});
    const sign = {url:media, apiKey:'example',apiSecret:'example'};
    write('livekit.json',sign);
    write('deployment.json',{bind,approval,media});
    write('https-key.pem','dummy');
    write('https-cert.pem','dummy');
    const read = () => phoneProfile(root,8788,{host:bind,approval},addresses);
    assert.equal(read().bind,bind);
    assert.equal(read().settings.url,media);
    assert.throws(() => phoneProfile(root,8788,undefined,[]));
    assert.throws(() => phoneProfile(root,8788,{host:'10.0.0.9',approval},addresses));
    assert.throws(() => phoneProfile(root,8788,{host:bind,approval:'https://other.test:8788'},addresses));
    assert.throws(() => phoneProfile(root,8789,undefined,addresses));
    for (const bad of ['wss://name@audio.test','ws://audio.test',media+'/room',media+'#',media+'?']) {
        assert.equal(validOrigin(bad,'wss'),false);
    }
    write('livekit.json',{...sign,url:media+'.other.test'});
    assert.throws(read);
    write('livekit.json',sign);
    mkdirSync(join(root,'approval-v2'),{mode:0o700});
    write('approval-v2/state.json',{});
    write('approval-v2/setup-codes.json',{});
    for (const file of ['','deployment.json','https-key.pem','https-cert.pem','livekit.json',
                        'approval-v2','approval-v2/state.json','approval-v2/setup-codes.json']) {
        const path = join(root,file), mode = statSync(path).mode & 0o777;
        chmodSync(path,mode | 0o040);
        assert.throws(read);
        chmodSync(path,mode);
        assert.equal(read().bind,bind);
    }
    const key = join(root,'https-key.pem');
    rmSync(key);
    symlinkSync(join(root,'https-cert.pem'),key);
    assert.throws(read);
});

test('phone budgets bound source churn and isolate state, hangup and long waits', () => {
    let now = 0;
    const allow = phoneAdmission(() => now);
    for (let i=0;i<64;i++) assert(allow('/state','source'+i));
    assert.equal(allow('/state','overflow'),false);
    for (let i=0;i<80;i++) assert(allow('/token','shared','John'));
    assert.equal(allow('/approve','shared','John'),false);
    assert(allow('/approve','shared','Mark'));
    for (const route of ['/state','/hangup','/presence','/changes']) {
        for (let i=0;i<80;i++) assert(allow(route,'shared','John'));
        assert.equal(allow(route,'shared','John'),false);
        assert(allow(route,'shared','Mark'));
    }
    now = 10_000;
    assert(allow('/state','overflow'));
    assert(allow('/presence','shared','John'));
    for (let i=0;i<32;i++) assert(allow('/register','a'+(i%4)));
    assert.equal(allow('/register','another'),false);
    assert(allow('/state','another','John'));
});

const v3 = {protocol:'sc3',suite:'0002'};
const mediaReply = () => ({url:'ws://127.0.0.1:7880',token:'test-only'});
const tokenRequest = () => ({...v3,presence:'v1',recovery:'v1',audioLease:'v2',requestID:randomUUID()});

async function admitted(predicate) {
    const limit = performance.now() + 3000;
    while (!predicate()) {
        assert.ok(performance.now() < limit, 'Timed out observing admission or cleanup');
        await new Promise(resolve=>setImmediate(resolve));
    }
}

test('phone HTTPS limits registration while enrolled state remains available', async t => {
    const root = secureDirectory(mkdtempSync(join(tmpdir(),'sc-phone-tls-')));
    const tls = testTLS(root,'127.0.0.1');
    const {server} = createService({directory:root,tls,
        profile:{approval:'https://calls.example.test:8788',media:'wss://audio.example.test'}});
    t.after(async () => {
        await new Promise(resolve => server.close(resolve));
        rmSync(root,{recursive:true,force:true});
    });
    assert.equal(server.maxConnections,48);
    assert.equal(server.headersTimeout,8000);
    assert.equal(server.requestTimeout,15000);
    assert.equal(server.timeout,0);
    server.listen(0,'127.0.0.1');
    await once(server,'listening');
    const post = (path,body,session) => new Promise((resolve,reject) => {
        const headers = {'Content-Type':'application/json'};
        if (session) headers.Authorization = 'Bearer '+session;
        const req = httpsRequest({host:'127.0.0.1',port:server.address().port,path,method:'POST',
            headers, ca:tls.cert,agent:false}, res => {
            res.resume();
            res.once('end',()=>resolve(res.statusCode));
        });
        req.on('error',reject);
        req.end(JSON.stringify(body));
    });
    const code = JSON.parse(readFileSync(join(root,'setup-codes.json'))).John;
    const key = generateKeyPairSync('ml-dsa-65').publicKey.export({format:'der',type:'spki'});
    const session = randomBytes(32).toString('hex');
    assert.equal(await post('/register',{user:'John',code,session,mlDsaPublicKey:key.subarray(-1952).toString('base64')}),200);
    for (let i=0;i<7;i++) assert.equal(await post('/register',{}),403);
    assert.equal(await post('/register',{},session),429);
    assert.equal(await post('/state',v3,session),200);
    assert.equal(await post('/state',{padding:'x'.repeat(16384)},session),413);
});

async function fixture(t, overrides = {}, withoutECDSA) {
    const directory = mkdtempSync(join(tmpdir(), 'securecom-'));
    const { server, shutdown, handle, diagnosticState, activity } = createService({ directory, ...overrides });
    t.after(async () => {
        await shutdown(1000);
        server.closeAllConnections();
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
        directory, shutdown, handle, url, registrations, diagnosticState, activity,
        invoke: (user, route, body = {}, inspect) => {
            const fields = route === '/token' ? tokenRequest() : route === '/challenge'
                ? {spki:generateKeyPairSync('ml-dsa-65').publicKey.export({format:'der',type:'spki'}).toString('base64')}
                : {};
            return request(route,{...v3,...fields,...body},registrations[user],inspect);
        },
        approval: (user, challenge) => {
            const payload = Buffer.from(challenge.payload);
            return {
                audioLease: 'v2', challengeID: challenge.challengeID,
                mlDsaSignature: sign(null, payload, keys[user].mlDsa.privateKey).toString('base64'),
                ecdsaSignature: sign('sha256', payload, keys[user].ecdsa.privateKey).toString('base64'),
            };
        },
    };
}

test('signed approvals gate microphone access and reject wrong key, expiry, and replay', async t => {
    const apiKey = 'test-api-key';
    const apiSecret = randomBytes(32).toString('hex');
    const rooms = [];
    const tokens = createMedia({ url: 'ws://127.0.0.1:7880', apiKey, apiSecret,
        roomService: { createRoom: async options => { rooms.push(options); } } });
    const verifier = new TokenVerifier(apiKey, apiSecret);
    let clock = 1000;
    let opened = 0;
    let ended = 0;
    const { invoke, approval } = await fixture(t, {
        now: () => clock,
        media: {
            open: async id => { opened++; await tokens.open(id); },
            issue: tokens.issue,
            end: async () => { ended++; return { room: 'confirmed', removals: [] }; },
        },
    }, 'Mark');
    let previous;
    const missingApproval = { status: 403, message: 'Both approvals required' };
    for (const caller of ['John', 'Mark']) {
        const { callID, descriptor } = await invoke(caller, '/call');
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
        clock += 60_001;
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

        const ids = [randomUUID(), randomUUID()];
        const access = await Promise.all(['John', 'Mark'].map((user, i) =>
            invoke(user, '/token', { ...body, requestID: ids[i] })));
        const claims = await Promise.all(access.map(item => verifier.verify(item.token)));
        // Separate HTTP requests may overlap in the provider or arrive in sequence.
        const requested = rooms.slice(roomsOpenedBeforeCall);
        assert.ok(requested.length === 1 || requested.length === 2);
        for (const options of requested)
            assert.deepEqual(options, { name: 'securecom-' + callID, maxParticipants: 2, emptyTimeout: 90 });
        assert.notEqual(claims[0].sub, claims[1].sub);
        for (const [i, claim] of claims.entries()) {
            assert.equal(claim.sub, i === 0 ? descriptor.participant1 : descriptor.participant2);
            assert.equal(access[i].participant, claim.sub);
            assert.equal(access[i].room, claim.video.room);
            assert.equal(access[i].callID, callID);
            assert.equal(access[i].requestID, ids[i]);
            assert.equal(access[i].url, 'ws://127.0.0.1:7880');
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
    assert.equal(original.approvalRemainingMs, undefined);
    const first = { callID: original.callID };
    const john = await invoke('John', '/challenge', first);
    assert.equal((await invoke('Mark', '/state')).approvalRemainingMs, undefined);
    await invoke('John', '/approve', { ...first, ...approval('John', john) });
    assert.equal((await invoke('John', '/state')).approvalRemainingMs, 100);
    clock += 99;
    assert.equal((await invoke('Mark', '/state')).approvalRemainingMs, 1);
    clock += 1;
    await assert.rejects(invoke('Mark', '/token', first), /no longer active/);
    const expired = await invoke('Mark', '/state');
    assert.equal(expired.ended, true);
    assert.equal(expired.roomAccess, false);
    assert.equal(expired.approvalRemainingMs, undefined);
    assert.deepEqual(expired.termination, { reason: 'approvalExpired' });

    const next = await invoke('Mark', '/call');
    assert.notEqual(next.callID, original.callID);
    assert.equal(next.approvalRemainingMs, undefined);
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
    assert.equal((await invoke('John', '/state')).approvalRemainingMs, undefined);
});

test('room cleanup can finish after a new call starts', { timeout: 3_000 }, async t => {
    const folder = mkdtempSync(join(tmpdir(),'sc-late-'));
    t.after(() => rmSync(folder, { recursive:true, force:true }));
    const log = capture(folder, randomID());
    const nextCallStarted = Promise.withResolvers();
    const closed = Promise.withResolvers();
    const cleanupCalls = [];
    const { invoke, approval } = await fixture(t, {
        diagnostics: log, cleanupRetryDelay: 15,
        media: {
            open: async () => {},
            issue: async () => ({ ...mediaReply(), token: 'test-room-credential' }),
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
    assert.ok(await log.close());
    const records = readFileSync(log.file,'utf8').trim().split('\n').map(JSON.parse);
    assert.deepEqual(records.filter(e => e.kind === 'cleanupResult').map(e => [e.call, e.attempt, e.reason]),
        [[log.call(callID), 1, 'failed'],[log.call(callID), 2, 'confirmed']]);
    assert.ok(records.findLast(e => e.kind === 'cleanupResult').seq > records.findLast(e => e.kind === 'created').seq);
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
        issue: mediaReply,
    };
}

const absent = () => { throw Object.assign(new Error('absent'), { code: 'not_found' }); };

test('phone cleanup requests a shared cutoff covering the removal second for both participants', async t => {
    // The adapter contract ends at the request. Only the provider can confirm enforcement.
    const second = 1_800_000_000;
    t.mock.timers.enable({ apis: ['Date'], now: second * 1000 + 999 });
    const requests = [];
    const media = controlledMedia({
        async removeParticipant(room, identity, options) {
            requests.push([room, identity, options.revokeTokenTs]);
            if (identity === 'A') {
                t.mock.timers.tick(1);
                absent();
            }
        },
        async deleteRoom(room) { requests.push([room]); },
    });
    const result = await media.end('fixture', ['A', 'B']);
    const cutoff = BigInt(second + 1);
    assert.deepEqual(requests, [
        ['securecom-fixture', 'A', cutoff],
        ['securecom-fixture', 'B', cutoff],
        ['securecom-fixture'],
    ]);
    assert.deepEqual(result, { removals: ['absent', 'confirmed'], room: 'confirmed' });
});

test('phone restart preserves enrollment but an idle backend cannot certify old provider cleanup', async t => {
    const rooms = new Set();
    const media = controlledMedia({
        async createRoom({name}) { rooms.add(name); },
        async removeParticipant() {},
        async deleteRoom(room) { rooms.delete(room); },
    });
    const original = await fixture(t, {media});
    const body = await openApprovedCall(original);
    // Model loss of process memory without killing any service. The new instance
    // reads only the disposable enrollment store and never opens a listener.
    const replacement = createService({directory: original.directory, media});
    try {
        for (const session of Object.values(original.registrations)) {
            const auth = 'Bearer ' + session;
            const state = await replacement.handle('/state', v3, auth);
            assert.equal(state.callID, undefined);
            assert.equal(state.roomAccess, false);
            await assert.rejects(replacement.handle('/token', {...tokenRequest(),...body}, auth), {status: 409});
        }
        assert.deepEqual(replacement.diagnosticState(), {count: 0, running: false, granted: false});
        assert.ok(rooms.has('securecom-' + body.callID));
    } finally {
        await replacement.shutdown();
        await original.shutdown();
    }
    assert.equal(rooms.size, 0);
});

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

import { capture, alias, randomID } from './diagnostics.mjs';
import { exchanges, valid } from './evidence.mjs';
import { approvalStarts, requireCoverage } from '../scripts/diagnostic-coverage.mjs';

test('diagnostic request aliases match the independent Swift and Node fixture', () => {
    assert.equal(alias('00112233445566778899aabbccddeeff', 'ffeeddccbbaa99887766554433221100'),
        '3c0eac5435221c47278d1c3a');
});

test('offline review requires the exact attempts and phone coverage even when authority is unknown', () => {
    const phones = ['A','B'];
    const sends = phones.map((source, i) => ({ source, epoch:'0123456789abcdef', seq:i+2,
        kind:'send', route:'approve' }));
    const starts = approvalStarts(sends);
    assert.deepEqual(starts, ['A/0123456789/2','B/0123456789/3']);
    const attempts = starts.map(start => ({ start, authority:'unknown' }));
    const check = (rows, sources = phones) => requireCoverage(rows, sources, starts, phones);
    check(attempts);
    for (const bad of [[], attempts.slice(1), [attempts[0], attempts[0]], attempts.toReversed(),
        [...attempts, attempts[1]], [attempts[0], { start:'B/0123456789/4' }]]) {
        assert.throws(() => check(bad), /approval attempts/);
    }
    for (const bad of [[], ['A'], ['A','A'], ['A','B','B']]) {
        assert.throws(() => check(attempts, bad), /phone coverage/);
    }
    assert.throws(() => requireCoverage([], [], [], []), /expected attempts/);
});

test('offline evidence distinguishes returned and lost accepted approvals from rejection', async t => {
    const dir = mkdtempSync(join(tmpdir(), 'sc-evidence-'));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    const run = randomID(), node = capture(dir, run), phone = capture(dir, run, 'A');
    const { invoke, approval, url, registrations } = await fixture(t, { diagnostics: node });
    const secrets = [registrations.John, 'FAKE-CODE-DO-NOT-LOG'];
    const cases = ['returned', 'lost', 'rejected'];
    const truth = [];
    while (cases.length) {
        const [outcome] = cases.splice(randomInt(cases.length), 1);
        const { callID } = await invoke('John', '/call');
        const challenge = await invoke('John', '/challenge', { callID });
        const proof = approval(outcome === 'rejected' ? 'Mark' : 'John', challenge);
        secrets.push(callID, challenge.payload, challenge.challengeID, proof.mlDsaSignature, proof.ecdsaSignature);
        const nonce = randomID(), context = { route: 'approve', req: alias(run, nonce), call: alias(run, callID) };
        const start = performance.now();
        phone.emit('send', context);
        if (outcome === 'lost') await new Promise(resolve => setTimeout(resolve, 45));
        const response = await fetch(url + '/approve', {
            method: 'POST', headers: { authorization: 'Bearer ' + registrations.John,
                'x-sc-observation': run + '.A.' + nonce, 'content-type':'application/json', 'x-unused':secrets[1] },
            body: JSON.stringify({ ...v3, callID, ...proof }),
        });
        // Drop at the transport adapter before the simulated consumer can see a response.
        if (outcome === 'lost') {
            await response.body.cancel();
            phone.emit('transport', { ...context, reason: 'timeout' });
        } else {
            await response.json();
            phone.emit('response', { ...context, status: response.status });
        }
        const elapsedMs = performance.now() - start;
        const verified = (await invoke('Mark','/state')).results.John.mlDsa;
        assert.equal(verified, outcome === 'rejected' ? 'invalid' : 'verified');
        truth.push({ authority: verified === 'verified' ? 'accepted' : 'rejected',
            client: outcome === 'lost' ? 'transport' : 'response', elapsedMs });
        await invoke('Mark','/hangup', { callID });
    }
    assert.ok(await phone.close());
    assert.ok(await node.close());
    const raw = [phone.file,node.file].map(path => readFileSync(path, 'utf8')).join('');
    for (const secret of secrets) assert.ok(!raw.includes(secret));
    const events = raw.trim().split('\n').map(JSON.parse);
    assert.ok(events.every(valid));
    const starts = approvalStarts(events);
    assert.equal(starts.length, truth.length);
    // The reviewer process receives only exported files. Keep fixture order, transport
    // actions, independent timer and peer state in this process until scoring.
    const review = (name, ...inputs) => {
        const out = join(dir,name);
        const run = spawnSync(process.execPath, [
            fileURLToPath(new URL('../scripts/diagnostics.mjs',import.meta.url)), out, ...inputs,
        ], { cwd:dir,env:{} });
        assert.equal(run.status,2); // Deliberately missing phone B.
        for (const path of ['analysis.json','summary.md','timeline.txt','manifest.json']) {
            const data = readFileSync(join(out,path),'utf8');
            for (const secret of secrets) assert.ok(!data.includes(secret));
        }
        const attempts = JSON.parse(readFileSync(join(out,'analysis.json'))).approvals;
        const { sources } = JSON.parse(readFileSync(join(out,'manifest.json')));
        requireCoverage(attempts, sources.map(x => x.source).filter(s => s !== 'N'), starts, ['A']);
        return attempts;
    };
    const results = review('review',phone.file,node.file);
    assert.equal(results.length,truth.length);
    for (const [i, result] of results.entries()) {
        assert.equal(result.authority,truth[i].authority);
        assert.equal(result.client,truth[i].client);
        assert.ok(Math.abs(result.elapsedMs-truth[i].elapsedMs)<5);
        if (result.client === 'transport') assert.ok(result.elapsedMs >= 40);
    }
    const withheld = review('withheld',phone.file);
    assert.deepEqual(withheld.map(x => x.authority), truth.map(() => 'unknown'));
    assert.ok(!exchanges(events.filter(e => e.source !== 'N'))[0].linked);
});

import { merge } from '../scripts/diagnostics.mjs';

test('offline calibration, custody, truncation, counter semantics and contradictions', () => {
    const run = randomID();
    const epoch = { A:randomID(), B:randomID(), N:randomID() };
    function stream(source, rows) {
        return rows.map(([ms,kind,fields],i) => JSON.stringify({
            v:1, run, source, epoch:epoch[source], seq:i+1, ms, wall:1700000000000 + ms, kind, ...fields,
        }) + '\n').join('');
    }
    const begin = [0,'begin',{build:'d'.repeat(64),os:'27.2',mode:'fixture'}];
    const end = [3000,'end',{drops:0}];
    const link = { route:'state', req:alias(run,randomID()) };
    const server = { ...link, op:2, label:'A', link:'linked' };
    const rows = [begin,[10,'send',link],[112,'response',{...link,status:200}],
        [200,'permission',{op:1,attempt:0,reason:'started'}],[201,'permission',{op:1,reason:'success'}],
        ...[[1,8],[1,8],[2,9],[2,2],[2,4]].map(([track,packets],i) =>
            [300+i*450,'incoming',{track,packets,sampleUs:1e6+i*1e6,op:1}]),end];
    const A = stream('A',rows), B = stream('B',[begin,end]);
    const N = stream('N',[begin,[511,'receipt',server],[513,'reply',{...server,status:200}],
        [514,'finish',{...server,status:200}],end]);
    const merged = merge([A,N,B]);
    assert.deepEqual(merged,merge([B,A,N]));
    assert.ok(merged.analysis.samples[0].low < 500 && merged.analysis.samples[0].high > 500);
    assert.match(merged.summary,/plateau/);
    assert.match(merged.summary,/replacement/);
    assert.match(merged.summary,/reset/);
    assert.doesNotMatch(merged.summary,/incomplete permission/);
    const damaged = merge([A.slice(0,-20),N]);
    assert.match(damaged.summary,/truncated/);
    assert.match(damaged.summary,/unclean/);
    assert.match(damaged.summary,/missing source B/);
    const jump = stream('A',[...rows.slice(0,-1),[2200,'scene',{reason:'background',wall:1700000009999}],
        [33000,'scene',{reason:'active',seq:15}]]);
    assert.match(merge([jump,N]).summary,/clock discontinuity/);
    assert.match(merge([jump,N]).summary,/sequence gap/);
    assert.ok(!merge([jump,N]).analysis.order.find(e => e.ref.endsWith('/15')).aligned);
    const duplicate = stream('N',[begin,[520,'receipt',server],end]).replaceAll(epoch.N, randomID());
    assert.equal(merge([A,N,duplicate]).analysis.samples.length,0);
    const after = { route:'state',req:alias(run,randomID()) };
    const later = { ...after,op:5,label:'A',link:'linked' };
    const two = stream('A',[...rows.slice(0,-1),[2400,'send',after],[2410,'response',{...after,status:200}],end]);
    const restarted = stream('N',[begin,[100,'receipt',later],[102,'reply',{...later,status:200}],
        [103,'finish',{...later,status:200}],end]).replaceAll(epoch.N,randomID());
    assert.match(merge([two,N,restarted]).summary,/conflicting clocks or restart/);
    const skew = stream('N',[begin,[511,'receipt',server],[513,'reply',{...server,status:200}],
        [514,'finish',{...server,status:200}],[2950,'receipt',later],[2951,'reply',{...later,status:200}],
        [2952,'finish',{...later,status:200}],end]);
    assert.match(merge([two,skew]).summary,/conflicting clocks/);
    const drift = skew.replaceAll('170000000295','170000000290').replace('"ms":2950','"ms":2901.4').replace('"ms":2951','"ms":2902.4').replace('"ms":2952','"ms":2903.4');
    const point = merge([two,drift]).analysis.order.find(e => e.ref.endsWith('/11') && e.ref.startsWith('A/'));
    assert.ok(point.aligned.low <= 2900.4 && point.aligned.high >= 2900.4);
    const markers = stream('A',[begin,[10,'marker',{mark:1}],[20,'marker',{mark:2}],end]);
    const ref = 'A/'+epoch.A.slice(0,10)+'/';
    const frames = [{ref:ref+'2',ptsMs:2,segment:1},{ref:ref+'3',ptsMs:14,segment:1}];
    const annotated = merge([markers],{frames,notes:[{ref:ref+'3',code:'silent'}]});
    assert.equal(annotated.analysis.offsets[1].residualMs,-2);
    assert.match(annotated.summary,/operator reported silent/);
    assert.equal(merge([A,N.replaceAll('"label":"A"','"label":"B"')]).analysis.samples.length,0);
    assert.throws(() => merge([A,A]));
    assert.throws(() => merge([A,B.replaceAll(run,randomID())]));
    assert.throws(() => merge([A.replace('"seq":1','"secret":"FAKE-SECRET","seq":1')]));
    assert.throws(() => merge([A.replace('"kind":"send"','"kind":"FAKE-SECRET"')]));
    assert.throws(() => merge([A],[{ref:'FAKE-SECRET',segment:1,ptsMs:0}]));
});

test('bad correlation metadata cannot override enrollment or trigger capture failure', async t => {
    const dir = mkdtempSync(join(tmpdir(),'sc-invalid-'));
    t.after(() => rmSync(dir, { recursive:true,force:true }));
    const log = capture(dir,randomID());
    const {url,registrations} = await fixture(t,{diagnostics:log});
    for (const value of ['FAKE-SECRET',randomID()+'.A.'+randomID(),log.run+'.B.'+randomID()]) {
        const send = authorization => fetch(url+'/state', {method:'POST',headers:{authorization,'x-sc-observation':value,'content-type':'application/json'},body:JSON.stringify(v3)});
        assert.equal((await send('Bearer '+registrations.John)).status,200);
        assert.equal((await send('Bearer FAKE-SECRET')).status,401);
    }
    assert.ok(await log.close());
    const raw = readFileSync(log.file,'utf8');
    assert.doesNotMatch(raw,/FAKE-SECRET/);
    // fixture registered both users, including rejected and idempotent retries.
    assert.doesNotMatch(raw,/"route":"register"|"kind":"binding"|"reason":"registration"/);
    assert.match(raw,/"link":"invalid"/);
    assert.match(raw,/"link":"mismatch"/);
    assert.match(merge([raw]).summary,/duplicate request link/);
    assert.throws(() => capture(join(dir,'nonexistent'),randomID()));
    const broken = capture(dir,randomID());
    broken.emit('unknown', { untrusted:'FAKE-SECRET' });
    assert.equal(await broken.close(),false);
});

test('managed capture and unauthenticated clock observations cannot advance approval expiry',async t=>{
    const root=secureDirectory(mkdtempSync(join(tmpdir(),'sc-clock-')));
    const socket=join(root,'approval.sock');
    let clock=1000;
    const diagnostics=managed(root,false,()=>({}));
    t.after(async()=>{ await diagnostics.close(); rmSync(root,{recursive:true,force:true}); });
    const {url,invoke,approval,registrations,diagnosticState}=await fixture(t,{now:()=>clock,approvalWindow:100,diagnostics});
    const run=id(),launch=id();
    const sample=(headers={})=>fetch(url+'/calibrate',{method:'POST',headers});
    const auth={authorization:'Bearer '+registrations.John};
    const {callID}=await invoke('John','/call');
    const challenge=await invoke('John','/challenge',{callID});
    await invoke('John','/approve',{callID,...approval('John',challenge)});
    clock+=101;
    assert.equal((await sample(auth)).status,404);
    const {epoch}=await local(socket,{action:'start',run,launch,until:Date.now()+60000,attach:true});
    assert.equal((await sample(auth)).status,404);
    assert.equal((await sample({'x-sc-observation':run+'.A.'+id()})).status,204);
    assert.equal(diagnosticState().running,true);
    assert.equal((await local(socket,{action:'stop',run,launch})).closed,true);
    assert.equal((await sample()).status,404);
    assert.equal((await invoke('Mark','/state')).termination.reason,'approvalExpired');
    const file=readFileSync(join(root,run,'node','N-'+epoch+'.ndjson'),'utf8');
    assert.ok(!file.includes(registrations.John));
    assert.deepEqual(file.trim().split('\n').map(x=>JSON.parse(x).kind),
        ['begin','profile','onset','receipt','reply','finish','cutoff','end']);
});

test('authenticated change waits wake across creation, approvals, hangup and shutdown', async t => {
    const { url, invoke, approval, registrations, shutdown, activity } = await fixture(t);
    let version;
    async function read() {
        const state = await invoke('Mark', '/state', {}, h => { version = h.get('x-sc-version'); });
        assert.ok(version);
        return state;
    }
    const wait = async (value = version, user = 'Mark') => {
        const response = await fetch(url+'/changes', {method:'POST', headers:{
            Authorization:'Bearer '+registrations[user], 'X-SC-Version':value
        }, signal:AbortSignal.timeout(2500)});
        assert.equal(await response.text(), '');
        return response.status;
    };
    assert.equal((await read()).roomAccess, false);
    assert.equal(await wait(version,'none'), 401);
    const initial = version;
    const held = async () => admitted(()=>activity().watchers===1);
    const ready = wait();
    await held();
    const { callID } = await invoke('John','/call');
    assert.equal(await ready, 204);
    assert.equal(await wait(initial), 204);
    for (const person of ['John','Mark']) {
        assert.equal((await read()).roomAccess,false);
        const wake = wait();
        await held();
        const challenge = await invoke(person,'/challenge',{ callID });
        await invoke(person,'/approve',{callID, ...approval(person,challenge)});
        assert.equal(await wake,204);
    }
    assert.equal((await read()).roomAccess,true);
    const ended = wait();
    await held();
    await invoke('John','/hangup',{callID});
    assert.equal(await ended,204);
    assert.equal((await read()).ended,true);
    const finish = wait();
    await held();
    await shutdown();
    assert.equal(await finish,503);
});

test('approval deadline wakes the other participant with authoritative expiry', async t => {
    const { url, invoke, approval, registrations, activity } = await fixture(t,{approvalWindow:500});
    const { callID } = await invoke('John','/call');
    const challenge = await invoke('John','/challenge',{callID});
    let version;
    await invoke('John','/approve',{callID,...approval('John',challenge)},h=>{version=h.get('x-sc-version');});
    const result = fetch(url+'/changes',{method:'POST',headers:{
        Authorization:'Bearer '+registrations.Mark, 'X-SC-Version':version
    },signal:AbortSignal.timeout(2000)});
    await admitted(()=>activity().watchers===1);
    assert.equal((await result).status,204);
    assert.equal((await invoke('Mark','/state')).termination.reason,'approvalExpired');
});

async function leasedCall(t, options) {
    const api = await fixture(t, options);
    const { callID } = await api.invoke('John', '/call');
    for (const person of ['John','Mark']) {
        const challenge = await api.invoke(person, '/challenge', {callID});
        await api.invoke(person, '/approve', {callID, ...api.approval(person, challenge)});
    }
    async function listen(john,mark) {
        const pending = [john,mark].map(({presenceID},i)=>fetch(api.url+'/presence',{method:'POST',
            headers:{authorization:'Bearer '+api.registrations[i ? 'Mark' : 'John'],'x-sc-presence':presenceID},
            signal:AbortSignal.timeout(5000)}));
        await admitted(()=>api.activity().presence===2);
        return async ()=>{
            for (const response of await Promise.all(pending)) assert.equal(response.status,409);
        };
    }
    return {...api, callID, listen};
}

test('audio lease protocol is mandatory for both approvals and token issuance', async t => {
    const {invoke, approval} = await fixture(t);
    const {callID} = await invoke('John','/call');
    for (const user of ['John','Mark']) {
        const proof = {callID,...approval(user,await invoke(user,'/challenge',{callID}))};
        for (const audioLease of [undefined,'v1']) {
            await assert.rejects(invoke(user,'/approve',{...proof,audioLease}), /upgrade required/);
            assert.equal((await invoke(user,'/state')).roomAccess,false);
        }
        await invoke(user,'/approve',proof);
    }
    for (const key of ['presence','recovery','audioLease']) {
        await assert.rejects(invoke('John','/token',{callID,[key]:undefined}), /upgrade required/);
    }
});

test('each phone renews only its own active audio and late state cannot revive the call', async t => {
    let clock = 0, closed = 0;
    const {invoke, callID, listen} = await leasedCall(t, {now:()=>1000+clock, reconnectWindow:35000,
        media:{ open:async()=>{}, issue:mediaReply, end:async()=>{ closed++; return {room:'confirmed'}; } }});
    const john = await invoke('John','/token',{callID});
    clock = 30000;
    await assert.rejects(invoke('Mark','/state',{callID,audioCall:callID}),{status:400});
    assert.equal((await invoke('Mark','/state',{callID})).audioLeaseRemainingMs,5000);
    const mark = await invoke('Mark','/token',{callID});
    const check = (user,session)=>invoke(user,'/state',{callID,audioCall:callID,audioSession:session.presenceID});
    const closedListeners = await listen(john,mark);
    const stale = await check('Mark',john);
    assert.equal(stale.audioSessionCurrent,false);
    assert.equal(stale.audioLeaseRenewed,false);
    const first = await check('John',john);
    assert.equal(first.audioSessionCurrent,true);
    assert.equal(first.audioLeaseRenewed,true);
    assert.equal(first.audioLeaseRemainingMs,5000);
    assert.equal((await check('Mark',mark)).audioLeaseRemainingMs,35000);
    clock = 64999;
    assert.equal((await check('John',john)).audioLeaseRemainingMs,1);
    await invoke('Mark','/state');
    await assert.rejects(invoke('Mark','/state',{callID,audioCall:randomUUID(),audioSession:mark.presenceID}),{status:400});
    await assert.rejects(invoke('Mark','/state',{callID:randomUUID(),audioSession:mark.presenceID}),{status:409});
    clock++;
    const ended = await check('Mark',mark);
    assert.equal(ended.audioLeaseRemainingMs,undefined);
    assert.equal(ended.termination.reason,'reconnectExpired');
    assert.equal(ended.roomAccess,false);
    await closedListeners();
    await assert.rejects(invoke('Mark','/token',{callID}),/no longer active/);
    const next = await invoke('Mark','/call');
    assert.notEqual(next.callID,callID);
    assert.equal(next.roomAccess,false);
    assert.equal(closed,1);
});

for (const offset of [-1,0,1]) {
    test(`recovery check-in at deadline ${offset} ms cannot bypass either lease`, async t=>{
        let clock=0;
        const {invoke,callID,listen}=await leasedCall(t,{now:()=>1000+clock,reconnectWindow:35000,
            media:{open:async()=>{},issue:mediaReply,end:async()=>({room:'confirmed'})}});
        const token=user=>invoke(user,'/token',{callID,presence:'v1',recovery:'v1'});
        const john=await token('John'), old=await token('Mark');
        clock=32000;
        const next=await token('Mark');
        const closedListeners=await listen(john,next);
        const confirm=(user,cred,id=next.recoveryID)=>invoke(user,'/state',
            {callID,audioCall:callID,audioSession:cred.presenceID,recoveryID:id});
        const pending=['John','Mark'];
        assert.deepEqual((await invoke('Mark','/state')).awaitingAudio,pending);
        assert.deepEqual((await confirm('Mark',old)).awaitingAudio,pending);
        assert.deepEqual((await confirm('Mark',john)).awaitingAudio,pending);
        assert.deepEqual((await confirm('Mark',next,randomUUID())).awaitingAudio,pending);
        assert.deepEqual((await confirm('John',john)).awaitingAudio,['Mark']);
        clock=35000+offset;
        const updated=await confirm('Mark',next);
        if (offset<0) {
            assert.deepEqual(updated.awaitingAudio,[]);
            clock=41000;
            assert.equal((await invoke('John','/state')).roomAccess,true);
            const again=await token('Mark');
            assert.notEqual(again.recoveryID,next.recoveryID);
            assert.deepEqual((await confirm('John',john)).awaitingAudio,pending);
            assert.deepEqual((await confirm('Mark',next,again.recoveryID)).awaitingAudio,pending);
            clock=67000; // Only a current John check-in could extend his own deadline.
        } else {
            assert.equal(updated.roomAccess,false);
        }
        assert.equal((await confirm('John',john)).termination.reason,'reconnectExpired');
        await closedListeners();
        await assert.rejects(token('Mark'),/no longer active/);
    });
}

test('abandoned audio expires without requests and no late token escapes', async t => {
    const entered = Promise.withResolvers(), pending = Promise.withResolvers(), expired = Promise.withResolvers();
    const {invoke,callID,diagnosticState,activity} = await leasedCall(t, {reconnectWindow:500,
        media:{open:async()=>{}, issue:()=>{ entered.resolve(); return pending.promise; },
            end:async()=>{ expired.resolve(); return {room:'confirmed'}; }}});
    const late = assert.rejects(invoke('John','/token',{callID}), /no longer active/);
    await entered.promise;
    assert.equal(activity().issuing,1);
    await expired.promise;
    assert.equal(diagnosticState().running,false);
    assert.equal(activity().issuing,0);
    pending.resolve(mediaReply());
    await late;
});

test('presence is token-scoped and loss wakes only a pause, without revoking or extending audio', async t=>{
    let clock = 0;
    const {url, invoke, registrations, callID, activity} = await leasedCall(t, {now:()=>1000+clock,
        media:{open:async()=>{}, issue:mediaReply,end:async()=>({room:'confirmed'})}});
    const {presenceID} = await invoke('Mark','/token',{callID,presence:'v1'});
    assert.ok(presenceID);
    const channel=(user,id,signal)=>fetch(url+'/presence',{method:'POST',headers:{
        Authorization:'Bearer '+registrations[user],'X-SC-Presence':id},signal});
    assert.equal((await channel('nobody',presenceID)).status,401);
    assert.equal((await channel('John',presenceID)).status,409);
    const first=new AbortController();
    const stream=channel('Mark',presenceID,first.signal).catch(e=>e.name);
    await admitted(()=>activity().presence===1);
    assert.equal((await channel('Mark',presenceID,AbortSignal.timeout(2000))).status,409);
    let version;
    const info=await invoke('John','/state',{},h=>{version=h.get('x-sc-version');});
    assert.ok(!info.missingAudio);
    const watch=fetch(url+'/changes',{method:'POST',headers:{
        Authorization:'Bearer '+registrations.John,'X-SC-Version':version},signal:AbortSignal.timeout(2500)});
    await admitted(()=>activity().watchers===1);
    clock=15000;
    first.abort();
    assert.equal(await stream,'AbortError');
    assert.equal((await watch).status,204);
    const lost=await invoke('John','/state');
    assert.deepEqual(lost.missingAudio,['Mark']);
    assert.equal(lost.roomAccess,true);
    const next=await invoke('Mark','/token',{callID,presence:'v1'});
    assert.notEqual(next.presenceID,presenceID);
    assert.equal((await channel('Mark',presenceID)).status,409);
    assert.deepEqual((await invoke('John','/state')).missingAudio,['Mark']);
    const active=channel('Mark',next.presenceID,AbortSignal.timeout(3000));
    await admitted(()=>activity().presence===1);
    assert.equal((await invoke('John','/state',{callID})).missingAudio,undefined);
    clock=35000;
    assert.equal((await invoke('John','/state')).termination.reason,'reconnectExpired');
    assert.equal((await active).status,409);
    assert.equal((await channel('Mark',next.presenceID)).status,409);
});

test('normal hangup closes outstanding presence without a signal in the next call',async t=>{
    const {url, invoke, registrations, callID, activity} = await leasedCall(t, {
        media:{open:async()=>{},issue:mediaReply,end:async()=>({room:'confirmed'})}});
    const {presenceID}=await invoke('John','/token',{callID,presence:'v1'});
    const hold=fetch(url+'/presence',{method:'POST',headers:{Authorization:'Bearer '+registrations.John,
        'X-SC-Presence':presenceID},signal:AbortSignal.timeout(2500)});
    await admitted(()=>activity().presence===1);
    await invoke('John','/hangup',{callID});
    assert.equal((await hold).status,409);
    await invoke('Mark','/call');
    assert.equal(activity().presence,0);
    const fresh=await invoke('Mark','/state');
    assert.equal(fresh.missingAudio,undefined);
    assert.equal(fresh.roomAccess,false);
});
