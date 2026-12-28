// Private Mac socket only. Only a service launched by the controller offers shutdown.
import { AsyncLocalStorage } from 'node:async_hooks';
import { join } from 'node:path';
import { capture, requireBackendBuild } from './diagnostics.mjs';
import { localServer, directory, childPath, requireOK, hex, id } from '../DiagnosticsCollector/private.mjs';

export function managed(root, phones, describe, initial, isReady = () => true, lifecycle) {
    const owner = new AsyncLocalStorage();
    const boot = id(), build=requireBackendBuild();
    let active, last, timer;
    const current = () => (owner.getStore() ?? active)?.log;
    const adapter = {
        scope: fn => owner.run({ log:active?.log },fn),
        request: (...args) => current()?.request(...args),
        call: key => current()?.call(key),
        emit: (...args) => current()?.emit(...args),
        get calibrating() { return !!current(); },
        close: async () => { socket.close(); return seal('shutdown'); },
    };
    async function seal(reason) {
        const session = active;
        if (!session) return last;
        clearTimeout(timer);
        active = undefined;
        session.log.emit('cutoff',{...describe(),reason});
        const ok = await session.log.close(reason);
        last = { ...session.info, closed:true, failed:!ok };
        return last;
    }
    function commandHandler(command) {
        const { action, run, launch, until } = command;
        const base = { protocol:1, boot, build, phones, ready:isReady(),
            ...(phones ? {host:lifecycle?.bind} : {}), approval:lifecycle?.approval, media:lifecycle?.media,
            port:lifecycle?.port, enrollment:phones?undefined:lifecycle?.enrollment, canStop:!!lifecycle?.shutdown };
        if (action === 'shutdown') {
            requireOK(lifecycle?.shutdown && command.boot===boot && isReady(),'backend-changed');
            return lifecycle.shutdown().then(drained=>({boot,drained,last}));
        }
        if (action === 'status') return { ...base, callRunning:describe().running, active:active && {...active.info,...active.log.health()}, last };
        requireOK(hex(run) && hex(launch));
        if (active) requireOK(active.info.launch === launch && active.info.run === run, 'busy');
        if (action === 'mark' && active && Number.isSafeInteger(command.mark) && command.mark>0) {
            active.log.emit('marker',{mark:command.mark});
            return active.info;
        }
        if (action === 'stop') {
            requireOK(active || (last?.launch === launch && last.run === run), 'wrong-session');
            return seal('remote');
        }
        requireOK(action === 'start' && Number.isSafeInteger(until) && until > Date.now()
            && until <= Date.now()+14400000 && last?.launch !== launch);
        if (!active) {
            const folder = directory(join(childPath(root,run),'node'));
            const info = { run, launch, boot };
            const log = capture(folder,run,'N',()=>{ info.failed = true; });
            Object.assign(info,{epoch:log.epoch, build:log.build});
            active = { info, log };
            log.emit('profile',{reason:phones?'cloud':'loopback',durationMs:60000});
            log.emit('onset',{reason:command.attach?'attached':'started', ...describe()});
            timer = setTimeout(()=>seal('expired'),until-Date.now());
        }
        return active.info;
    }
    const socket = localServer(join(directory(root),'approval.sock'),commandHandler);
    if (initial) {
        try { commandHandler(JSON.parse(initial)); } catch { console.error('Capture not armed.'); }
    }
    socket.on('error',()=>console.error('Local capture interface unavailable.'));
    return adapter;
}
