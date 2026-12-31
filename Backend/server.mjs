import { phoneAdmission, phoneTransport, serviceProfile } from './phone-policy.mjs';
import { acceptedRecord, bodyLimit, contextFor, decodeBody, decodeChunk, encodedReply, fail, issue,
    mlDsaKey, ServiceFailure, validateRequest, verifyApproval, version } from './approval-v3.mjs';
import { RelayLane, RelayPullPending } from './call-relay.mjs';
import http from 'node:http';
import https from 'node:https';
import { randomBytes, randomUUID, createPublicKey, createHash } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync, existsSync, renameSync } from 'node:fs';
import { join } from 'node:path';

const participants = ['John', 'Mark'];
const invitationWindow = 120_000;
const random = () => randomBytes(32).toString('base64url');
const hash = value => createHash('sha256').update(value).digest('hex');
const pendingApproval = { mlDsa: 'pending', ecdsa: 'pending' };
const expiredApproval = { mlDsa: 'expired', ecdsa: 'notChecked' };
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

function writePrivate(path, value) {
    const temporary = `${path}.${randomUUID()}.tmp`;
    writeFileSync(temporary, JSON.stringify(value, null, 2) + '\n', { mode: 0o600, flag: 'wx' });
    renameSync(temporary, path);
}

export function createService({ directory, now = Date.now, ttl = 60_000, approvalWindow = 60_000,
                                profile = {approval:'http://127.0.0.1:8787', media:'ws://127.0.0.1:7880'},
                                reconnectWindow = 35_000, cleanupRetryDelay = 1_000, cleanupMaxDelay = 30_000,
                                cleanupResponseWait = 1_500, reportCleanup = () => {}, media, tls, diagnostics }) {
    const origins = serviceProfile(profile,Boolean(tls));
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
    // A token creates an entry before the phone opens its presence request.
    // Only a held request counts for initial admission, even during grace.
    function bothListening(current) {
        return participants.every(user => {
            const link = presence.get(user);
            return link?.call === current && typeof link.finish === 'function';
        });
    }
    function retirePresence(user) {
        const entry = presence.get(user);
        if (!entry) return;
        presence.delete(user);
        clearTimeout(entry.grace);
        entry.finish?.(409);
    }
    function listenPresence(req, res, user) {
        if (user) expireAudio(call,diagnostics?.emit.bind(diagnostics));
        const link = presence.get(user);
        if (stopping || !user || req.method !== 'POST' || req.headers['transfer-encoding']
            || Number(req.headers['content-length'] ?? 0) !== 0) {
            return res.writeHead(stopping ? 503 : !user ? 401 : 400).end();
        }
        if (!link || req.headers['x-sc-presence'] !== link.id || link.call !== call ||
            call.ended || !approvedByBoth(call) || link.finish) return res.writeHead(409).end();

        clearTimeout(link.grace);
        const returned = call.missing.delete(user);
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
        if (returned || bothListening(call)) invalidate();
    }
    function invalidate() {
        cursor = randomUUID();
        for (const finish of [...watchers.values()]) finish(204);
    }
    function authenticate(authorization) {
        const token = typeof authorization === 'string' ? /^Bearer ([\w-]+)$/.exec(authorization)?.[1] : undefined;
        if (!token) return;
        const fingerprint = hash(token);
        const matches = participants.filter(person => {
            const enrolled = state.users[person];
            return enrolled.mlDsaPublicKey && enrolled.sessionHash === fingerprint;
        });
        return matches.length === 1 ? matches[0] : undefined;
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
        const scheduled = call;
        if (approvedByBoth(call)) {
            if (!call.leases) return;
            expiry = setTimeout(() => {
                if (call !== scheduled || scheduled.ended || stopping) return;
                expireAudio(scheduled, diagnostics?.emit.bind(diagnostics));
                rescheduleExpiry();
            }, Math.max(1, Math.min(...Object.values(call.leases)) - now()));
            expiry.unref();
            return;
        }
        const deadlines = Object.values(call.challenges).filter(c => !c.used).map(c => c.expires);
        if (call.approvalDeadline != null) deadlines.push(call.approvalDeadline);
        const time = now();
        // An unanswered invitation must free its slot without another
        // request. A challenge can wake a watcher but cannot move this bound.
        const invitation = call.approvalDeadline == null ? call.invitationDeadline : Infinity;
        const next = Math.min(invitation, ...deadlines.filter(d => d > time));
        if (!Number.isFinite(next)) return;
        expiry = setTimeout(() => {
            if (call !== scheduled || scheduled.ended || stopping) return;
            if (scheduled.approvalDeadline == null) {
                expirePendingCall(scheduled,diagnostics?.emit.bind(diagnostics));
                if (scheduled.ended) return;
            }
            invalidate();
            rescheduleExpiry();
        }, Math.max(1,next - time));
        expiry.unref();
    }
    const slot = user => user === 'John' ? 1 : 2;
    const owner = current => diagnostics?.call(current.id);
    function mediaEvent(current, kind, fields = {}) {
        if (diagnostics) diagnostics.emit(kind, { call: owner(current), attempt: current.attempt, ...fields });
    }

    function approvedByBoth(current) {
        return participants.every(user => current.records[user] !== undefined);
    }

    // Every terminal path first retires *this* call synchronously. Provider
    // cleanup may finish after another call starts and never owns its waits.
    function revoke(current, termination, event) {
        if (!current || current.ended) return false;
        current.ended = true;
        current.termination = termination;
        current.leases = undefined;
        current.challenges = {};
        current.records = {};
        current.issuing.clear();
        current.uncertain.clear();
        current.tokenIDs.clear();
        for (const lane of current.lanes ?? []) lane.close();
        current.lanes = undefined;
        for (const [person, entry] of presence) if (entry.call === current) retirePresence(person);
        if (current === call) {
            clearTimeout(expiry);
            if (!stopping) invalidate();
        }
        event?.('revoked', {call:owner(current), ...(stopping ? {reason:'shutdown'} : {termination:termination.reason})});
        return true;
    }

    function expireAudio(current, event, at = now()) {
        if (!current?.leases || current.ended || at < Math.min(...Object.values(current.leases))) return;
        if (revoke(current,{reason:'reconnectExpired'},event) && current.mediaRequested) void closeRoom(current);
    }

    function expirePendingCall(current, event, at = now()) {
        if (!current || current.ended || approvedByBoth(current)) return;
        // Only an accepted first signature starts the separate 60 s window.
        if (at >= (current.approvalDeadline ?? current.invitationDeadline))
            revoke(current,{reason:current.approvalDeadline == null ? 'invitationExpired' : 'approvalExpired'},event);
    }

    function requireLive(current, event) {
        expireAudio(current,event);
        if (stopping || current !== call || current.ended) fail(409,'Call is no longer active');
        if (!approvedByBoth(current) || !current.leases) fail(403,'Both approvals required');
    }

    function view(current = call, at = now()) {
        const result = snapshot(current, at);
        // Associate the version at read time, before the async response can race a mutation.
        versions.set(result, cursor);
        return result;
    }

    function snapshot(current, at) {
        if (!current) return { ...version, results: {}, roomAccess: false, ended: false };
        const results = { ...current.results };
        if (!current.ended) {
            for (const user of participants) {
                const challenge = current.challenges[user];
                if (challenge && !challenge.used && at >= challenge.expires) results[user] = expiredApproval;
            }
        }
        return {
            ...version, callID: current.id,
            ...(!current.ended ? {descriptor:current.descriptor,
                acceptedSlots:participants.filter(p=>current.records[p]).map(slot)} : {}),
            initiator: current.initiator,
            ended: current.ended,
            termination: current.termination,
            results,
            roomAccess: !current.ended && approvedByBoth(current),
            audioLeaseRemainingMs: !current.ended && current.leases
                ? Math.min(...Object.values(current.leases)) - at : undefined,
            // Display only. Reading the remaining time never renews either deadline.
            approvalRemainingMs: !current.ended && current.approvalDeadline != null && !approvedByBoth(current)
                ? current.approvalDeadline - at : undefined,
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
        clearTimeout(expiry);
        for (const finish of [...watchers.values()]) finish(503);
        diagnostics?.emit('shutdown', { count: pending.size, durationMs: timeoutMs });
        server.close();
        if (call) {
            revoke(call,undefined,diagnostics?.emit.bind(diagnostics));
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
        if (!current.ended) {
            const granted = approvedByBoth(current);
            let reason = 'canceled';
            if (granted && current.mediaRequested && action !== 'cancel') reason = 'hungUp';
            else if (!granted && user !== current.initiator) {
                reason = current.results[user].mlDsa === 'verified' ? 'withdrew' : 'declined';
            }
            revoke(current,{by:user,reason},event);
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
        const sessionHash = hash(session);
        if (participants.some(person=>state.users[person].sessionHash===sessionHash))
            fail(409,'Installation already registered');
        const updated = { users: { ...state.users, [body.user]: { mlDsaPublicKey, ecdsaPublicKey, sessionHash } } };
        writePrivate(path, updated);
        state = updated;
        event?.('binding', { reason: 'saved', slot: slot(body.user) });
        return { session, ecdsaEnrolled: Boolean(ecdsaPublicKey) };
    }

    function directoryEntries() {
        return participants.flatMap(user => {
            const {mlDsaPublicKey} = state.users[user];
            return mlDsaPublicKey ? [Object.freeze({slot:slot(user),mlDsaPublicKey})] : [];
        });
    }

    function startCall(user, event, at) {
        if (call && !call.ended) fail(409, 'A call is already active');
        const entries = Object.freeze(directoryEntries());
        if (entries.length !== 2 || entries[0].mlDsaPublicKey === entries[1].mlDsaPublicKey)
            fail(409,'Both enrollments required');
        const id = randomUUID();
        const identities = Object.freeze({John:randomUUID(), Mark:randomUUID()});
        const descriptor = Object.freeze({callID:id, initiatorSlot:slot(user),
            participant1:identities.John, participant2:identities.Mark});
        const context = contextFor(descriptor,entries,origins);
        call = {
            id, identities, entries, descriptor, context, initiator:user, ended:false,
            invitationDeadline:at + invitationWindow,
            results:{John:pendingApproval, Mark:pendingApproval}, records:{}, challenges:{},
            missing:new Set(), issuing:new Map(), tokenIDs:new Set(), uncertain:new Set(),
        };
        event?.('created',{call:owner(call),slot:slot(user)});
        invalidate();
        rescheduleExpiry();
        return view();
    }

    function stateView(user, body, at, event) {
        if (body.callID !== undefined && body.callID !== call?.id) fail(409,'Call is no longer active');
        if (!call?.leases || call.ended || !body.audioSession) return view(call,at);
        const link = presence.get(user);
        const recovery = call.recovery;
        const currentSession = link?.call === call && link.id === body.audioSession;
        // A token or a rotating socket's grace period cannot renew a lease.
        // Check both held requests and commit synchronously for this call.
        const ready = currentSession && !call.missing.size && bothListening(call);
        const renew = ready && body.audioCall === call.id && body.recoveryID === recovery?.id;
        if (renew) {
            call.leases[user] = at + reconnectWindow;
            rescheduleExpiry();
            event?.('audioRenewed',{slot:slot(user),call:owner(call)});
            if (recovery?.pending.delete(user)) invalidate();
        }
        return Object.assign(view(call,at), {audioSessionCurrent:currentSession,audioLeaseRenewed:renew,
            audioPresenceReady:ready});
    }

    function challengeFor(current, user, spki, at, event) {
        if (current.records[user]) fail(409,'Already approved');
        const challenge = issue(current,slot(user),spki,at,ttl);
        const prior = current.challenges[user];
        const reset = current.results[user] !== pendingApproval || (prior && !prior.used && at >= prior.expires);
        current.challenges[user] = challenge;
        current.results[user] = pendingApproval;
        if (reset) invalidate();
        rescheduleExpiry();
        const {id,issuedAt,expires,nonce,payload} = challenge;
        event?.('issued',{call:owner(current),challenge:diagnostics.call(id),deadline:expires,durationMs:ttl});
        return {...version,callID:current.id,challengeID:id,issuedAt,expires,nonce,payload};
    }

    function approve(current, user, body, timings, event, at) {
        const challenge = current.challenges[user];
        if (!challenge || challenge.id !== body.challengeID) fail(403,'Unknown challenge');
        if (challenge.used) fail(403,'Replay rejected');
        challenge.used = true;
        event?.('consumed',{call:owner(current),challenge:diagnostics.call(challenge.id),deadline:challenge.expires});
        function requireTimely(time) {
            expirePendingCall(current,event,time);
            if (current.ended || current !== call) fail(409,'Call is no longer active');
            if (!Number.isSafeInteger(time) || time < challenge.issuedAt || time >= challenge.expires ||
                (current.firstAcceptance !== undefined && time < current.firstAcceptance)) {
                current.results[user] = expiredApproval;
                invalidate();
                rescheduleExpiry();
                fail(403,'Challenge expired');
            }
        }
        requireTimely(at);
        const result = verifyApproval(state.users[user],challenge.payload,body,timings);
        // The synchronous signature checks can cross either boundary. The
        // second clock sample is also the timestamp used to create both leases.
        const acceptedAt = now();
        requireTimely(acceptedAt);
        current.results[user] = Object.freeze(result);
        event?.('decision',{call:owner(current),required:result.mlDsa,optional:result.ecdsa});
        if (event) for (const timing of timings) {
            const [algorithm,ms] = timing.split(';dur=');
            event('verification',{reason:algorithm==='mldsa65'?'required':'optional',durationMs:Number(ms)});
        }
        if (result.mlDsa === 'verified') {
            current.records[user] = acceptedRecord(current.id,challenge,body.mlDsaSignature,acceptedAt);
            if (approvedByBoth(current)) {
                const deadline = acceptedAt + reconnectWindow;
                current.leases = {John:deadline,Mark:deadline};
                current.lanes = [new RelayLane(),new RelayLane()];
            } else {
                current.firstAcceptance = acceptedAt;
                current.approvalDeadline = acceptedAt + approvalWindow;
            }
        }
        invalidate();
        rescheduleExpiry();
        if (result.mlDsa !== 'verified') fail(403,'ML-DSA-65 signature rejected');
        const granted = approvedByBoth(current);
        event?.('approved',{call:owner(current),granted,
            deadline:granted ? current.leases[user] : current.approvalDeadline,
            durationMs:granted ? reconnectWindow : approvalWindow});
        return view(current,acceptedAt);
    }

    async function relay(current, user, route, body, event, signal) {
        requireLive(current,event);
        const sender = slot(user);
        const stats = {slot:sender,call:owner(current)};
        const base = {...version,callID:current.id};
        if (route === '/relayPush') {
            const bytes = decodeChunk(body.data);
            const lane = current.lanes[sender-1];
            const outcome = lane.push(body.seq,bytes);
            event?.('relay',{...stats,reason:outcome,bytes:bytes.length,count:lane.bytes});
            return {...base,acceptedThrough:body.seq};
        }
        const lane = current.lanes[2-sender];
        const result = await lane.pull(body.after,()=>requireLive(current,event),signal);
        requireLive(current,event);
        event?.('relay',{...stats,reason:result.idle?'idle':'delivered',
            bytes:result.idle?0:Buffer.byteLength(result.data,'base64'),count:lane.bytes});
        return {...base,...result};
    }

    async function tokenFor(current, user, requestID, event, signal) {
        requireLive(current,event);
        if (!media) fail(503,'Audio service not configured');
        if (current.uncertain.size || current.issuing.has(user) || current.tokenIDs.has(requestID) || current.recovery?.id === requestID ||
            Object.values(current.identities).includes(requestID) ||
            Object.values(current.challenges).some(c => c.id === requestID) ||
            [...presence.values()].some(link=>link.id===requestID)) fail(409,'Token request conflict');
        // Never evict an old request ID and silently issue the same request again.
        if (current.tokenIDs.size >= 256) fail(409,'Token request limit');
        current.tokenIDs.add(requestID);
        current.issuing.set(user,requestID);
        const previous = presence.get(user);
        // Once delivery becomes uncertain, do not issue another credential or
        // let an old session extend this slot. Only End or expiry retires the
        // call. A disconnect is not proof of an intentional hangup.
        signal?.addEventListener('abort',()=>{
            if (current !== call || current.ended) return;
            current.uncertain.add(user);
            retirePresence(user);
            current.missing.add(user);
            invalidate();
        },{once:true});
        function active() {
            requireLive(current,event);
            if (signal?.aborted || current.uncertain.size || current.issuing.get(user)!==requestID || presence.get(user)!==previous)
                fail(409,'Call is no longer active');
        }
        const participant = current.identities[user];
        try {
            // Both slots may share an in-flight open. Check the call again
            // before starting it and after every suspension.
            if (!current.room) {
                current.room = Promise.resolve().then(() => {
                    requireLive(current,event);
                    event?.('open',{reason:'started',call:owner(current)});
                    return media.open(current.id);
                }).finally(()=>{ current.room = undefined; });
            }
            event?.('roomWait',{call:owner(current)});
            current.mediaRequested = true;
            await current.room;
            active();
            event?.('roomReady',{call:owner(current)});
            event?.('tokenIssue',{reason:'started',durationMs:60000,call:owner(current)});
            const access = await media.issue(current.id,participant);
            active();
            if (access?.url !== origins.media || typeof access.token!=='string' ||
                !/^[!-\x7e]+$/.test(access.token) || access.token.length > bodyLimit) fail(503,'Invalid media credentials');
            const presenceID = randomUUID();
            const replaced = previous?.call === current && participants.every(p=>presence.get(p)?.call===current);
            const recovery = replaced ? {id:randomUUID(),pending:new Set(participants)} : current.recovery;
            const response = {...version,callID:current.id,participant,requestID,room:'securecom-'+current.id,
                url:origins.media,token:access.token,presenceID,recoveryID:recovery?.id};
            encodedReply(response);
            active();
            retirePresence(user);
            presence.set(user,{id:presenceID,call:current});
            if (replaced) {
                current.recovery = recovery;
                invalidate();
            }
            event?.('tokenIssue',{reason:'success',call:owner(current),ended:false});
            return response;
        } catch (error) {
            active();
            if (error instanceof ServiceFailure) throw error;
            fail(503,'Can’t reach the audio service. Try again.');
        } finally {
            current.issuing.delete(user);
        }
    }

    function principal(route, authorization) {
        return route === '/register' || route === '/calibrate' ? undefined : authenticate(authorization);
    }
    function handle(route, body, authorization, timings = [], event) {
        return authorizedRequest(route, body, principal(route, authorization), timings, event);
    }
    async function authorizedRequest(route, body, user, timings, event, signal) {
        if (stopping) fail(503,'Service shutting down');
        if (route === '/calibrate') fail(404,'Unknown endpoint');
        if (route === '/register') return register(body);
        if (!user) fail(401,'Installation not registered');
        const spki = validateRequest(route,body);
        if (route === '/directory') return {...version,approvalOrigin:origins.approval,
            mediaOrigin:origins.media,entries:directoryEntries()};
        event?.('auth',{slot:slot(user)});
        const at = now();
        expirePendingCall(call,event,at);
        expireAudio(call,event,at);
        if (route === '/state') return stateView(user,body,at,event);
        if (route === '/call') return startCall(user,event,at);
        const current = call;
        if (!current || body.callID !== current.id) fail(409,'Call is no longer active');
        if (route === '/hangup') return endCall(current,user,body.action,event);
        if (current.ended) fail(409,'Call is no longer active');
        switch (route) {
        case '/challenge': return challengeFor(current,user,spki,at,event);
        case '/approve': return approve(current,user,body,timings,event,at);
        case '/approvalRecord': {
            const record = current.records[participants[body.slot-1]];
            if (!record) fail(409,'Approval not available');
            event?.('recordServed',{slot:slot(user),call:owner(current),reason:'success'});
            return record;
        }
        case '/relayPush':
        case '/relayPull': return relay(current,user,route,body,event,signal);
        case '/token': return tokenFor(current,user,body.requestID,event,signal);
        default: fail(404,'Unknown endpoint');
        }
    }

    const admit = phoneAdmission();
    async function readRequest(req) {
        if (Number(req.headers['content-length']) > bodyLimit) fail(413,'Request too large');
        const chunks = [];
        let size = 0;
        for await (const chunk of req.iterator({destroyOnReturn:false})) {
            size += chunk.length;
            if (size > bodyLimit) fail(413,'Request too large');
            chunks.push(chunk);
        }
        // Preserve the legacy upgrade response even for an empty POST.
        const body = size ? decodeBody(Buffer.concat(chunks,size)) : {};
        if (req.url !== '/register' && (body.protocol === version.protocol || body.suite === version.suite) &&
            !/^application\/json(?:\s*;\s*charset\s*=\s*(?:"utf-8"|utf-8))?$/i.test(req.headers['content-type'] ?? ''))
            fail(400,'JSON required');
        return body;
    }

    async function respond(req, res) {
        res.setHeader('Content-Type', 'application/json; charset=utf-8');
        res.setHeader('Cache-Control', 'no-store');
        const route = req.url;
        const wait = route === '/presence' || route === '/changes';
        const isRelay = route === '/relayPush' || route === '/relayPull';
        const user = principal(route,req.headers.authorization);
        if ((tls || isRelay) && !admit(route, req.socket.remoteAddress, user)) {
            // Presence interprets client errors as a revoked session. Load shedding is temporary.
            res.writeHead(wait ? 503 : 429, {'Retry-After':'10', Connection:'close'})
                .end(encodedReply({...version,error:'Please retry later'}));
            return;
        }
        // Node may select one of several Authorization or Content-Type
        // headers. Never select a principal or decode on ambiguous input.
        const repeated = ['authorization','content-type','content-encoding','x-sc-presence','x-sc-version']
            .some(name=>req.headersDistinct[name]?.length>1);
        if (repeated || (req.headers['content-encoding'] ?? 'identity').toLowerCase() !== 'identity') {
            res.writeHead(400,{Connection:'close'}).end(encodedReply({...version,error:'Invalid request'}));
            return;
        }
        if (route === '/presence') return listenPresence(req, res, user);
        if (route === '/changes') return watch(req, res, user);
        if (route === '/calibrate') {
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
        const event = route === '/register' || route === '/directory' ? undefined : diagnostics?.request(req, res);
        const controller = new AbortController();
        res.once('close',()=>{ if (!res.writableFinished) controller.abort(); });
        const timings = [];
        // Recheck the same principal and live call after the asynchronous
        // work, including before returning any retry hint to the reader.
        function requireCurrentReply(callID) {
            if (call?.id !== callID || authenticate(req.headers.authorization) !== user)
                fail(409,'Call is no longer active');
            requireLive(call,event);
        }
        let body, result, encoded;
        try {
            if (req.method !== 'POST') fail(405, 'POST required');
            if (!user && route !== '/register') fail(401, 'Installation not registered');
            body = await readRequest(req);
            if (controller.signal.aborted) return;
            result = await authorizedRequest(route, body, user, timings, event, controller.signal);
            if (isRelay || route === '/token') {
                requireCurrentReply(result.callID);
                if (route === '/token' && (call.uncertain.size || presence.get(user)?.id !== result.presenceID ||
                    result.recoveryID !== call.recovery?.id)) fail(409,'Token request conflict');
            }
            encoded = encodedReply(result);
        } catch (error) {
            if (!req.complete) res.setHeader('Connection','close');
            if (error instanceof RelayPullPending) {
                try { requireCurrentReply(body.callID); }
                catch (inactive) { error = inactive; }
            }
            const known = error instanceof ServiceFailure;
            res.statusCode = known ? error.status : 500;
            if (res.statusCode === 429) res.setHeader('Retry-After','1');
            const message = known ? error.message : 'Service failure';
            const reason = {
                'Challenge expired': 'expired', 'Replay rejected': 'replay', 'Unknown challenge': 'unknownChallenge',
                'ML-DSA-65 signature rejected': 'required', 'Both approvals required': 'denied',
                'Call is no longer active': 'inactive', 'Already approved': 'approved',
                'Installation not registered': 'session',
                'Call ended. Audio server did not confirm room closure.': 'unconfirmed',
            }[message];
            event?.('reject', { status: res.statusCode, reason: reason ?? 'rejection' });
            result = route === '/register' ? {error:message} : {...version,error:message};
            if (error instanceof RelayPullPending) {
                res.setHeader('Retry-After','1');
                result = {...version,callID:body.callID,after:body.after,code:error.code};
            }
            encoded = encodedReply(result);
            if (error instanceof RelayPullPending) res.setHeader('Content-Length',Buffer.byteLength(encoded));
        }
        if (controller.signal.aborted || res.destroyed) return;
        if (timings.length) res.setHeader('Server-Timing', timings.join(', '));
        if (versions.has(result)) res.setHeader('X-SC-Version', versions.get(result));
        if (event && versions.has(result) && result.callID) event('snapshot', {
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
    // Local observations for lifecycle tests. No identities, bytes or credentials.
    const activity = () => ({
        watchers:watchers.size, presence:[...presence.values()].filter(link=>link.finish).length,
        pulls:call?.lanes?.filter(lane=>lane.waiting).length ?? 0,
        queuedBytes:call?.lanes?.reduce((n,lane)=>n+lane.bytes,0) ?? 0,
        issuing:call?.issuing.size ?? 0, uncertain:call?.uncertain.size ?? 0,
    });
    return { server, handle, shutdown, activity, diagnosticState: () => ({
        count:pending.size, running:!!call && !call.ended, granted:!!call && !call.ended && approvedByBoth(call),
    }) };
}
