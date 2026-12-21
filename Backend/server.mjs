import { phoneAdmission, phoneTransport } from './phone-policy.mjs';
import http from 'node:http';
import https from 'node:https';
import { randomBytes, randomUUID, createPublicKey, verify, createHash } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync, existsSync, renameSync } from 'node:fs';
import { join } from 'node:path';

const participants = ['John', 'Mark'];
const random = () => randomBytes(32).toString('base64url');
const hash = value => createHash('sha256').update(value).digest('hex');
const pendingApproval = { mlDsa: 'pending', ecdsa: 'pending' };
const expiredApproval = { mlDsa: 'expired', ecdsa: 'notChecked' };
// RFC 9881 SPKI for a 1,952-byte raw ML-DSA-65 key, with absent parameters.
const mlDsaSpkiPrefix = Buffer.from('308207b2300b0609608648016503040312038207a100', 'hex');

function mlDsaKey(value) {
    if (typeof value !== 'string') fail(400, 'ML-DSA-65 public key required');
    const raw = Buffer.from(value, 'base64');
    if (raw.length !== 1952 || raw.toString('base64') !== value) fail(400, 'Invalid ML-DSA-65 public key');
    return createPublicKey({ key: Buffer.concat([mlDsaSpkiPrefix, raw]), format: 'der', type: 'spki' });
}

function ecdsaKey(value) {
    if (typeof value !== 'string' || value.length > 128) fail(400, 'Invalid ECDSA public key');
    let key;
    try { key = createPublicKey({ key: Buffer.from(value, 'base64'), format: 'der', type: 'spki' }); }
    catch { fail(400, 'Invalid ECDSA public key'); }
    if (key.asymmetricKeyType !== 'ec' || key.asymmetricKeyDetails.namedCurve !== 'prime256v1') {
        fail(400, 'P-256 ECDSA public key required');
    }
    return key;
}

function signatureResult(algorithm, key, payload, value, timings, metric, absent) {
    if (value === undefined || !key) return absent;
    if (typeof value !== 'string') return 'invalid';
    const started = performance.now();
    try {
        const signature = Buffer.from(value, 'base64');
        if (signature.toString('base64') !== value) return 'invalid';
        return verify(algorithm, payload, key, signature) ? 'verified' : 'invalid';
    } catch {
        return 'invalid';
    } finally {
        timings.push(`${metric};dur=${(performance.now() - started).toFixed(3)}`);
    }
}

function fail(status, message) {
    throw Object.assign(new Error(message), { status });
}

function writePrivate(path, value) {
    const temporary = `${path}.${randomUUID()}.tmp`;
    writeFileSync(temporary, JSON.stringify(value, null, 2) + '\n', { mode: 0o600, flag: 'wx' });
    renameSync(temporary, path);
}

