// A separate reader for held-out single-call tests. No analyzer, reports, fixture files or network.
let input='';
for await (const chunk of process.stdin) input+=chunk;
const {streams}=JSON.parse(input);
const rows=streams.flat(), n=rows.filter(e=>e.source==='N');
const only=events=>events.length===1?events[0]:undefined;
const ref=e=>e?e.source+'/'+e.epoch.slice(0,10)+'/'+e.seq:undefined;
const known=(e,code)=>e?{code,ref:ref(e)}:{code:'unknown'};
const calls=n.filter(e=>e.kind==='created');
const target=only(calls)?.call ?? only(rows.filter(e=>e.kind==='send' && e.route==='approve' && e.source==='A'))?.call;
const authority=n.filter(e=>target && e.call===target);
const output={missing:['A','B','N'].filter(s=>!rows.some(e=>e.source===s)),
    created:known(only(calls),'created'),revocation:known(only(authority.filter(e=>e.kind==='revoked')),'revoked'),
    deletion:known(only(authority.filter(e=>e.kind==='delete' && e.reason==='confirmed')),'confirmed'),
    attempts:[],phones:[],limits:['Packet progress cannot establish speech.','Missing evidence cannot locate a transport failure.']};
for (const source of ['A','B']) {
    const events=rows.filter(e=>e.source===source);
    const phone={source};
    for (const send of events.filter(e=>e.kind==='send' && e.route==='approve')) {
        const group=rows.filter(e=>e.req===send.req && e.route==='approve');
        const one=k=>only(group.filter(e=>e.kind===k));
        const receipt=one('receipt'), decision=one('decision'), effect=one('approved');
        const applied=only(events.filter(e=>e.kind==='applied' && e.appliedRequest===send.req && e.seq>send.seq));
        const finish=one('response')??one('transport');
        const valid=receipt?.label===source && decision?.required==='verified' && effect?.call===send.call &&
            receipt.seq<decision.seq && decision.seq<effect.seq && receipt.op===effect.op && receipt.epoch===effect.epoch;
        const attempt={start:ref(send),receipt:ref(receipt),client:known(finish,finish?.kind),applied:ref(applied),
            decision:known(valid?effect:undefined,'accepted'),grant:valid?effect.granted:null,
            elapsed:finish?finish.ms-send.ms:null,optional:valid?decision.optional:null};
        if (valid) {
            const tail=one('reply')??one('aborted');
            if (tail) { attempt.server=tail.ms-receipt.ms; attempt.tail=ref(tail); }
            const peer=source==='A'?'B':'A';
            const observation=rows.find(row=>row.source===peer && row.kind==='applied' && row.call===effect.call &&
                row.peerRequired==='verified' && row.granted===effect.granted && row.appliedRequest);
            if (observation) {
                const x=rows.filter(e=>e.req===observation.appliedRequest);
                const unique=k=>only(x.filter(e=>e.kind===k));
                const [s,r,t,u]=['send','receipt','reply','response'].map(unique);
                if (s && r && t && u && r.seq>effect.seq && r.epoch===effect.epoch && observation.epoch===s.epoch &&
                    u.seq<observation.seq && r.label===peer && s.route===r.route) {
                    attempt.peer={ref:ref(observation),via:[s,r,t,u].map(ref),
                        range:[Math.floor(observation.ms+t.ms-u.ms-effect.ms-2),Math.ceil(observation.ms+r.ms-s.ms-effect.ms+2)]};
                }
            }
        }
        output.attempts.push(attempt);
    }
    const op=events.find(e=>e.kind==='permission' && e.call===target)?.op;
    for (const direction of ['incoming','outgoing']) {
        let previous;
        for (const e of events.filter(e=>e.kind===direction && e.op===op && e.packets!=null)) {
            if (previous && previous.epoch===e.epoch && previous.track===e.track &&
                previous.packets<e.packets && previous.sampleUs<e.sampleUs) {
                phone[direction]=[ref(previous),ref(e)]; break;
            }
            previous=e;
        }
    }
    for (const kind of ['permission','publish','suspend','disconnected','stopped']) {
        const event=events.find(e=>e.kind===kind && e.op===op && e.reason!=='started');
        phone[kind]=known(event,event?.reason??kind);
    }
    const ending=events.find(e=>e.call===target && e.kind==='applied' && e.ended);
    phone.ended=ref(ending);
    output.phones.push(phone);
}
console.log(JSON.stringify(output,null,2));
