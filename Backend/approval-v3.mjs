// The approval service authenticates enrollment signatures. Peer TLS, its
// private keys and the decision to trust the peer stay on the two devices.
import { createHash, createPublicKey, randomBytes, randomUUID, verify } from 'node:crypto';

export const version = Object.freeze({ protocol: 'sc3', suite: '0002' });
export const bodyLimit = 16_384;
export const chunkLimit = 8192;
export class ServiceFailure extends Error {
    constructor(status, message) {
        super(message);
        this.status = status;
    }
}

export function fail(status, message) {
    throw new ServiceFailure(status, message);
}

function check(ok) {
    if (!ok) fail(400, 'Invalid request');
}

const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/;
function distinct(...ids) {
    const values = ids.filter(value => value !== undefined);
    check(values.every(id => typeof id === 'string' && uuid.test(id)) && new Set(values).size === values.length);
}

// Requests are flat. Count member separators outside strings *before* keys
// can collapse, including escaped spellings. Only unsigned decimal integers
// occur outside strings. JSON.parse still checks all punctuation and escapes.
export function decodeBody(bytes) {
    if (bytes.length > bodyLimit) fail(413, 'Request too large');
    let text, body;
    try {
        text = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes);
    } catch { fail(400, 'Invalid JSON'); }
    let names = 0, inString = false;
    for (let i = 0; i < text.length; i++) {
        const ch = text[i];
        if (ch === '"') inString = !inString;
        else if (inString) {
            if (ch === '\\') i++;
        } else if (ch === ':') names++;
        else check(/[0-9{}, \t\n\r]/.test(ch));
    }
    try { body = JSON.parse(text); } catch { fail(400, 'Invalid JSON'); }
    check(body && typeof body === 'object' && !Array.isArray(body) &&
        names === Object.keys(body).length && Object.values(body).every(x =>
            typeof x === 'string' ? /^[\x20-\x7e]*$/.test(x) : Number.isSafeInteger(x)));
    return body;
}

export function encodedReply(value) {
    const wire = JSON.stringify(value);
    if (Buffer.byteLength(wire) > bodyLimit) fail(503, 'Service unavailable');
    return wire;
}

function binary(value, min, max = min) {
    check(typeof value === 'string' && value.length <= 4 * Math.ceil(max / 3));
    const bytes = Buffer.from(value, 'base64');
    check(bytes.length >= min && bytes.length <= max && bytes.toString('base64') === value);
    return bytes;
}

// RFC 9881. ML-DSA-65, absent parameters, zero unused bits.
const prefix = Buffer.from('308207b2300b0609608648016503040312038207a100', 'hex');

export function mlDsaKey(value) {
    if (typeof value !== 'string') fail(400, 'ML-DSA-65 public key required');
    try {
        return createPublicKey({ key: Buffer.concat([prefix, binary(value, 1952)]), format: 'der', type: 'spki' });
    } catch { fail(400, 'Invalid ML-DSA-65 public key'); }
}

function oneCallKey(text) {
    const der = binary(text, 1974);
    check(der.subarray(0, prefix.length).equals(prefix));
    let key;
    try { key = createPublicKey({key:der, type:'spki', format:'der'}); }
    catch { fail(400, 'Invalid public key'); }
    check(key.asymmetricKeyType === 'ml-dsa-65' && key.export({type:'spki',format:'der'}).equals(der));
    return der;
}

// Check the optional P-256 signature's DER envelope, separately from its
// cryptographic verdict. Both INTEGERs use the minimal nonnegative encoding.
function comparisonSignature(value) {
    const der = binary(value, 8, 72);
    check(der[0] === 0x30 && der[1] === der.length - 2);
    let i = 2;
    for (let component = 0; component < 2; component++) {
        check(der[i++] === 2);
        const n = der[i++];
        check(n >= 1 && n <= 33 && i + n <= der.length && der[i] < 128);
        if (n === 33) check(der[i] === 0);
        if (der[i] === 0 && n > 1) check(der[i + 1] >= 128);
        i += n;
    }
    check(i === der.length);
    return der;
}

const schemas = new Map([
    ['/directory', []], ['/call', []],
    ['/state', ['audioCall','audioSession','recoveryID']],
    ['/challenge', ['spki']],
    ['/approve', ['challengeID','audioLease','mlDsaSignature','ecdsaSignature']],
    ['/approvalRecord', ['slot']],
    ['/relayPush', ['seq','data']], ['/relayPull', ['after']],
    ['/token', ['requestID','presence','recovery','audioLease']],
    ['/hangup', ['action']],
]);

