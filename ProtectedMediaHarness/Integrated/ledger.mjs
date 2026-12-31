// Only fixed-size digests, counters and optional stop timings leave the synthetic simulator.
// The server reports its own observations after hop decryption. Neither
// keys nor media payloads belong in this driver or its failure messages.
import {RelayReceipts,SocketReceipts} from '../Mandatory/receipts.mjs';

function require(ok,stage) {
    if(!ok) {
        const failure=Error('coverage');
        failure.receiptStage=stage;
        throw failure;
    }
}
// These are monotonic nanoseconds on a single simulator. Compare them without
// converting to Number. Neither the clocks nor packet digests enter the report.
function interval(data,offset) {
    const start=data.readBigUInt64BE(offset+2),end=data.readBigUInt64BE(offset+10);
    require(start>0n && end>=start && data.subarray(offset+18,offset+42).every(b=>b===0),'clock-fields');
    return {start,end};
}

function parse(data,timed,generations) {
    require(Buffer.isBuffer(data) && data.length && data.length%42===0 && data.length<=42*24000,'length');
    const rows=[],stops=[];
    for(let i=0;i<data.length;i+=42) {
        const g=data[i],kind=data[i+1],ordinal=data.readUInt32BE(i+2),us=data.readUInt32BE(i+6);
        if(timed && kind===19) {
            require(g===stops.length+1 && g<=generations,'stop-order');
            const stop=interval(data,i);
            require(!stops.length || stops.at(-1).end<=stop.start,'stop-chronology');
            stops.push(stop);
            continue;
        }
        require(!stops.length,'stop-trailer');
        require(g>=1 && g<=generations && [1,2,3,4,6,7,8,9,11,12,13,14,15,16].includes(kind),'late-or-invalid');
        require((kind===2 || ordinal===0) && us!==0xffffffff &&
            (us===0 || [2,3,7,8,12,13].includes(kind)),'fields');
        const row={g,kind,ordinal,us,id:data.toString('hex',i+10,i+42)};
        if(timed && kind===4) {
            i+=42;
            require(data[i]===g && data[i+1]===18,'send-clock');
            row.handoff=interval(data,i);
        }
        rows.push(row);
    }
    require(!timed || stops.length===generations,'stop-count');
    return {rows,stops};
}

// The two stop intervals need not overlap. Equality is ambiguous. A handoff
// completed before the peer stopped can still be in transit at that stop.
// For each lost frame keep only its distance from the peer's stop. A positive
// beforeNs finished ahead of that stop. A positive afterNs started behind it.
function order(sent,missed,local,peer,g,opened) {
    const own=local[g-1],other=peer[g-1];
    const all={before:0,overlap:0,after:0},missing={...all};
    const lost=[];
    let localOverlap=0;
    for(const {id,handoff} of sent) {
        require(g===1 || handoff.start>=local[g-2].end,'old-generation');
        require(handoff.start<=own.end,'after-local-stop');
        if(handoff.end>=own.start) localOverlap++;
        const when=handoff.end<other.start?'before':handoff.start>other.end?'after':'overlap';
        require(when!=='after' || !opened.has(id),'opened-after-stop');
        all[when]++;
        if(!missed.has(id)) continue;
        missing[when]++;
        lost.push({beforeNs:Number(other.start-handoff.end),afterNs:Number(handoff.start-other.end)});
    }
    return {all,missing,localOverlap,lost};
}

function percentiles(rows) {
    const v=rows.map(r=>r.us).sort((a,b)=>a-b);
    return [50,95,99].map(p=>v[Math.ceil(v.length*p/100)-1]);
}

function socketCapture(headers) {
    const ticks=new Map(),socket=new SocketReceipts();
    require(headers.length%12===0,'socket-framing');
    socket.ingest(headers);
    for(let i=0;i<headers.length;i+=12) {
        const id=headers.readUInt32BE(i+8)*65536+headers.readUInt16BE(i+2);
        require(!ticks.has(id),'socket-reuse');
        ticks.set(id,headers.readUInt32BE(i+4));
    }
    return {
        consume(_,input) {
            require(input,'absent-ingress');
            const key=input.source*65536+input.sequence;
            require(ticks.has(key),'missing-socket');
            socket.consume({senderSource:input.source,senderTimestamp:ticks.get(key),passes:1},input,false);
            ticks.delete(key);
        },
        finish() { socket.finish();require(!ticks.size,'extra-socket'); }
    };
}

