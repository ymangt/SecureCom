import { performanceRows } from './performance.mjs';
import { existsSync, mkdtempSync, readFileSync, renameSync, writeFileSync, realpathSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { createHash } from 'node:crypto';
import { exchanges } from '../Backend/evidence.mjs';
const hash=data=>createHash('sha256').update(data).digest('hex');
const ref=e=>e.source+'/'+e.epoch.slice(0,10)+'/'+e.seq;
const label=s=>({A:'iPhone A',B:'iPhone B',N:'Backend'})[s];
const json=x=>JSON.stringify(x,null,2)+'\n';
const fmt=n=>n==null?'unknown':Number(n.toFixed(3))+' ms';
const escape=s=>s.replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;').replaceAll('"','&quot;').replaceAll("'","&#39;");
const headings=['Outcome and coverage','Environment','At a glance','Call by call','Where time went','Audio and termination',
    'Discrepancies','Evidence quality','Next investigation','References'];
const links=['reviewer.md','manifest.json','summary.md','timeline.txt','analysis.json'];

function describe(result,context) {
    const {files,analysis:a,manifest:m}=result;
    const all=files.flat();
    const linked=new Map();
    for (const x of exchanges(all)) {
        if (!x.linked) continue;
        const slot=x.group.find(e=>e.kind==='auth')?.slot;
        linked.set(x.send.req,{source:x.send.source,slot});
    }
    const group=new Map(), request=new Map(), operations=new Map();
    for (const e of all) {
        if (e.req) { if (!request.has(e.req)) request.set(e.req,[]); request.get(e.req).push(e); }
        if (e.call && ['created','send','applied','approved','revoked','snapshot','cleanupStart','permission','decision'].includes(e.kind)) {
            if (!group.has(e.call)) group.set(e.call,[]);
        }
        if (e.op && e.call && e.source!=='N' && e.kind==='permission') operations.set(e.epoch+'/'+e.op,e.call);
    }
    for (const e of all) group.get(e.call??operations.get(e.epoch+'/'+e.op))?.push(e);
    const sections=headings.map((title,i)=>({title:(i+1)+'. '+title,lines:[]}));
    const [out,env,glance,detail,time,audio,issues,quality,next,refs]=sections.map(s=>s.lines);
    const inventory=context.inventory??[];
    const external=context.variant==='standard';
    if (external) {
        m.warnings=m.warnings.filter(w=>!/^missing source [AB]$/.test(w));
        out.push('Standard Release · external observations and backend only. App logs are disabled by design.');
    }
    const compromised=inventory.filter(l=>!l.external).some(l=>l.status!=='verified' || l.conflict || l.loss || l.failed || l.mismatch || l.attach || l.earlyStop ||
        !m.sources.some(e=>e.epoch===l.epoch && e.source===l.source && e.clean));
    const clean=(context.expected??['A','B','N']).every(s=>inventory.some(l=>l.source===s && l.received))
        && inventory.length===files.length && !compromised &&
        !m.warnings.some(w=>/sequence gap|unclean|missing provenance|drops |truncated|inconsistent participant|missing source|cycle|contradictory ordering|conflicting snapshot/.test(w));
    m.coverage=!all.length?'unusable':clean?'complete':'partial';
    if (external && !compromised && m.sources.some(x=>x.source==='N') &&
        ['A','B'].every(s=>context.observations?.segments.some(x=>x.source===s && x.samples.length)))
        m.coverage='external';
    m.calls=0;
    m.live=all.some(e=>e.kind==='cutoff' && e.running);
    for (const file of files) {
        const first=file[0], last=file.at(-1);
        const status=file.findLast(e=>['sample','stopped','publish','input'].includes(e.kind));
        const applied=file.findLast(e=>['applied','render'].includes(e.kind) && e.call);
        // A force-quit can leave both call and mic flags true in the last
        // sample. Only supersede them for a verified exit and a clean later
        // launch that observed the same call end. Keep all original warnings.
        const index=inventory.findIndex(x=>x.source===first.source && x.epoch===first.epoch);
        const visit=inventory[index];
        const superseded=context.mode==='simulator' && visit?.interrupted && visit.exit<=visit.requested &&
            applied?.call && inventory.slice(index+1).some(x=>x.source===first.source && x.status==='verified' &&
                files.some(f=>f[0].epoch===x.epoch && f.at(-1).kind==='end' &&
                    f.some(e=>['applied','render'].includes(e.kind) && e.call===applied.call && e.ended)));
        const audioOpen=status && (status.live || status.mic || status.reason==='unconfirmed' ||
            (status.kind==='publish' && status.reason!=='failure') || (status.kind==='input' && status.reason==='success'));
        if (!superseded && (audioOpen || applied?.ended===false)) m.live=true;
        if (superseded) quality.push(label(first.source)+' · previous process exited. A later launch observed the call end. The interrupted log is incomplete.');
        env.push(label(first.source)+(first.version?' · app '+first.version:'')+' · '+(first.mode??'mode unknown')+' · '+(first.source==='N'?'Node ':'OS ')+(first.os??'unknown')+
            ' · build '+(first.build??'unavailable')+' · '+ref(first));
        quality.push(label(first.source)+' · '+file.length+' events through '+ref(last)+' · '+
            (last.kind==='end'?'closed with '+last.drops+' reported drops':'unexpected end, cause unknown. Unflushed tail unknown.'));
        if (first.source!=='N') {
            const points=a.order.filter(x=>x.ref.startsWith(first.source+'/'+first.epoch.slice(0,10)+'/') && x.aligned);
            const widths=points.map(x=>x.aligned.high-x.aligned.low).sort((x,y)=>x-y);
            quality.push(label(first.source)+' · '+points.length+'/'+file.length+' aligned · median width '+
                fmt(widths[Math.floor(widths.length/2)])+' · widest '+fmt(widths.at(-1))+' · oldest nearest sample '+
                fmt(points.length?points.reduce((max,x)=>Math.max(max,x.aligned.ageMs),0):undefined));
        }
    }
    for (const l of inventory) {
        quality.push(label(l.source)+' · '+(l.epoch?.slice(0,10)??'launch unconfirmed')+' · '+l.status+
            (l.earlyStop?' · backend stopped before the recording ended':'')+
            (l.attach?' · joined in progress, earlier activity unavailable':'')+
            (l.mismatch?' · installed build changed':'')+(l.overlap?' · possible transfer overlap':'')+
            (l.exit?' · observed process exit':'')+(l.reason?' · '+l.reason:'')+
            (l.failed?' · writer failure':'')+(l.manual?' · manual recovery':'')+
            (l.interrupted?' · interrupted simulator log recovered before stop':l.verified && !l.earlyStop?' · verified '+fmt(l.verified-l.requested)+' after Mac stop':''));
        if (l.controlBytes) quality.push(label(l.source)+' · '+l.controlBytes+' bytes of control request bodies, excluding headers and TLS.');
    }
    const missing=(external?['N']:['A','B','N']).filter(s=>!m.sources.some(x=>x.source===s));
    out.push('Evidence coverage · '+m.coverage+(missing.length?' · missing '+missing.map(label).join(', '):'')+
        (!context.inventory?' · expected launch inventory unavailable':''));
    if (!all.length) out.push('Collection failed. No validated events. Check local files, authorize recovery and retry.');
    if (compromised) out.push('Check the launch inventory below for late joins, losses or absent files. A participant without an acknowledged stop may still be recording.');
    out.push('Recording evidence · '+(a.offsets.length?a.offsets.length+' reviewed marker observations. See References for alignment limits.':'no reviewed marker observations.'));
    out.push('Timing · '+(m.warnings.some(w=>w.includes('contradictory ordering'))?'conflicting order, cross-source estimates withheld':a.samples.length?a.samples.length+' bounded exchange'+(a.samples.length===1?'':'s')+', '+a.rejected.length+' excluded':'no cross-device calibration')+
        '. Overlapping ranges leave order uncertain unless a causal link resolves it.');
    for (const e of all.filter(e=>e.source==='N' && e.kind==='cutoff')) {
        const count=e.count;
        audio.push(ref(e)+' · Outstanding backend cleanups at cutoff · '+(count??'unknown'));
        if (count!==0) issues.push(ref(e)+' · Provider cleanup unresolved at cutoff.');
    }
    if (context.observations?.release) {
        const {provider,enrollment}=context.observations.release;
        audio.push(provider ? 'Local LiveKit after the trial · '+provider.rooms+' rooms, '+provider.participants+
            ' participants, '+provider.microphones+' active microphones.' : 'Final local LiveKit counts unavailable.');
        audio.push('Enrollment continuity · '+enrollment+'. See the separate release results for acceptance.');
    }
    if (m.live) out.unshift('Call or microphone may still be active at cutoff. Stop Test does not hang up. Later changes are unknown.');
    if (m.sources.filter(s=>s.source==='N').length>1) issues.push('Multiple backend recording periods. Calls and cleanup may be lost on service restart. No shared clock origin assumed.');
    const profile=all.find(e=>e.kind==='profile');
    env.push('Analysis '+m.analysisVersion+' · provider '+(profile?.reason??'unknown')+' · '+(context.probes?'isolated probes enabled':'ordinary exchanges unless marked calibrate'));
    env.push('Challenge lifetime begins at issuance. The pair deadline begins with first acceptance. Token lifetime is separate. Enforcement may follow a deadline.');
    const effects=new Map();
    for (const e of a.effects) {
        if (!effects.has(e.decision)) effects.set(e.decision,[]);
        effects.get(e.decision).push(e);
    }
    const attempts=new Map(a.approvals.map(x=>[x.start,x]));
    const rank=new Map(a.order.map(({ref},i)=>[ref,i]));
    const ordered=[...group].map(([call,rows])=>[call,rows.sort((x,y)=>rank.get(ref(x))-rank.get(ref(y)))]);
    ordered.sort((x,y)=>rank.get(ref(x[1][0]))-rank.get(ref(y[1][0])));
    for (const [call,rows] of ordered) {
        const decisions=rows.filter(e=>e.kind==='approved');
        const grant=decisions.find(e=>e.granted), revoke=rows.find(e=>e.kind==='revoked');
        const created=rows.find(e=>e.kind==='created');
        const historical=!created && !revoke && !decisions.length && !rows.some(e=>e.kind==='send' && e.route!=='state') &&
            rows.some(e=>e.ended);
        const title=(historical?'Earlier state':'Call '+(++m.calls))+' · '+call.slice(0,10);
        const line=title+' · '+(grant?'access granted '+ref(grant):'grant not established')+' · '+
            (revoke?'revoked ('+(revoke.termination??revoke.reason??'cause unknown')+') '+ref(revoke):
            historical?'ended before observed state':'end unknown');
        out.push(line);
        detail.push(line);
        const evidence = a.attempts?.find(item=>item.call===call);
        if (evidence) {
            const note = title+' · Peer acceptance · '+evidence.verdict+
                (evidence.off?' · Both apps reported audio off through stop.':' · Audio off through stop unconfirmed.');
            out.push(note);
            audio.push(note+' Check the independent permission, service and provider results.');
            for (const phone of evidence.endpoints) {
                detail.push(label(phone.source)+' · '+(phone.accepted ? 'peer ACCEPT '+phone.checkpoint :
                    phone.coverage ? 'peer ACCEPT unconfirmed' : 'incomplete attempt interval'));
            }
        }
        if (!created) detail.push('Call creation outside available evidence.');
        for (const e of rows) {
            const key=ref(e);
            if (e.kind==='send' && e.route==='approve') {
                const attempt=attempts.get(key);
                const linked=attempt?.authority!=='unknown' && attempt;
                const events=request.get(e.req)??[];
                const decoded=events.filter(x=>x.kind==='decoded' && x.epoch===e.epoch && x.seq>e.seq);
                const app=rows.filter(x=>decoded.length===1 && x.appliedRequest===e.req && x.epoch===e.epoch && x.seq>decoded[0].seq
                    && ['call','ended','granted','required','peerRequired','optional','peerOptional','termination','closure','removal']
                        .every(k=>x[k]===decoded[0][k]));
                const discarded=events.find(x=>x.kind==='discarded');
                const msg=key+' · '+label(e.source)+' attempted approval '+e.req+' · authority '+(attempt?.authority??'unknown')+
                    ' · client '+(attempt?.client==='transport'?'transport failure, no HTTP response':attempt?.client??'unknown')+
                    (discarded?' · discarded '+ref(discarded):app.length===1 && attempt?.client==='response'?' · applied '+ref(app[0]):' · direct application unknown');
                detail.push(msg);
                if (!linked || attempt.client!=='response') issues.push(msg+'. Check later state. A transport failure cannot locate a lost response.');
            }
            if (['created','approved','revoked','reject','decision','issued','tokenIssue','consumed'].includes(e.kind)) {
                const owner=linked.get(e.req);
                const slot=e.slot??owner?.slot;
                const message=key+' · '+e.kind+(owner?' · '+label(owner.source):e.label?' · request source unconfirmed':'')+(slot?' for slot '+slot:'')+(e.reason?' '+e.reason:'')+
                    (e.required?' · required '+e.required+' · optional '+(e.optional??'unknown'):'')+
                    (e.granted!=null?' · room '+(e.granted?'granted':'locked'):'')+
                    (e.deadline?' · deadline '+e.deadline:'')+(e.durationMs?' · window '+fmt(e.durationMs):'');
                detail.push(message);
                if (['approved','revoked','created'].includes(e.kind)) {
                    glance.push(message);
                    for (const source of ['A','B']) {
                        const effect=effects.get(key)?.find(x=>x.applied.startsWith(source+'/'));
                        const attempt=effect && request.get(effect.request)?.find(x=>x.kind==='send');
                        detail.push(effect ? label(source)+' applied matching state '+effect.applied+' via '+(attempt?attempt.route+' '+ref(attempt):'unknown request')+
                            ' after '+effect.low+'–'+effect.high+' ms, including any polling wait.' : label(source)+' application time unresolved.');
                    }
                }
            }
            if (['permission','publish','disconnected','suspend','stopped','engine','cleanupResult','remove','delete','reconnect'].includes(e.kind))
                audio.push(title+' · '+key+' · '+e.kind+' '+(e.reason??'')+(e.attempt!=null?' · attempt '+e.attempt:'')+(e.retryMs?' · retry in '+fmt(e.retryMs):''));
            if (e.kind==='stopped') {
                const end=rows.find(x=>x.epoch===e.epoch && x.kind==='applied' && x.ended);
                if (end && e.seq<end.seq) glance.push(label(e.source)+' observed local stop ('+e.reason+') '+key+
                    ' before applying the end '+ref(end)+' by '+fmt(end.ms-e.ms)+'. These signals have different meanings.');
            }
        }
        if (decisions.length>=2 && decisions[0].epoch===decisions[1].epoch)
            time.push('Accepted approvals '+ref(decisions[0])+' and '+ref(decisions[1])+' were '+fmt(decisions[1].ms-decisions[0].ms)+' apart. The gap may include automation, scheduling or user interaction.');
    }
    if (!group.size && all.length) out.push('No call identified in available evidence.');
    for (const e of all) {
        const key=ref(e);
        if (['tap','intent','refused','storage','eligibility','installation','binding','restoredEnd','unlock','audioIntent'].includes(e.kind))
            glance.push(label(e.source)+' · '+key+' · '+e.kind+' '+(e.reason??'')+(e.slot?' · slot '+e.slot:''));
        if (['input','worker','engine','disconnect','interruption','routeChange','path'].includes(e.kind))
            audio.push(label(e.source)+' · '+key+' · '+e.kind+' '+(e.reason??'')+
                (e.mic==null?'':' · microphone '+(e.mic?'published':'unpublished'))+(e.running==null?'':' · engine '+(e.running?'running':'stopped')));
        if (['signature','verification','key'].includes(e.kind)) time.push(ref(e)+' · '+e.kind+' '+e.reason+' · '+fmt(e.durationMs));
        if (['discarded','transport','stale','failed','refused','interruption'].includes(e.kind) || e.reason==='unconfirmed')
            issues.push(ref(e)+' · '+e.kind+' · '+(e.reason??'unknown'));
    }
    for (const f of a.findings.filter(x=>/ (incoming|outgoing) (progress|replacement|reset|plateau)/.test(x))) audio.push(f);
    glance.sort((x,y)=>{
        const index=s=>rank.get(s.match(/[ABN]\/[0-9a-f]{10}\/\d+/)?.[0])??Infinity;
        return index(x)-index(y);
    });
    if (all.length) audio.push('A rising count on one track supports packet progress. Speech, the last audible sample and system microphone indicator require independent checks. Room deletion cannot prove old-token rejection.');
    for (const source of ['A','B']) {
        const watches=all.filter(e=>e.source===source && e.kind==='watch');
        if (!watches.length) continue;
        const count=reason=>watches.filter(e=>e.reason===reason).length;
        const reads=all.filter(e=>e.source===source && e.kind==='send' && e.route==='state' && !e.op).length;
        time.push(label(source)+' · '+reads+' routine state reads · '+count('started')+' change waits started · '+
            count('change')+' change notifications · '+count('heartbeat')+' periodic checks. A wait can span capture boundaries.');
    }
    const polls=a.delays.filter(x=>x.stage==='poll wait to next state request');
    for (const source of ['A','B']) {
        const waits=polls.filter(x=>x.start.startsWith(source+'/')).sort((a,b)=>a.elapsedMs-b.elapsedMs);
        if (!waits.length) continue;
        const longest=waits.at(-1);
        const median=(waits[Math.floor((waits.length-1)/2)].elapsedMs+waits[Math.floor(waits.length/2)].elapsedMs)/2;
        time.push(label(source)+' · '+waits.length+' poll waits to next state request · median '+fmt(median)+
            ' · longest '+fmt(longest.elapsedMs)+' at '+longest.start+' → '+longest.end+'. Individual intervals in analysis.json.');
    }
    for (const d of a.delays.filter(x=>(x.stage && x.stage!=='poll wait to next state request') || ['approve','challenge','hangup','token','register'].includes(x.route)))
        time.push(d.start+' → '+(d.end??'unknown')+' · '+(d.stage??d.route)+' · '+fmt(d.elapsedMs)+
            (d.serverMs==null?'':' including '+fmt(d.serverMs)+' server work')+(d.outcome==null?'':' · '+d.outcome));
    for (const d of a.delays.filter(x=>x.route==='state' && x.elapsedMs!=null && x.elapsedMs>=250))
        time.push(d.start+' → '+d.end+' · state exchange '+fmt(d.elapsedMs)+' including '+fmt(d.serverMs)+' server work.');
    if (all.length) time.unshift('Intervals overlap. Do not sum them. Signing includes construction and excludes key reads. HTTP includes scheduling. See analysis.json for every exchange.');
    for (const warning of m.warnings) quality.push(warning);
    for (const x of a.rejected) quality.push(x.start+' excluded · '+x.reason);
    for (const os of m.osReports??[]) quality.push(os.source+' · '+os.category+' · '+os.match+' · '+os.wall+' Unix ms');
    for (const o of a.observations) refs.push(o.ref+' · operator observed '+o.code);
    for (const o of a.offsets) refs.push(o.ref+' · segment '+o.segment+' · frame PTS '+fmt(o.ptsMs)+' · '+o.alignment+
        ' · withheld error '+fmt(o.checkMs)+' · nearby frame '+fmt(o.frameMs));
    if (!a.offsets.length) refs.push('No reviewed frame anchors. Render callbacks cannot establish display time.');
    if (!clean) next.push('Reconcile missing launches and local files. Recover the original epoch and compare the next revision before attributing silence to a crash.');
    if (issues.length) next.push('Inspect '+issues[0].split(' ')[0]+' and its request or operation. Repeat with a delay at one boundary. Compare the backend decision and subsequent polling.');
    const slowest=a.effects.slice().sort((a,b)=>b.high-a.high)[0];
    if (slowest) next.push('Check '+slowest.decision+' → '+slowest.applied+'. Compare the preceding notification or poll wait with server handling.');
    refs.push('A and B identify phones, N the backend. Each reference adds a recording epoch prefix and sequence. PTS means presentation timestamp. See reviewer.md for the full guide.');
    for (const section of sections) if (!section.lines.length) section.lines.push('Unavailable or not exercised.');
    a.sections=sections;
    a.version=m.analysisVersion;
    return sections;
}

export function publish(out,result,context={}) {
    const {manifest:m,files,analysis:a}=result;
    const parent=realpathSync(dirname(out));
    if (existsSync(out) || parent.includes('/Backend/private')) throw Error('unsafe output');
    const stage=mkdtempSync(join(parent,'.review-'));
    const save=(name,data)=>{ writeFileSync(join(stage,name),data,{mode:0o600,flag:'wx',flush:true}); m.hashes[name]=hash(data); };
    Object.assign(m,{reportVersion:2,analysisVersion:'2.0',revision:context.revision??1,parent:context.parent??null,
        test:context.number??null,inventory:context.inventory??null,expected:context.expected??['A','B','N'],osReports:context.osReports??[],
        configuration:{variant:context.variant,image:context.image,maximumMs:context.duration??null,probes:context.probes??null,queue:128,highWaterBytes:131072,eventCap:30000},
        provenance:{analyzerNode:process.versions.node,toolchain:'unavailable',dependencyVersions:'unavailable unless independently recorded'},
        hashes:{}});
    if (context.inventory) {
        try {
            const lock=JSON.parse(readFileSync(new URL('../Backend/package-lock.json',import.meta.url)));
            const sdk=lock.packages['node_modules/livekit-server-sdk'].version;
            if (/^\d+\.\d+\.\d+$/.test(sdk)) m.provenance.controllerServerSDKPin=sdk;
        } catch { /* Missing provenance remains explicit. */ }
    }
    const sections=describe(result,context);
    const title='SecureCom · '+(m.test?'Test '+String(m.test).padStart(4,'0'):'Offline review')+' · '+m.run.slice(0,8)+' · revision '+m.revision;
    for (const events of files) save(events[0].source+'-'+events[0].epoch+'.ndjson',events.map(e=>JSON.stringify(e)+'\n').join(''));
    save('reviewer.md',readFileSync(new URL('../docs/reviewer.md',import.meta.url)));
    save('summary.md',result.summary);
    if (files.length) save('timeline.txt',result.timeline);
    if (context.observations) {
        save('performance.json',JSON.stringify(context.observations));
        a.performance=performanceRows(result,context.observations);
    }
    save('analysis.json',json(a));
    const refs=links.filter(x=>files.length || x!=='timeline.txt').concat(Object.keys(m.hashes).filter(x=>x.endsWith('.ndjson')));
    save('Report.md','# '+title+'\n\n'+sections.map(s=>'## '+s.title+'\n\n'+s.lines.map(x=>'- '+x).join('\n')).join('\n\n')+
        '\n\n'+refs.map(path=>'['+path+']('+path+')').join(' · ')+'\n');
    const html='<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">'+
        '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; style-src \'unsafe-inline\'"><title>'+escape(title)+'</title>'+
        '<style>:root{color-scheme:light dark}body{font:17px/1.55 system-ui;max-width:58rem;padding:3vw;margin:auto;overflow-wrap:anywhere}a{color:LinkText}h1{font-size:1.65rem}h2{font-size:1.3rem;border-top:1px solid #888;padding-top:1em}li{margin:.65em 0}nav{display:flex;flex-wrap:wrap;gap:.8rem}section:first-of-type{border-left:4px solid #388d93;padding-left:1rem}li::marker{color:#56898e}</style>'+
        '<main><h1>'+escape(title)+'</h1><nav>'+sections.map((s,i)=>'<a href="#s'+i+'">'+escape(s.title)+'</a>').join('')+'</nav>'+
        sections.map((s,i)=>'<section id="s'+i+'"><h2>'+escape(s.title)+'</h2><ul>'+s.lines.map(x=>'<li>'+escape(x)+'</li>').join('')+'</ul></section>').join('')+
        '<nav>'+refs.map(path=>'<a href="'+path+'">'+path+'</a>').join('')+'</nav></main></html>';
    save('Report.html',html);
    writeFileSync(join(stage,'manifest.json'),json(m),{mode:0o600,flag:'wx',flush:true});
    if (existsSync(out)) throw Error('occupied');
    renameSync(stage,out);
}