export function validateRequest(route, body) {
    const allowed = schemas.get(route);
    if (!allowed) fail(404, 'Unknown endpoint');
    check(body && typeof body === 'object' && !Array.isArray(body));
    if (route !== '/hangup' && (body.protocol !== version.protocol || body.suite !== version.suite ||
        (['/approve','/token'].includes(route) && body.audioLease !== 'v2') ||
        (route === '/token' && (body.presence !== 'v1' || body.recovery !== 'v1')))) {
        fail(409, 'Audio protocol upgrade required');
    }
    const scoped = !['/directory','/call'].includes(route);
    check(Object.keys(body).every(k => Object.hasOwn(version,k) || (k === 'callID' && scoped) || allowed.includes(k)));
    if (scoped && (route !== '/state' || body.callID !== undefined)) check(typeof body.callID === 'string');
    distinct(body.callID,body.challengeID,body.requestID,body.audioSession,body.recoveryID);
    switch (route) {
    case '/state':
        if (body.audioSession !== undefined) check(body.callID !== undefined);
        if (body.audioCall !== undefined) check(body.audioSession !== undefined && body.audioCall === body.callID);
        if (body.recoveryID !== undefined) check(body.audioCall !== undefined);
        break;
    case '/challenge': return oneCallKey(body.spki);
    case '/approve':
        check(typeof body.challengeID === 'string');
        // A correctly addressed one-use proof is consumed before inspecting signature bytes.
        break;
    case '/approvalRecord': check(body.slot === 1 || body.slot === 2); break;
    case '/relayPush':
        check(Number.isInteger(body.seq) && body.seq >= 1 && body.seq <= 0xffffffff);
        check(typeof body.data === 'string');
        break;
    case '/relayPull':
        check(Number.isInteger(body.after) && body.after >= 0 && body.after <= 0xffffffff);
        break;
    case '/token': check(typeof body.requestID === 'string'); break;
    case '/hangup':
        if (body.action !== undefined && !['cancel','hangup'].includes(body.action)) fail(400, 'Invalid call end action');
    }
}

// Keep the opaque binary allocation behind the exact-call and lease checks.
export function decodeChunk(data) {
    return binary(data,1,chunkLimit);
}

const hash = bytes => createHash('sha256').update(bytes).digest();
const uuidBytes = id => Buffer.from(id.replaceAll('-',''),'hex');
function field(value) {
    const bytes = Buffer.from(value);
    const length = Buffer.alloc(2);
    length.writeUInt16BE(bytes.length);
    return Buffer.concat([length,bytes]);
}
function milliseconds(value) {
    const bytes = Buffer.alloc(8);
    bytes.writeBigUInt64BE(BigInt(value));
    return bytes;
}

export function contextFor(descriptor, entries, profile) {
    const domain = Buffer.concat([field(profile.approval),field(profile.media)]);
    const parts = [field('SecureCom call v3'), Buffer.from([0,2]), field(domain),
        uuidBytes(descriptor.callID), Buffer.of(descriptor.initiatorSlot)];
    for (const {slot,mlDsaPublicKey} of entries) {
        parts.push(Buffer.of(slot), hash(binary(mlDsaPublicKey,1952)), uuidBytes(descriptor['participant'+slot]));
    }
    return hash(Buffer.concat([...parts,field('securecom-'+descriptor.callID)]));
}

export function issue(current, slot, spki, issuedAt, lifetime) {
    const expires = issuedAt + lifetime;
    if (issuedAt <= 0 || !Number.isSafeInteger(issuedAt) || !Number.isSafeInteger(expires)) fail(503, 'Time unavailable');
    const raw = spki.subarray(prefix.length).toString('base64');
    const encoded = spki.toString('base64');
    check(!current.entries.some(e=>e.mlDsaPublicKey===raw));
    if (Object.values(current.challenges).some(c => c.slot !== slot && c.spki === encoded)) {
        fail(409, 'Key already in use');
    }
    const id = randomUUID(), nonce = randomBytes(32);
    const message = Buffer.concat([field('SecureCom consent v3'),current.context,Buffer.of(slot),uuidBytes(id),
        milliseconds(issuedAt),milliseconds(expires),nonce,hash(spki)]);
    const payload = 'SecureCom approval v3\n' + message.toString('base64url');
    return {slot,id,issuedAt,expires,nonce:nonce.toString('base64url'),spki:encoded,payload,used:false};
}

export function verifyApproval(enrollment, payload, body, timings) {
    const required = body.mlDsaSignature === undefined ? undefined : binary(body.mlDsaSignature,3309);
    const optional = body.ecdsaSignature === undefined ? undefined : comparisonSignature(body.ecdsaSignature);
    const bytes = Buffer.from(payload,'ascii');
    function verdict(algorithm,key,signature,metric) {
        const started = performance.now();
        try { return verify(algorithm,bytes,key,signature) ? 'verified' : 'invalid'; }
        catch { return 'invalid'; }
        finally { timings.push(`${metric};dur=${(performance.now()-started).toFixed(3)}`); }
    }
    const mlDsa = required ? verdict(null,mlDsaKey(enrollment.mlDsaPublicKey),required,'mldsa65') : 'missing';
    let ecdsa = 'unavailable';
    if (enrollment.ecdsaPublicKey && optional) {
        const key = createPublicKey({key:Buffer.from(enrollment.ecdsaPublicKey,'base64'),format:'der',type:'spki'});
        ecdsa = verdict('sha256',key,optional,'ecdsa');
    }
    return {mlDsa,ecdsa};
}

export function acceptedRecord(callID, challenge, signature, acceptedAt) {
    const {slot, id, issuedAt, expires, nonce, spki} = challenge;
    return Object.freeze({...version,callID,slot,challengeID:id,issuedAt,expires,nonce,spki,
        mlDsaSignature:signature,acceptedAt});
}