export function audit(evidence,server,headers,generations,timed=false) {
    require(evidence.length===2 && Number.isInteger(generations) && generations>0 && generations<=8,'clients');
    const clients=evidence.map(data=>parse(data,timed,generations));
    const rows=clients.map(c=>c.rows);
    const blanks=rows.flatMap(records=>records.filter(r=>r.kind===1).map(r=>Buffer.from(r.id,'hex').toString('base64')));
    const relay=new RelayReceipts();
    relay.begin(blanks);
    relay.ingest(server);
    const socket=socketCapture(headers);
    const inbound=new Map();
    for(let i=0;i+39<=server.length;i+=39) {
        if(server[i]===7) {
            const id=server.toString('hex',i+7,i+39);
            require(!inbound.has(id),'repeated-input');
            inbound.set(id,{source:server.readUInt32BE(i+1),sequence:server.readUInt16BE(i+5)});
        }
    }
    const totals=[];
    const known=new Set();
    for(let g=1;g<=generations;g++) for(let slot=0;slot<2;slot++) {
        const only=(i,...kinds)=>rows[i].filter(r=>r.g===g && kinds.includes(r.kind));
        const sealed=only(slot,2), sent=only(slot,4), rejected=only(slot,6), dropped=only(slot,3);
        const received=only(1-slot,7,8), opened=only(1-slot,7), inserted=only(1-slot,9);
        const withheld=only(1-slot,8), before=only(slot,1), after=only(1-slot,1);
        require(before.length===1 && after.length===1 && sent.length>2 && inserted.length>0 && withheld.length>=2,
            'empty-boundary');
        require(only(slot,12).every(r=>r.id===before[0].id),'blank-digest');
        const source=new Set();
        for(const [i,r] of sealed.entries()) {
            require(!known.has(r.id) && r.ordinal===i,'counter-reuse');
            known.add(r.id);
            source.add(r.id);
        }
        const passages=new Map();
        let sentOnce=0,serverWrites=0,irregular=0,unwritten=0;
        for(const {id} of sent) {
            require(source.has(id) && !passages.has(id),'unknown-or-duplicate-send');
            socket.consume(null,inbound.get(id));
            const delivery=relay.lookup(id,true,'disconnect');
            require(delivery.copies>=0,'server-result');
            passages.set(id,delivery.copies);
            if(delivery.copies!==1) ++irregular;
            if(!delivery.copies) ++unwritten;
            serverWrites+=delivery.copies;
            sentOnce++;
        }
        for(const id of passages.keys()) source.delete(id);
        for(const {id} of rejected) require(source.delete(id),'rejection');
        require(!source.size,'unaccounted-seal');
        for(const {id} of received) {
            require(passages.get(id)>0,'receive-without-write');
            passages.set(id,passages.get(id)-1);
        }
        // Count frames that never arrived, whether or not the server wrote them.
        const arrived=new Set(received.map(r=>r.id));
        const missed=new Set(sent.map(r=>r.id).filter(id=>!arrived.has(id)));
        const tail=sent.findIndex(r=>missed.has(r.id));
        const tailOnly=tail<0 || sent.slice(tail).every(r=>missed.has(r.id));
        const authorized=new Set(opened.map(r=>r.id));
        const timing=timed?order(sent,missed,clients[slot].stops,clients[1-slot].stops,g,authorized):undefined;
        require(authorized.size===opened.length,'replayed-plaintext');
        for(const {id} of [...inserted,...only(1-slot,11)]) require(authorized.delete(id),'unauthorized-insert');
        require(!authorized.size && !only(1-slot,11).length,'missing-insert');
        const encoded=only(slot,14).length, droppedBeforePacer=only(slot,15).length, submitted=only(slot,16).length;
        const heldAtSource=only(slot,13).length;
        const queueDrops=droppedBeforePacer-dropped.length-heldAtSource;
        require(encoded===droppedBeforePacer+submitted && submitted===sealed.length && queueDrops>=0,'encoder-gap');
        totals.push({g,slot:slot+1,encoded,droppedBeforePacer,submitted,queueDrops,sealAttempts:sealed.length+dropped.length,gateRefusals:dropped.length,
            heldAtSource,tailOnly,
            ...(timed?{timing}:{}),
            sealed:sealed.length,unsent:rejected.length,sent:sentOnce,serverWrites,
            irregular,unwritten,unreceived:missed.size,received:received.length,withheld:withheld.length,inserted:inserted.length,
            sealUs:percentiles(sealed),openUs:percentiles(opened)});
    }
    require(rows.every(records=>records.every(r=>r.g<=generations)),'unexpected-generation');
    const extras=relay.closeout();
    socket.finish();
    require(rows.flat().filter(r=>r.kind===12).length<=extras.writes,'blank-without-write');
    return {totals,blanks:extras};
}

// The packaged client keeps sending until shutdown. Look for a matched
// snapshot in the same Opus turn on both sides before asking it to stop.
export class PackageCheckpoint {
    #last;
    #before;
    #advanced=[-Infinity,-Infinity];
    #counts={polls:0,fresh:0,matched:0};

    constructor(start,output) {
        this.limit=start+250;
        this.#before=start;
        this.#last=output.map(o=>o.sent);
    }

    observe(output,start,now) {
        // Only the preceding poll's start is a safe lower bound on when
        // a newly reported send could have occurred.
        for(const [i,o] of output.entries()) if(o.sent>this.#last[i]) {
            this.#advanced[i]=this.#before;
            this.#last[i]=o.sent;
        }
        this.#before=start;
        const fresh=this.#advanced.every(t=>now-t<16);
        const matched=output.every((o,i)=>o.sent===this.#last[i] && o.submitted===o.sent &&
            o.sealed===o.sent && o.sent===output[1-i].received && o.inserted>0);
        this.#counts.polls++;
        if(fresh) this.#counts.fresh++;
        if(matched) this.#counts.matched++;
        return now<this.limit && fresh && matched;
    }

