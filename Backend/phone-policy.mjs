import { constants, lstatSync, readFileSync } from 'node:fs';
import { isIPv4 } from 'node:net';
import { networkInterfaces } from 'node:os';
import { join, resolve } from 'node:path';

export function privateIPv4(address) {
    if (!isIPv4(address)) return false;
    const [a,b] = address.split('.').map(Number);
    return a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168);
}

export function phoneAddresses(interfaces = networkInterfaces()) {
    return Object.values(interfaces).flat()
        .filter(x => !x.internal && x.family === 'IPv4' && privateIPv4(x.address)).map(x => x.address);
}

export function validOrigin(value, scheme) {
    if (typeof value !== 'string' || value.length > 270 || !URL.canParse(value)) return false;
    const url = new URL(value);
    return url.protocol === scheme + ':' && value === url.origin && url.port !== '0'
        && url.hostname.length <= 253 && url.hostname.split('.').every(label =>
            /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label));
}

function check(condition) {
    if (!condition) throw Error('Invalid private phone profile.');
}

function privateItem(path, directory = false, optional = false) {
    const stat = lstatSync(path, { throwIfNoEntry: false });
    if (!stat && optional) return false;
    check(stat && stat.uid === process.getuid() &&
        (directory ? stat.isDirectory() && (stat.mode & 0o7777) === 0o700 :
            stat.isFile() && stat.nlink === 1 && (stat.mode & 0o7777) === 0o600));
    return true;
}

// Startup only. Reject unsafe items before reading credentials or creating enrollment state.
function readPrivate(root, name) {
    const file = join(root, name);
    privateItem(file);
    return readFileSync(file, {flag: constants.O_RDONLY | constants.O_NOFOLLOW});
}

// The controller only needs public addresses and metadata. The child alone reads the keys.
export function phoneDeployment(directory, port, selection, addresses = phoneAddresses()) {
    const root = resolve(directory);
    privateItem(root, true);
    const store = join(root, 'approval-v2');
    if (privateItem(store, true, true)) {
        const state = privateItem(join(store, 'state.json'), false, true);
        const codes = privateItem(join(store, 'setup-codes.json'), false, true);
        check(state || !codes);
    }
    for (const name of ['https-cert.pem','https-key.pem','livekit.json']) privateItem(join(root, name));
    const {bind, approval, media} = JSON.parse(readPrivate(root, 'deployment.json'));
    check(privateIPv4(bind) && addresses.includes(bind) && validOrigin(approval, 'https') && validOrigin(media, 'wss'));
    const origin = new URL(approval);
    check(port > 1023 && Number(origin.port) === port && (!isIPv4(origin.hostname) || origin.hostname === bind));
    if (selection) check(selection.host === bind && selection.approval === approval);
    return {bind, approval, media};
}

export function phoneProfile(directory, port, selection, addresses) {
    const {bind, approval, media} = phoneDeployment(directory, port, selection, addresses);
    const {url, apiKey, apiSecret} = JSON.parse(readPrivate(directory, 'livekit.json'));
    check(url === media && [apiKey, apiSecret].every(s => typeof s === 'string' && s.trim().length > 0));
    return {bind, approval, settings: {url, apiKey, apiSecret},
        tls: {key: readPrivate(directory, 'https-key.pem'), cert: readPrivate(directory, 'https-cert.pem')}};
}

// Timeouts apply to receipt of the request. A complete presence request can wait 24 s for a reply.
export const phoneTransport = Object.freeze({
    minVersion: 'TLSv1.2', handshakeTimeout: 8000, headersTimeout: 8000, requestTimeout: 15000,
    connectionsCheckingInterval: 1000, keepAliveTimeout: 5000, maxHeaderSize: 16384,
});

// One short-lived bucket per source, with fixed global and participant budgets.
// Authenticated control traffic never competes with enrollment or calibration requests.
export function phoneAdmission(clock = () => performance.now()) {
    const sources = new Map();
    const totals = new Map();
    function take(map, key, limit, now) {
        let entry = map.get(key);
        if (!entry || now >= entry.until) {
            entry = {until: now + 10_000, count: 0};
            map.set(key, entry);
        }
        if (entry.count >= limit) return false;
        entry.count++;
        return true;
    }
    return (route, address, user) => {
        const now = clock();
        if (user) {
            // Only authenticated John and Mark reach this branch. Do not key on arbitrary paths.
            const lane = ['/state','/hangup','/presence','/changes'].includes(route) ? route : 'actions';
            return take(totals, user + lane, 80, now);
        }
        if (!take(totals, 'anonymous', 160, now)) return false;
        if (!sources.has(address) && sources.size >= 64) {
            for (const [key, entry] of sources) if (now >= entry.until) sources.delete(key);
            if (sources.size >= 64) return false;
        }
        if (!take(sources, address, 48, now)) return false;
        if (route !== '/register') return true;
        const entry = sources.get(address);
        entry.registrations = (entry.registrations ?? 0) + 1;
        return entry.registrations <= 8 && take(totals, 'registration', 32, now);
    };
}
