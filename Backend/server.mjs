import http from 'node:http';
import https from 'node:https';
import { randomBytes, randomUUID, createPublicKey, verify, createHash } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync, existsSync, renameSync } from 'node:fs';
import { join } from 'node:path';

const participants = ['John', 'Mark'];
const random = () => randomBytes(32).toString('base64url');
const hash = value => createHash('sha256').update(value).digest('hex');

function fail(status, message) {
    throw Object.assign(new Error(message), { status });
}

function writePrivate(path, value) {
    const temporary = `${path}.${randomUUID()}.tmp`;
    writeFileSync(temporary, JSON.stringify(value, null, 2) + '\n', { mode: 0o600, flag: 'wx' });
    renameSync(temporary, path);
}

export function createService({ directory, now = Date.now, ttl = 60_000, media, tls }) {
    mkdirSync(directory, { recursive: true, mode: 0o700 });
    const path = join(directory, 'state.json');
    let state;
    if (existsSync(path)) {
        state = JSON.parse(readFileSync(path, 'utf8'));
    } else {
        const codes = Object.fromEntries(participants.map(user => [user, random()]));
        state = { users: Object.fromEntries(participants.map(user => [user, { codeHash: hash(codes[user]) }])) };
        writePrivate(join(directory, 'setup-codes.json'), codes);
        writePrivate(path, state);
    }

    let call;
    function view(current = call) {
        if (!current) return { results: {}, roomAccess: false, ended: false };
        const results = { ...current.results };
        if (!current.ended) {
            for (const user of participants) {
                const challenge = current.challenges[user];
                if (challenge && !challenge.used && now() >= challenge.expires) results[user] = 'Expired';
            }
        }
        return {
            callID: current.id,
            initiator: current.initiator,
            ended: current.ended,
            termination: current.termination,
            results,
            roomAccess: !current.ended && participants.every(user => results[user] === 'Verified'),
        };
    }

    async function endCall(current, user, action) {
        if (action !== undefined && action !== 'cancel' && action !== 'hangup') {
            fail(400, 'Invalid call end action');
        }
        if (!current.ended) {
            const { roomAccess } = view(current);
            let reason = 'canceled';
            if (roomAccess && current.mediaRequested && action !== 'cancel') {
                reason = 'hungUp';
            } else if (!roomAccess && user !== current.initiator) {
                reason = current.results[user] === 'Verified' ? 'withdrew' : 'declined';
            }
            current.termination = { by: user, reason };
            current.ended = true;
        }
        if (media && current.mediaRequested) {
            const closing = current.closing ??= (async () => {
                await current.room?.catch(() => {});
                await media.end(current.id, Object.values(current.identities));
            })();
            try { await closing; }
            catch {
                if (current.closing === closing) current.closing = undefined;
                fail(502, 'Call ended. Audio server did not confirm room closure.');
            }
        }
        return view(current);
    }

    function register(body) {
        if (!participants.includes(body.user)) fail(403, 'Setup code invalid or already used');
        const user = state.users[body.user];
        const providedSession = typeof body.session === 'string' && /^[a-f0-9]{64}$/.test(body.session)
            ? body.session : undefined;
        if (user.publicKey && providedSession && user.sessionHash === hash(providedSession)
            && user.publicKey === body.publicKey) {
            return { session: providedSession };
        }
        if (user.publicKey || typeof body.code !== 'string' || hash(body.code) !== user.codeHash) {
            fail(403, 'Setup code invalid or already used');
        }
        let key;
        try {
            key = createPublicKey({ key: Buffer.from(body.publicKey, 'base64'), format: 'der', type: 'spki' });
        } catch {
            fail(400, 'Invalid public key');
        }
        if (key.asymmetricKeyType !== 'ec' || key.asymmetricKeyDetails.namedCurve !== 'prime256v1') fail(400, 'P-256 required');
        const publicKey = key.export({ format: 'der', type: 'spki' }).toString('base64');
        if (participants.some(person => state.users[person].publicKey === publicKey)) {
            fail(409, 'This key is already registered to an installation');
        }
        const session = providedSession ?? random();
        const updated = { users: { ...state.users, [body.user]: { publicKey, sessionHash: hash(session) } } };
        writePrivate(path, updated);
        state = updated;
        return { session };
    }

    async function handle(route, body, authorization) {
        if (route === '/register') return register(body);
        const token = typeof authorization === 'string' ? /^Bearer ([\w-]+)$/.exec(authorization)?.[1] : undefined;
        const user = token && participants.find(person => state.users[person].sessionHash === hash(token));
        if (!user) fail(401, 'Installation not registered');
        if (route === '/state') return view();
        if (route === '/call') {
            if (call && !call.ended) fail(409, 'A call is already active');
            call = {
                id: randomUUID(), initiator: user, ended: false, results: { John: 'Pending', Mark: 'Pending' },
                challenges: {}, identities: Object.fromEntries(participants.map(person => [person, randomUUID()])),
            };
            return view();
        }
        const current = call;
        if (!current || body.callID !== current.id) fail(409, 'Call is no longer active');
        if (route === '/hangup') return endCall(current, user, body.action);
        if (current.ended) fail(409, 'Call is no longer active');
        if (route === '/challenge') {
            if (current.results[user] === 'Verified') fail(409, 'Already approved');
            const expires = now() + ttl;
            const id = randomUUID();
            const payload = `SecureCom approval v1\n${current.id}\n${user}\n${id}\n${expires}\n${random()}`;
            current.challenges[user] = { id, expires, payload, used: false };
            current.results[user] = 'Pending';
            return { challengeID: id, payload, expires };
        }
        if (route === '/approve') {
            const challenge = current.challenges[user];
            if (!challenge || challenge.id !== body.challengeID) fail(403, 'Unknown challenge');
            if (challenge.used) fail(403, 'Replay rejected');
            challenge.used = true;
            if (now() >= challenge.expires) {
                current.results[user] = 'Expired';
                fail(403, 'Challenge expired');
            }
            const key = createPublicKey({ key: Buffer.from(state.users[user].publicKey, 'base64'), format: 'der', type: 'spki' });
            let valid = false;
            try {
                valid = verify('sha256', Buffer.from(challenge.payload), key, Buffer.from(body.signature, 'base64'));
            } catch {
                // Malformed signatures consume their challenge as well.
            }
            current.results[user] = valid ? 'Verified' : 'Wrong key / invalid signature';
            if (!valid) fail(403, 'Signature rejected');
            return view();
        }
        if (route === '/token') {
            if (!view().roomAccess) fail(403, 'Both approvals required');
            if (!media) fail(503, 'Audio service not configured');
            let access;
            try {
                // Serialize room creation with hang-up. Re-create the room on a later retry
                // if LiveKit has removed it because it was empty.
                if (!current.room) {
                    current.room = Promise.resolve().then(() => media.open(current.id)).finally(() => {
                        current.room = undefined;
                    });
                }
                current.mediaRequested = true;
                await current.room;
                if (!current.ended) access = await media.issue(current.id, current.identities[user]);
            } catch {
                fail(503, 'Can’t reach the audio service. Try again.');
            }
            if (current.ended) fail(409, 'Call is no longer active');
            return access;
        }
        fail(404, 'Unknown endpoint');
    }

    async function respond(req, res) {
        res.setHeader('Content-Type', 'application/json');
        res.setHeader('Cache-Control', 'no-store');
        try {
            if (req.method !== 'POST') fail(405, 'POST required');
            const chunks = [];
            let size = 0;
            for await (const chunk of req) {
                size += chunk.length;
                if (size > 16_384) fail(413, 'Request too large');
                chunks.push(chunk);
            }
            let body;
            try { body = JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}'); }
            catch { fail(400, 'Invalid JSON'); }
            if (!body || typeof body !== 'object' || Array.isArray(body)) fail(400, 'Invalid request');
            res.end(JSON.stringify(await handle(req.url, body, req.headers.authorization)));
        } catch (error) {
            res.statusCode = error.status || 500;
            res.end(JSON.stringify({ error: error.status ? error.message : 'Service failure' }));
        }
    }

    return { server: tls ? https.createServer(tls, respond) : http.createServer(respond), handle };
}
