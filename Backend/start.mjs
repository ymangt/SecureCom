import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';
import { once } from 'node:events';
import { setTimeout as delay } from 'node:timers/promises';
import { createMedia } from './media.mjs';
import { capture, requireBackendBuild } from './diagnostics.mjs';
import { managed } from './managed.mjs';
import { phoneProfile, servicePorts, serviceProfile } from './phone-policy.mjs';
import { createService } from './server.mjs';

const phones = process.argv[2] === 'phones';
const control = process.env.SC_CONTROL;
const directory = (control && process.env.SC_SERVICE_DIR ? process.env.SC_SERVICE_DIR + '/' : undefined) ?? fileURLToPath(new URL(phones ? './private/phones/' : './private/', import.meta.url));
// Only the enrollment store changes. Ports, media config and the server stay shared.
const enrollment = process.env.SC_SIMULATOR_PROFILE ?? 'default';
function enrollmentDirectory() {
    if (enrollment === 'default') return join(directory,'approval-v2');
    if (phones || process.env.SC_SERVICE_DIR || !/^[a-z][a-z0-9-]{0,31}$/.test(enrollment)) {
        throw Error('Invalid simulator profile.');
    }
    let base=realpathSync(directory);
    for (const part of ['profiles',enrollment,'approval-v2']) {
        base=join(base,part);
        if (!existsSync(base)) mkdirSync(base,{mode:0o700});
        if (realpathSync(base)!==base) throw Error('Invalid simulator profile.');
    }
    return base;
}
let diagnosticState;
let child;
let server;
let shutdown;
let stopping = false;
let diagnostics;
// A local server may miss the first shutdown signal during startup. Only
// signal the process we spawned, after room cleanup. Keep the total below
// the controller's 18 s timeout, including a 12 s drain and a 500 ms flush.
async function stopLocalMedia() {
    if (!child?.pid || child.exitCode!==null || child.signalCode!==null) return true;
    const exited = once(child,'exit').then(()=>true,()=>false);
    const wait = ms => Promise.race([exited,delay(ms,false,{ref:false})]);
    for (const grace of [2000,750]) {
        child.kill('SIGTERM');
        if (await wait(grace)) return true;
    }
    // Even a successful forced exit is not evidence of a graceful stop.
    child.kill('SIGKILL');
    if (!await wait(750)) child.unref();
    return false;
}

async function stop(code) {
    if (stopping) return;
    stopping = true;
    process.exitCode = code;
    // Keep local LiveKit available until room cleanup completes or times out.
    const drained = await shutdown?.();
    server?.closeAllConnections();
    const mediaStopped = await stopLocalMedia();
    if (!mediaStopped) {
        process.exitCode = 1;
        console.error('Local LiveKit shutdown could not be confirmed.');
    }
    diagnostics?.emit('drained', { reason: drained && mediaStopped ? 'success' : 'unconfirmed' });
    if (diagnostics && drained !== false) {
        const saved = await Promise.race([diagnostics.close(), delay(500, false, { ref: false })]);
        if (saved === false) console.error('Diagnostic flush incomplete. Check the epoch footer.');
    }
    if (drained === false) process.exit(1);
    return drained && mediaStopped;
}
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => stop(0));

async function start() {
    requireBackendBuild();
    const [port, mediaPort, udpPort] = servicePorts(process.env, phones);
    const required = JSON.parse(readFileSync(new URL('./package.json', import.meta.url))).engines.node;
    if (process.versions.node !== required) throw new Error(`SecureCom requires Node ${required}. Run bash scripts/install-node.sh and use npm start.`);
    mkdirSync(directory, { recursive: true, mode: 0o700 });
    const approvalDirectory = enrollmentDirectory();
    let settings, tls, approval, bind = '127.0.0.1';
    if (phones) {
        try {
            const selection = control ? {host: process.env.SC_BIND, approval: process.env.SC_APPROVAL_ORIGIN} : undefined;
            ({settings, tls, approval, bind} = phoneProfile(directory, port, selection));
        } catch {
            throw new Error('Provide private/phones deployment.json, matching livekit.json and HTTPS files. Check private address, owner and permissions.');
        }
    } else {
        approval = `http://127.0.0.1:${port}`;
        const apiKey = `demo-${randomBytes(8).toString('hex')}`;
        const apiSecret = randomBytes(32).toString('hex');
        settings = { url: `ws://127.0.0.1:${mediaPort}`, apiKey, apiSecret };
        const config = `${directory}livekit-local.yaml`;
        writeFileSync(config, [
            `port: ${mediaPort}`, 'bind_addresses: ["127.0.0.1"]',
            'rtc:', '  tcp_port: 0', `  udp_port: ${udpPort}`, '  use_external_ip: false',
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
                ready = (await fetch(`http://127.0.0.1:${mediaPort}/`, { signal: AbortSignal.timeout(250) })).ok;
            } catch {}
            if (!ready) await delay(150);
        }
        if (stopping) return;
        if (!ready || exited) throw new Error('Local LiveKit did not start. Check that livekit-server is installed and ports 7880 and 7882 are free.');
    }

    const profile = serviceProfile({approval,media:settings.url},phones);
    const media = createMedia({ ...settings, cloud: phones });
    if (control) {
        process.umask(0o077);
        diagnostics = managed(control,phones,()=>diagnosticState?.() ?? {},process.env.SC_ARM,
            ()=>!!server?.listening && !stopping,
            {port,enrollment,bind,...profile,shutdown:process.env.SC_MANAGED_BY_APP==='1' ? ()=>stop(0) : undefined});
    } else if (process.env.SC_RUN) {
        const failed = () => console.error('Diagnostic writer unavailable. Check the private output folder.');
        try {
            diagnostics = capture(process.env.SC_OUTPUT, process.env.SC_RUN, 'N', failed);
            diagnostics.emit('profile', { reason: phones ? 'cloud' : 'loopback', durationMs: 60000 });
            console.info('Local diagnostic capture requested. Check for a begin record before testing.');
        } catch { failed(); }
    }
    ({ server, shutdown, diagnosticState } = createService({
        directory: approvalDirectory, media, tls, diagnostics, profile,
        reportCleanup: event => console.info('Media cleanup', JSON.stringify(event)),
    }));
    server.listen(port, bind);
    try { await once(server, 'listening'); }
    catch { throw new Error(`Could not open the approval service port ${phones ? 8788 : 8787}.`); }
    console.log(control ? "Managed service ready." : phones
        ? 'SecureCom phone approval service on HTTPS port ' + port + '. Leave this tab open.'
        : 'SecureCom on http://127.0.0.1:8787, with local LiveKit. Simulator profile ' + enrollment + '. Leave this tab open.');
}

try { await start(); }
catch (error) {
    // Error details from applications, TLS, and SDK calls may contain configuration.
    const known = ['ML-DSA-65 requires', 'Provide private/', 'Local LiveKit did not start.', 'Could not open'];
    console.error(known.some(prefix => error.message.startsWith(prefix)) ? error.message : 'SecureCom could not start.');
    stop(1);
}