export function createService({ directory, now = Date.now, ttl = 60_000, approvalWindow = 60_000,
                                reconnectWindow = 35_000, cleanupRetryDelay = 1_000, cleanupMaxDelay = 30_000,
                                cleanupResponseWait = 1_500, reportCleanup = () => {}, media, tls, diagnostics }) {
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

    // The cursor is only an invalidation hint. State, including permission to
    // publish, always comes from a separate authenticated snapshot.
    let cursor = randomUUID();
    const versions = new WeakMap();
    const watchers = new Map();
    // Separate, per-token presence connections survive ordinary change waits
    // and UI inactivity. Losing one is a reason to park the other mic, never
    // a grant, lease renewal, or proof that the user deliberately hung up.
    const presence = new Map();
    function retirePresence(user) {
        const entry = presence.get(user);
        if (!entry) return;
        presence.delete(user);
        clearTimeout(entry.grace);
        entry.finish?.(409);
    }
    function listenPresence(req, res, user) {
        const link = presence.get(user);
        if (stopping || !user || req.method !== 'POST' || req.headers['transfer-encoding']
            || Number(req.headers['content-length'] ?? 0) !== 0) {
            return res.writeHead(stopping ? 503 : !user ? 401 : 400).end();
        }
        if (!link || req.headers['x-sc-presence'] !== link.id || link.call !== call ||
            call.ended || !approvedByBoth(call) || link.finish) return res.writeHead(409).end();

        clearTimeout(link.grace);
        if (call.missing.delete(user)) invalidate();
        const lost = () => {
            if (presence.get(user) !== link || stopping || link.call !== call || call.ended || link.finish) return;
            call.missing.add(user);
            diagnostics?.emit('presence', {slot:slot(user), reason:'interrupted', call:owner(call)});
            invalidate();
        };
        const closed = () => finish(0);
        const finish = status => {
            if (link.finish !== finish) return;
            clearTimeout(timer);
            res.off('close',closed);
            link.finish = undefined;
            if (status && !res.destroyed) res.writeHead(status).end();
            if (presence.get(user) !== link) return;
            // Normal rotation allows a new request. A lost socket needs
            // only a brief grace for a concurrent hangup or replacement.
            link.grace = setTimeout(lost,status===204 ? 1500 : 150);
            link.grace.unref();
        };
        const timer = setTimeout(()=>finish(204),24000);
        timer.unref();
        link.finish = finish;
        res.once('close',closed);
    }
    function invalidate() {
        if (call?.ended) for (const user of participants) retirePresence(user);
        cursor = randomUUID();
        for (const finish of [...watchers.values()]) finish(204);
    }
    function authenticate(authorization) {
        const token = typeof authorization === 'string' ? /^Bearer ([\w-]+)$/.exec(authorization)?.[1] : undefined;
        if (!token) return;
        const fingerprint = hash(token);
        return participants.find(person => {
            const enrolled = state.users[person];
            return enrolled.mlDsaPublicKey && enrolled.sessionHash === fingerprint;
        });
    }
    function watch(req, res, user) {
        // One bounded wait per installation. No credentials in the URL or payload.
        if (stopping || !user || req.method !== 'POST' || req.headers['transfer-encoding']
            || Number(req.headers['content-length'] ?? 0) !== 0) {
            res.writeHead(stopping ? 503 : !user ? 401 : 400).end();
            return;
        }
        if (req.headers['x-sc-version'] !== cursor) {
            res.writeHead(204, {'X-SC-Wake':'change'}).end();
            return;
        }
        watchers.get(user)?.(409);
        const finish = (status, wake='change') => {
            clearTimeout(timer);
            watchers.delete(user);
            res.off('close', closed);
            if (status && !res.destroyed) res.writeHead(status,status===204 ? {'X-SC-Wake':wake} : {}).end();
        };
        const closed = () => finish(0);
        const timer = setTimeout(() => finish(204,'heartbeat'), 7000);
        timer.unref();
        watchers.set(user, finish);
        res.once('close', closed);
    }

    // Wake waiters at the earliest deadline. The ordinary request handler
    // still enforces expiry, including when there are no connected clients.
    let expiry;
    function rescheduleExpiry() {
        clearTimeout(expiry);
        if (stopping || !call || call.ended) return;
        if (approvedByBoth(call)) {
            if (!call.leases) return;
            expiry = setTimeout(() => {
                expireAudio(call, diagnostics?.emit.bind(diagnostics));
                rescheduleExpiry();
            }, Math.max(1, Math.min(...Object.values(call.leases)) - now()));
            expiry.unref();
            return;
        }
        const deadlines = Object.values(call.challenges).filter(c => !c.used).map(c => c.expires);
        if (call.approvalDeadline != null) deadlines.push(call.approvalDeadline);
        const time = now();
        const next = Math.min(...deadlines.filter(d => d > time));
        if (!Number.isFinite(next)) return;
        expiry = setTimeout(() => {
            invalidate();
            rescheduleExpiry();
        }, next - time);
        expiry.unref();
    }
    const slot = user => user === 'John' ? 1 : 2;
    const owner = current => diagnostics?.call(current.id);
    function mediaEvent(current, kind, fields = {}) {
        if (diagnostics) diagnostics.emit(kind, { call: owner(current), attempt: current.attempt, ...fields });
    }

    function approvedByBoth(current) {
        return participants.every(user => current.results[user].mlDsa === 'verified');
    }

    // Each authenticated participant renews only its own active audio session.
    // A stale client, a /changes waiter or a freshly reopened UI cannot extend it.
    function expireAudio(current, event) {
        if (!current?.leases || current.ended || now() < Math.min(...Object.values(current.leases))) return;
        current.ended = true;
        current.termination = { reason: 'reconnectExpired' };
        invalidate();
        clearTimeout(expiry);
        event?.('revoked', { call: owner(current), termination: 'reconnectExpired' });
        if (current.mediaRequested) void closeRoom(current);
    }

    function expirePendingCall(current, event) {
        if (current && !current.ended && current.approvalDeadline !== undefined
            && now() >= current.approvalDeadline && !approvedByBoth(current)) {
            current.ended = true;
            current.termination = { reason: 'approvalExpired' };
            invalidate();
            rescheduleExpiry();
            event?.('revoked', { call: owner(current), termination: 'approvalExpired' });
        }
    }

    function view(current = call) {
        const result = snapshot(current);
        // Associate the version at read time, before the async response can race a mutation.
        versions.set(result, cursor);
        return result;
    }

    function snapshot(current) {
        if (!current) return { results: {}, roomAccess: false, ended: false };
        const results = { ...current.results };
        if (!current.ended) {
            for (const user of participants) {
                const challenge = current.challenges[user];
                if (challenge && !challenge.used && now() >= challenge.expires) results[user] = expiredApproval;
            }
        }
        return {
            callID: current.id,
            initiator: current.initiator,
            ended: current.ended,
            termination: current.termination,
            results,
            roomAccess: !current.ended && approvedByBoth(current),
            audioLeaseRemainingMs: !current.ended && current.leases
                ? Math.max(0, Math.min(...Object.values(current.leases)) - now()) : undefined,
            // Display only. Reading the remaining time never renews either deadline.
            approvalRemainingMs: !current.ended && current.approvalDeadline != null && !approvedByBoth(current)
                ? Math.max(0, current.approvalDeadline - now()) : undefined,
            // A recovery epoch is a correlation value only. The per-token
            // session remains private to its authenticated participant.
            ...(!current.ended && current.recovery ? {
                recoveryID: current.recovery.id,
                awaitingAudio: [...current.recovery.pending],
            } : {}),
            missingAudio: !current.ended && current.missing.size ? [...current.missing] : undefined,
            // Revocation is immediate. The media service may still be closing this room.
            participantRemovalPending: current.removalTargets?.length ? true : undefined,
            roomClosurePending: current.ended && current.mediaRequested ? !current.roomClosed : undefined,
        };
    }

    // Each entry owns the original call and room, even after a new call begins.
    const pending = new Set();
    let cleanupNumber = 0;
    let stopping = false;
    let shutdownTask;
    let drainFinished;
    let timedOut = false;

    function report(event) {
        // A diagnostics failure must not prevent retry or shutdown.
        try { reportCleanup(event); } catch { /* No provider details in logs. */ }
    }

    function closeRoom(current) {
        if (current.closing) return current.closing;
        if (current.cleanupRetry) return Promise.resolve(false);
        pending.add(current);
        current.cleanupNumber ??= ++cleanupNumber;
        current.attempt = (current.attempt ?? 0) + 1;
        mediaEvent(current, 'cleanupStart');
        current.closing = (async () => {
            await current.room?.catch(() => {});
            const targets = current.removalTargets ?? Object.values(current.identities);
            let result;
            try {
                mediaEvent(current, 'cleanupProvider');
                result = await media.end(current.id, targets, diagnostics && ((kind, outcome, index) => {
                    const fields = { reason: outcome };
                    if (index !== undefined) fields.slot = slot(participants.find(p => current.identities[p] === targets[index]));
                    mediaEvent(current, kind, fields);
                }));
            } catch {
                // Provider exception details can include credentials and room identifiers.
                result = { room: 'failed', removals: [] };
            }
            const removals = result?.removals ?? [];
            if (removals.length) {
                current.removalTargets = targets.filter((_, i) => !['confirmed', 'absent'].includes(removals[i]));
            }
            const room = ['confirmed', 'absent'].includes(result?.room) ? result.room : 'failed';
            current.roomClosed = room !== 'failed';
            const complete = current.roomClosed && !current.removalTargets?.length;
            const retryMs = Math.min(cleanupMaxDelay, cleanupRetryDelay * 2 ** Math.min(current.attempt - 1, 30));
            mediaEvent(current, 'cleanupResult', {
                reason: room, removal: Boolean(current.removalTargets?.length), closure: !current.roomClosed,
                count: current.removalTargets?.length ?? 0, retryMs: complete || timedOut ? 0 : retryMs,
            });
            if (current === call) invalidate();
            if (timedOut) return false;
            if (complete) {
                pending.delete(current);
                if (pending.size === 0) drainFinished?.();
            } else {
                current.closing = undefined;
                current.cleanupRetry = setTimeout(() => {
                    current.cleanupRetry = undefined;
                    void closeRoom(current);
                }, retryMs);
                current.cleanupRetry.unref();
            }
            report({
                cleanup: current.cleanupNumber, attempt: current.attempt, room,
                removed: removals.filter(value => value === 'confirmed').length,
                absent: removals.filter(value => value === 'absent').length,
                removalPending: current.removalTargets?.length ?? 0,
                status: complete ? 'complete' : 'pending', retryMs: complete ? undefined : retryMs,
            });
            return complete;
        })();
        return current.closing;
    }

    // Stop admission synchronously. Give an active room and previously failed
    // cleanups the same finite grace period, including any in-flight room open.
    function shutdown(timeoutMs = 12_000) {
        if (shutdownTask) return shutdownTask;
        stopping = true;
        for (const user of participants) retirePresence(user);
        clearTimeout(expiry);
        for (const finish of [...watchers.values()]) finish(503);
        diagnostics?.emit('shutdown', { count: pending.size, durationMs: timeoutMs });
        server.close();
        if (call) {
            if (!call.ended) diagnostics?.emit('revoked', { call: owner(call), reason: 'shutdown' });
            call.ended = true;
            if (call.mediaRequested && !call.roomClosed) pending.add(call);
        }
        shutdownTask = new Promise(resolve => {
            if (!pending.size) return resolve(true);
            const deadline = setTimeout(() => {
                timedOut = true;
                for (const current of pending) clearTimeout(current.cleanupRetry);
                report({ status: 'incomplete', pending: pending.size });
                resolve(false);
            }, timeoutMs);
            drainFinished = () => {
                clearTimeout(deadline);
                resolve(true);
            };
            for (const current of pending) {
                clearTimeout(current.cleanupRetry);
                current.cleanupRetry = undefined;
                void closeRoom(current);
            }
        });
        return shutdownTask;
    }

    async function endCall(current, user, action, event) {
        if (action !== undefined && action !== 'cancel' && action !== 'hangup') {
            fail(400, 'Invalid call end action');
        }
        if (!current.ended) {
            const { roomAccess } = view(current);
            let reason = 'canceled';
            if (roomAccess && current.mediaRequested && action !== 'cancel') {
                reason = 'hungUp';
            } else if (!roomAccess && user !== current.initiator) {
                reason = current.results[user].mlDsa === 'verified' ? 'withdrew' : 'declined';
            }
            current.termination = { by: user, reason };
            current.ended = true;
            event?.('revoked', { call: owner(current), termination: reason });
            invalidate();
            rescheduleExpiry();
        }
        if (media && current.mediaRequested) {
            // A slow provider cannot hold the client past its request budget.
            // Polling reports the eventual outcome after a pending response.
            let timer;
            try {
                const result = await Promise.race([
                    closeRoom(current),
                    new Promise(resolve => { timer = setTimeout(resolve, cleanupResponseWait); }),
                ]);
                event?.('cleanupWait', { call: owner(current), reason: result === undefined ? 'timeout' : result ? 'confirmed' : 'pending' });
                if (result === false && !current.roomClosed) {
                    fail(502, 'Call ended. Audio server did not confirm room closure.');
                }
            } finally {
                clearTimeout(timer);
            }
        }
        return view(current);
    }

    function register(body, event) {
        if (!participants.includes(body.user)) fail(403, 'Setup code invalid or already used');
        const user = state.users[body.user];
        const providedSession = typeof body.session === 'string' && /^[a-f0-9]{64}$/.test(body.session)
            ? body.session : undefined;
        if (user.mlDsaPublicKey && providedSession && user.sessionHash === hash(providedSession)
            && user.mlDsaPublicKey === body.mlDsaPublicKey) {
            event?.('binding', { reason: 'restored', slot: slot(body.user) });
            return { session: providedSession, ecdsaEnrolled: Boolean(user.ecdsaPublicKey) };
        }
        if (user.mlDsaPublicKey || typeof body.code !== 'string' || hash(body.code) !== user.codeHash) {
            fail(403, 'Setup code invalid or already used');
        }
        const mlDsaPublicKey = body.mlDsaPublicKey;
        if (mlDsaKey(mlDsaPublicKey).asymmetricKeyType !== 'ml-dsa-65') fail(400, 'ML-DSA-65 public key required');
        const ecdsaPublicKey = body.ecdsaPublicKey === undefined ? undefined
            : ecdsaKey(body.ecdsaPublicKey).export({ format: 'der', type: 'spki' }).toString('base64');
        if (participants.some(person => state.users[person].mlDsaPublicKey === mlDsaPublicKey
            || (ecdsaPublicKey && state.users[person].ecdsaPublicKey === ecdsaPublicKey))) {
            fail(409, 'This key is already registered to an installation');
        }
        const session = providedSession ?? random();
        const updated = { users: { ...state.users, [body.user]: { mlDsaPublicKey, ecdsaPublicKey, sessionHash: hash(session) } } };
        writePrivate(path, updated);
        state = updated;
        event?.('binding', { reason: 'saved', slot: slot(body.user) });
        return { session, ecdsaEnrolled: Boolean(ecdsaPublicKey) };
    }

    function principal(route, authorization) {
        return route === '/register' || route === '/calibrate' ? undefined : authenticate(authorization);
    }
    function handle(route, body, authorization, timings = [], event) {
        return authorizedRequest(route, body, principal(route, authorization), timings, event);
    }
    async function authorizedRequest(route, body, user, timings, event) {
        if (stopping) fail(503, 'Service shutting down');
        if (route === '/calibrate') fail(404, 'Unknown endpoint');
        if (route === '/register') return register(body, event);
        if (!user) fail(401, 'Installation not registered');
        expirePendingCall(call, event);
        event?.('auth', { slot: slot(user) });
        expireAudio(call, event);
        if (route === '/state') {
            if (!call?.leases || call.ended || !body?.audioSession) return view();
            const link = presence.get(user);
            const recovery = call.recovery;
            const currentSession = link?.call === call && link.id === body.audioSession;
            const at = now();
            if (at >= Math.min(...Object.values(call.leases))) {
                expireAudio(call, event);
                return view();
            }
            // A read can confirm the session without renewing it. Only the
            // current publication can acknowledge the current recovery.
            const renew = currentSession && body.audioCall === call.id && !call.missing.has(user)
                && body.recoveryID === recovery?.id;
            if (renew) {
                call.leases[user] = at + reconnectWindow;
                rescheduleExpiry();
                if (recovery?.pending.delete(user)) {
                    event?.('audioRenewed', {slot: slot(user), call: owner(call)});
                    if (!recovery.pending.size) invalidate();
                }
            }
            return Object.assign(view(), {audioSessionCurrent: currentSession, audioLeaseRenewed: renew});
        }
        if (route === '/call') {
            if (call && !call.ended) fail(409, 'A call is already active');
            call = {
                id: randomUUID(), initiator: user, ended: false, results: { John: pendingApproval, Mark: pendingApproval },
                missing: new Set(), challenges: {}, identities: Object.fromEntries(participants.map(person => [person, randomUUID()])),
            };
            event?.('created', { call: owner(call), slot: slot(user) });
            invalidate();
            rescheduleExpiry();
            return view();
        }
        const current = call;
        if (!current || body.callID !== current.id) fail(409, 'Call is no longer active');
        if (route === '/hangup') return endCall(current, user, body.action, event);
        if (current.ended) fail(409, 'Call is no longer active');
        if (route === '/challenge') {
            if (current.results[user].mlDsa === 'verified') fail(409, 'Already approved');
            const expires = now() + ttl;
            const id = randomUUID();
            const payload = `SecureCom approval v2\nML-DSA-65 required, P-256 ECDSA optional\n${current.id}\n${user}\n${id}\n${expires}\n${random()}`;
            const prior = current.challenges[user];
            const reset = current.results[user] !== pendingApproval ||
                (prior && !prior.used && now() >= prior.expires);
            current.challenges[user] = { id, expires, payload, used: false };
            current.results[user] = pendingApproval;
            if (reset) invalidate();
            rescheduleExpiry();
            event?.('issued', { call: owner(current), challenge: diagnostics.call(id), deadline: expires, durationMs: ttl });
            return { challengeID: id, payload, expires };
        }
        if (route === '/approve') {
            const challenge = current.challenges[user];
            if (!challenge || challenge.id !== body.challengeID) fail(403, 'Unknown challenge');
            if (challenge.used) fail(403, 'Replay rejected');
            if (body.audioLease !== 'v2') fail(409, 'Audio protocol upgrade required');
            challenge.used = true;
            const expired = now() >= challenge.expires;
            event?.('consumed', { call: owner(current), challenge: diagnostics.call(challenge.id), deadline: challenge.expires });
            if (expired) {
                current.results[user] = expiredApproval;
                invalidate();
                rescheduleExpiry();
                fail(403, 'Challenge expired');
            }
            const enrolled = state.users[user];
            const payload = Buffer.from(challenge.payload);
            const mlDsa = signatureResult(null, mlDsaKey(enrolled.mlDsaPublicKey), payload,
                body.mlDsaSignature, timings, 'mldsa65', 'missing');
            const optionalKey = enrolled.ecdsaPublicKey && ecdsaKey(enrolled.ecdsaPublicKey);
            const ecdsa = signatureResult('sha256', optionalKey, payload,
                body.ecdsaSignature, timings, 'ecdsa', 'unavailable');
            current.results[user] = { mlDsa, ecdsa };
            if (mlDsa === 'verified') current.approvalDeadline ??= now() + approvalWindow;
            if (approvedByBoth(current)) {
                const deadline = now() + reconnectWindow;
                current.leases = Object.fromEntries(participants.map(person => [person, deadline]));
            }
            event?.('decision', { call: owner(current), required: mlDsa, optional: ecdsa });
            if (event) for (const timing of timings) {
                const [algorithm, ms] = timing.split(';dur=');
                event('verification', { reason: algorithm === 'mldsa65' ? 'required' : 'optional', durationMs: Number(ms) });
            }
            invalidate();
            rescheduleExpiry();
            if (mlDsa !== 'verified') fail(403, 'ML-DSA-65 signature rejected');
            event?.('approved', { call: owner(current), deadline: current.approvalDeadline,
                durationMs: approvalWindow, granted: approvedByBoth(current) });
            return view();
        }
        if (route === '/token') {
            if (!view(current).roomAccess) fail(403, 'Both approvals required');
            if (body.presence !== 'v1' || body.recovery !== 'v1' || body.audioLease !== 'v2') {
                fail(409, 'Audio protocol upgrade required');
            }
            if (!media) fail(503, 'Audio service not configured');
            let access;
            try {
                // Serialize room creation with hang-up. Re-create the room on a later retry
                // if LiveKit has removed it because it was empty.
                if (!current.room) {
                    current.room = Promise.resolve().then(() => {
                        event?.('open', { reason: 'started', call: owner(current) });
                        return media.open(current.id);
                    }).finally(() => {
                        current.room = undefined;
                    });
                }
                event?.('roomWait', { call: owner(current) });
                current.mediaRequested = true;
                await current.room;
                expireAudio(current, event);
                event?.('roomReady', { call: owner(current) });
                if (!current.ended) {
                    event?.('tokenIssue', { reason: 'started', durationMs: 60000, call: owner(current) });
                    access = await media.issue(current.id, current.identities[user]);
                    expireAudio(current, event);
                    event?.('tokenIssue', { reason: 'success', call: owner(current), ended: current.ended });
                }
            } catch {
                fail(503, 'Can’t reach the audio service. Try again.');
            }
            if (current.ended) fail(409, 'Call is no longer active');
            const replaced = presence.get(user)?.call === current;
            retirePresence(user);
            const id = randomUUID();
            presence.set(user, {id,call:current});
            if (replaced && participants.every(p=>presence.get(p)?.call === current)) {
                current.recovery = {id:randomUUID(),pending:new Set(participants)};
                invalidate();
            }
            return {...access,presenceID:id,recoveryID:current.recovery?.id};
        }
        fail(404, 'Unknown endpoint');
    }

    const admit = tls && phoneAdmission();
    async function respond(req, res) {
        res.setHeader('Content-Type', 'application/json');
        res.setHeader('Cache-Control', 'no-store');
        const wait = req.url === '/presence' || req.url === '/changes';
        const user = admit || wait ? principal(req.url, req.headers.authorization) : undefined;
        if (admit && !admit(req.url, req.socket.remoteAddress, user)) {
            // Presence interprets client errors as a revoked session. Load shedding is temporary.
            res.writeHead(wait ? 503 : 429, {'Retry-After':'10', Connection:'close'})
                .end('{"error":"Please retry later"}');
            return;
        }
        if (req.url === '/presence') return listenPresence(req, res, user);
        if (req.url === '/changes') return watch(req, res, user);
        if (req.url === '/calibrate') {
            // Never enter authentication, lazy expiry or call handling, even outside capture.
            if (!diagnostics?.calibrating || req.method !== 'POST' || req.headers.authorization ||
                req.headers['transfer-encoding'] || Number(req.headers['content-length'] ?? 0) !== 0) {
                res.writeHead(404).end('{}');
                return;
            }
            const sample = diagnostics.request(req,res);
            sample?.('reply',{status:204});
            res.writeHead(204).end();
            return;
        }
        const event = diagnostics?.request(req, res);
        const timings = [];
        let result;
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
            result = admit ? await authorizedRequest(req.url, body, user, timings, event)
                : await handle(req.url, body, req.headers.authorization, timings, event);
        } catch (error) {
            res.statusCode = error.status || 500;
            const reason = {
                'Challenge expired': 'expired', 'Replay rejected': 'replay', 'Unknown challenge': 'unknownChallenge',
                'ML-DSA-65 signature rejected': 'required', 'Both approvals required': 'denied',
                'Call is no longer active': 'inactive', 'Already approved': 'approved',
                'Setup code invalid or already used': 'registration', 'Installation not registered': 'session',
                'Call ended. Audio server did not confirm room closure.': 'unconfirmed',
            }[error.message];
            event?.('reject', { status: res.statusCode, reason: typeof reason === 'string' ? reason : 'rejection' });
            result = { error: error.status ? error.message : 'Service failure' };
        }
        if (timings.length) res.setHeader('Server-Timing', timings.join(', '));
        if (versions.has(result)) res.setHeader('X-SC-Version', versions.get(result));
        const encoded = JSON.stringify(result);
        if (event && result?.callID) event('snapshot', {
            call: diagnostics.call(result.callID), granted: result.roomAccess, ended: result.ended,
            closure: result.roomClosurePending, removal: result.participantRemovalPending,
            required: result.results.John.mlDsa, optional: result.results.John.ecdsa,
            peerRequired: result.results.Mark.mlDsa, peerOptional: result.results.Mark.ecdsa,
        });
        event?.('reply', { status: res.statusCode });
        res.end(encoded);
    }

    const dispatch = diagnostics?.scope ? (req,res) => diagnostics.scope(()=>respond(req,res)) : respond;
    const server = tls ? https.createServer({ ...tls, ...phoneTransport }, dispatch) : http.createServer(dispatch);
    if (tls) server.maxConnections = 48;
    return { server, handle, shutdown, diagnosticState: () => ({
        count:pending.size, running:!!call && !call.ended, granted:!!call && !call.ended && approvedByBoth(call),
    }) };
}