    counts() { return {...this.#counts}; }
}

// An immediate stop never waits for delivery. Its last frames can still be in
// transit when the other phone stops, or be sent before this phone stops too.
// The transit limit is the measured send-to-receive time. The other limit is one
// audio frame plus any gap the test itself planned between the two stops.
const TRANSIT_NS=400_000, FRAME_NS=20_000_000;
export function delivery(row,plannedMs=0) {
    const {unreceived,irregular,unwritten,tailOnly,timing}=row;
    if(!unreceived) return irregular?'unexplained':'complete';
    const explained=tailOnly && irregular===unwritten && timing?.lost.length===unreceived &&
        timing.lost.every(t=>t.beforeNs<=TRANSIT_NS && t.afterNs<=plannedMs*1e6+FRAME_NS);
    return explained?'explained':'unexplained';
}

// An explained tail is allowed and stays recorded as missing.
export function requireStopped(result,plannedMs) {
    for(const row of result.totals) {
        require(delivery(row,plannedMs)!=='unexplained' && row.sent===row.received+row.unreceived &&
            row.received===row.withheld+row.inserted,'downstream-gap');
    }
}

// A controlled ending waits for delivery, so every frame has to arrive.
// Keep the diagnostic counts available when a run itself is incomplete.
export function requireComplete(result) {
    for(const row of result.totals) {
        require(!row.irregular && !row.unreceived && row.sent===row.serverWrites &&
            row.received===row.withheld+row.inserted,'downstream-gap');
    }
}

// The package has no digest or key observer. Correlate its terminal counts
// with the server's independent ingress, header and write evidence only.
// A canonical header does not establish successful authentication or play.
export function auditPackage(server,headers,generations) {
    require(server.length>0 && server.length%39===0 && server.length<=39*65536,'external-framing');
    const socket=socketCapture(headers), relay=new RelayReceipts();
    const blanks=new Set(), shape=new Map(), inputs=new Map(), forwarded=[];
    for (let i=0;i<server.length;i+=39) {
        const kind=server[i], a=server.readUInt32BE(i+1), b=server.readUInt16BE(i+5);
        const id=server.toString('hex',i+7,i+39);
        if(kind===8) {
            require(a===1 && b===0,'external-indicator');
            blanks.add(id);
        } else if(kind===9 || kind===10) {
            require(!shape.has(id) && a>0 && a<=2**20 && b>=18 && b<=1020,'external-header');
            shape.set(id,{slot:kind-9,counter:a-1});
        } else {
            require(kind!==11,'clear-or-unsupported');
            require(kind>=1 && kind<=7,'external-kind');
            if(kind===7) {
                require(!inputs.has(id),'external-repeat');
                inputs.set(id,{source:a,sequence:b});
            }
            forwarded.push(server.subarray(i,i+39));
        }
    }
    require(blanks.size===1 && shape.size===inputs.size,'external-coverage');
    relay.begin([...blanks].map(id=>Buffer.from(id,'hex').toString('base64')));
    relay.ingest(Buffer.concat(forwarded));
    const groups=[new Map(),new Map()];
    for (const [id,input] of inputs) {
        require(shape.has(id),'external-unclassified');
        const {slot,counter}=shape.get(id);
        socket.consume(null,input);
        const path=relay.lookup(id,false,'disconnect');
        require(path.copies===1,'external-writer');
        const streams=groups[slot];
        require(!groups[1-slot].has(input.source),'external-slot');
        if(!streams.has(input.source)) streams.set(input.source,new Set());
        const counters=streams.get(input.source);
        require(!counters.has(counter),'external-reuse');
        counters.add(counter);
    }
    socket.finish();
    const extra=relay.closeout();
    require(generations.length>0 && groups.every(x=>x.size===generations.length),'external-sources');
    const totals=[];
    for(const [i,pair] of generations.entries()) for(const slot of [0,1]) {
        const local=pair[slot], remote=pair[1-slot];
        const counters=[...groups[slot].values()][i];
        require(local.encoded===local.droppedBeforePacer+local.submitted &&
            local.sealed===local.submitted && local.droppedBeforePacer>=0,'external-encoder');
        require(local.generation===i+1 && counters.size===local.sent && local.sent>2 &&
            local.sealed===local.sent && [...counters].every(n=>n<local.sealed),'external-sender');
        require(remote.received<=local.sent && remote.received>=remote.probes+remote.inserted &&
            remote.probes>=2 && remote.inserted>0,'external-receiver');
        totals.push({g:i+1,slot:slot+1,encoded:local.encoded,droppedBeforePacer:local.droppedBeforePacer,
            submitted:local.submitted,sent:local.sent,ingress:counters.size,writes:counters.size,
            received:remote.received,inserted:remote.inserted,unobservedAtClose:local.sent-remote.received});
    }
    return {totals,blanks:extra};
}
