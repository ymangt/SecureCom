import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';
import { once } from 'node:events';
import { setTimeout as delay } from 'node:timers/promises';
import { createMedia } from './media.mjs';
import { createService } from './server.mjs';

const phones = process.argv[2] === 'phones';
const directory = fileURLToPath(new URL(phones ? './private/phones/' : './private/', import.meta.url));
let child;
let server;
let shutdown;
let stopping = false;
async function stop(code) {
    if (stopping) return;
    stopping = true;
    process.exitCode = code;
    // Keep local LiveKit available until room cleanup completes or times out.
    const drained = await shutdown?.();
    server?.closeAllConnections();
    child?.kill();
    if (drained === false) process.exit(1);
}
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => stop(0));

async function start() {
    const [major, minor] = process.versions.node.split('.').map(Number);
    if (major < 24 || (major === 24 && minor < 6)) throw new Error('ML-DSA-65 requires Node.js 24.6 or later.');
    mkdirSync(directory, { recursive: true, mode: 0o700 });
    let settings, tls;
    if (phones) {
        try {
            settings = JSON.parse(readFileSync(`${directory}livekit.json`, 'utf8'));
            const url = new URL(settings.url);
            if (url.protocol !== 'wss:' || url.username || url.password || url.search || url.hash
                || !settings.apiKey || !settings.apiSecret) throw new Error();
            tls = { key: readFileSync(`${directory}https-key.pem`), cert: readFileSync(`${directory}https-cert.pem`) };
        } catch {
            throw new Error('Provide private/phones/livekit.json, https-key.pem, and https-cert.pem in the private phone profile directory.');
        }
    } else {
        const apiKey = `demo-${randomBytes(8).toString('hex')}`;
        const apiSecret = randomBytes(32).toString('hex');
        settings = { url: 'ws://127.0.0.1:7880', apiKey, apiSecret };
        const config = `${directory}livekit-local.yaml`;
        writeFileSync(config, [
            'port: 7880', 'bind_addresses: ["127.0.0.1"]',
            'rtc:', '  tcp_port: 0', '  udp_port: 7882', '  use_external_ip: false',
            '  node_ip: 127.0.0.1', '  enable_loopback_candidate: true',
            '  interfaces:', '    includes: ["lo0"]',
            'room:', '  auto_create: false', 'logging:', '  level: error',
            'keys:', `  ${apiKey}: ${apiSecret}`, '',
        ].join('\n'), { mode: 0o600 });
        const bundled = `${directory}bin/livekit-server`;
        const executable = process.env.SECURECOM_LIVEKIT_BIN || (existsSync(bundled) ? bundled : 'livekit-server');
        child = spawn(executable, ['--config', config], { stdio: 'ignore' });
        let ready = false;
        let exited = false;
        child.once('error', () => { exited = true; });
        child.once('exit', () => {
            exited = true;
            if (ready && server?.listening) {
                console.error('Local LiveKit stopped.');
                stop(1);
            }
        });
        for (let attempt = 0; attempt < 40 && !ready && !exited; attempt++) {
            try {
                ready = (await fetch('http://127.0.0.1:7880/', { signal: AbortSignal.timeout(250) })).ok;
            } catch {}
            if (!ready) await delay(150);
        }
        if (stopping) return;
        if (!ready || exited) throw new Error('Local LiveKit did not start. Check that livekit-server is installed and ports 7880 and 7882 are free.');
    }

    const media = createMedia({ ...settings, cloud: phones });
    ({ server, shutdown } = createService({
        directory: join(directory, 'approval-v2'), media, tls,
        reportCleanup: event => console.info('Media cleanup', JSON.stringify(event)),
    }));
    server.listen(phones ? 8788 : 8787, phones ? '0.0.0.0' : '127.0.0.1');
    try { await once(server, 'listening'); }
    catch { throw new Error(`Could not open the approval service port ${phones ? 8788 : 8787}.`); }
    console.log(phones
        ? 'SecureCom phone approval service on HTTPS port 8788. Leave this tab open.'
        : 'SecureCom on http://127.0.0.1:8787, with local LiveKit. Leave this tab open.');
}

try { await start(); }
catch (error) {
    // Error details from applications, TLS, and SDK calls may contain configuration.
    const known = ['ML-DSA-65 requires', 'Provide private/', 'Local LiveKit did not start.', 'Could not open'];
    console.error(known.some(prefix => error.message.startsWith(prefix)) ? error.message : 'SecureCom could not start.');
    stop(1);
}
