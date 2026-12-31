// Correlate the encrypted bytes only inside the disposable two-peer driver.
// The parent exports counts. Never put digests, packet IDs or input data into errors.
import {createHash} from 'node:crypto';

const hash=bytes=>createHash('sha256').update(bytes).digest('hex');
export const digest=wire=>hash(Buffer.from(wire,'base64'));
function check(ok,stage='invalid') {
    if (!ok) {
        const error=new Error('receipts');
        error.receiptStage=stage;
        throw error;
    }
}
function packetKey(source,sequence) {
    check(Number.isInteger(source) && source>0 && source<=0xffffffff &&
        Number.isInteger(sequence) && sequence>=0 && sequence<=65535);
    return source*65536+sequence;
}
function insert(map,key,value) {
    check(!map.has(key),typeof key==='number'?'duplicate-datagram':typeof value==='string'?'duplicate-result':'duplicate-arrival');
    map.set(key,value);
}

// The socket is upstream of the server's RTP buffer. Never equate the
// visible header with successful SRTP authentication or payload delivery.
export class SocketReceipts {
    #partial=Buffer.alloc(0);
    #ticks=new Map();
    #next=new Map();
    #size=0;
    #invalid=false;
    ingest(bytes) {
        if (this.#invalid) return;
        const data=Buffer.concat([this.#partial,bytes]);
        let i=0;
        while (i+12<=data.length) {
            const source=data.readUInt32BE(i+8), seq=data.readUInt16BE(i+2);
            const key=source*65536+seq;
            if (++this.#size>32768 || !source || data[i]>>6!==2 || (data[i+1]>=192 && data[i+1]<=223) ||
                this.#ticks.has(key)) {
                this.#invalid=true;
                return;
            }
            this.#ticks.set(key,data.readUInt32BE(i+4));
            i+=12;
        }
        this.#partial=Buffer.from(data.subarray(i));
    }
    consume(row,input,disconnect) {
        const {senderSource:source,senderTimestamp:tick}=row;
        const seq=input?.sequence ?? this.#next.get(source);
        check(input ? source===input.source : disconnect && row.passes===1,'socket-source');
        const key=packetKey(source,seq);
        check(this.#ticks.has(key),this.#invalid?'socket-frame':!this.#size?'socket-empty':
            [...this.#ticks.values()].includes(tick)?'socket-sequence':'socket-header');
        // The published control has no encoder timestamp. It must have an
        // exact downstream digest with a matching upstream SSRC and sequence.
        check(!row.passes ? !!input : this.#ticks.get(key)===tick,'socket-timestamp');
        this.#ticks.delete(key);
        this.#next.set(source,(seq+1)&65535);
    }
    finish() { check(!this.#invalid && !this.#partial.length && !this.#ticks.size,'socket-extra'); }
    reset() {
        this.finish();
        this.#next.clear();
        this.#size=0;
    }
}

// Fixed records for SFU downtrack input (1), successful writer return (2)
// or an observed mute (3), nonwritable track (4), failed writer (5),
// zero fanout (6) and actual RTP input before server buffering (7).
// A stream read can split a record or coalesce several. Keep diagnostic bytes
// off stdout and stderr. The server remains separate from all key handling.
export class RelayReceipts {
    #socket;
    constructor(socket) { this.#socket=socket; }
    #partial=Buffer.alloc(0);
    #events=new Map();
    #size=0;
    #used=new Map();
    #closed=false;
    #blanks=new Set();
    #blankHeaders=new Set();
    begin(blanks=[]) {
        this.finish();
        this.#socket?.reset();
        check(this.#closed || !this.#size,'unconsumed');
        this.#closed=false;
        this.#blankHeaders.clear();
        this.#blanks.clear();
        for (const blank of blanks) {
            const encoded=Buffer.from(blank,'base64');
            check(encoded.length===32,'blank');
            this.#blanks.add(encoded.toString('hex'));
        }
        this.#events.clear();
        this.#used.clear();
        this.#size=0;
    }
    consumeBlank(key) {
        check(!this.#blankHeaders.has(key),'duplicate-blank');
        const exact=[...this.#blanks].some(id=>this.#events.get(id)?.some(e=>
            e.kind===2 && packetKey(e.source,e.sequence)===key));
        check(exact,'extra-datagram');
        this.#blankHeaders.add(key);
    }
    closeout() {
        this.finish();
        this.#socket?.finish();
        check(!this.#closed,'closed');
        let writes=0, failed=0;
        for (const id of this.#blanks) {
            const events=this.#events.get(id);
            if (!events) continue;
            check(!this.#used.has(id) && events.every(e=>e.kind===2 || e.kind===5),'blank');
            this.#used.set(id,events.length);
            writes+=events.filter(e=>e.kind===2).length;
            failed+=events.filter(e=>e.kind===5).length;
        }
        check(this.#used.size===this.#events.size,'unknown-payload');
        for (const [id,n] of this.#used) check(this.#events.get(id).length===n,'late-write');
        this.#closed=true;
        return {writes,failed};
    }
    #invalid=false;
    ingest(bytes) {
        if (this.#invalid) return;
        const buf=Buffer.concat([this.#partial,bytes]);
        let offset=0;
        while (offset+39<=buf.length) {
            const kind=buf[offset], source=buf.readUInt32BE(offset+1);
            if (++this.#size>32768 || !source || (kind<1 || kind>7)) {
                this.#invalid=true;
                return;
            }
            const id=buf.toString('hex',offset+7,offset+39);
            if (this.#closed) {
                if ((kind!==2 && kind!==5) || !this.#blanks.has(id)) this.#invalid=true;
                offset+=39;
                continue;
            }
            const entry=this.#events.get(id) ?? [];
            entry.push({kind,source,sequence:buf.readUInt16BE(offset+5)});
            this.#events.set(id,entry);
            offset+=39;
        }
        this.#partial=Buffer.from(buf.subarray(offset));
    }
    finish() {
        check(!this.#invalid && !this.#partial.length);
        if (this.#closed) this.#socket?.finish();
    }
    lookup(id,allowRetry=false,scenario='',row) {
        this.finish();
        check(!this.#closed,'closed');
        const events=this.#events.get(id);
        if (!events && this.#socket && scenario==='disconnect' && row?.passes===1) {
            this.#socket.consume(row,undefined,true);
            return {copies:0,outcome:'socketOnly'};
        }
        check(events?.[0].kind===7,'no-input');
        this.#socket?.consume(row,events[0],false);
        const input=events[0];
        for (const e of events) {
            if (e.kind===2 || e.kind===5) continue; // subscriber headers are translated
            check(e.source===input.source && e.sequence===input.sequence,'input-header');
        }
        check(!this.#used.has(id),'reuse');
        this.#used.set(id,events.length);
        const path=events.map(e=>e.kind).join('');
        if (scenario==='serverMute' && path==='7136') return {copies:0,outcome:'muted'};
        if (scenario==='disconnect') {
            const outcome=new Map([['76','noSubscriber'],['7146','unwritable'],['715','writeFailed'],
                ['7','bufferOnly']]).get(path);
            if (outcome) return {copies:0,outcome};
        }
        const first=events[2];
        check(events[1]?.kind===1 && first?.kind===2 &&
            (events.length===3 || allowRetry) && events.slice(3).every(e=>e.kind===2 &&
                e.source===first.source && e.sequence===first.sequence),'write');
        return {...first,copies:events.length-2};
    }
}

// An authenticated open, a refusal, and an intentional pre-SRTP erasure are
// mutually exclusive. Every admitted handoff must belong to the correct wire.
// The published binary has no internal packet hook. Never infer a receive there.
export function reconcile({sent,received,report,relay,scenario,instrumented,detached=false}) {
    const {network,arrivals,refused}=report.observations;
    check([network,arrivals,refused].every(Array.isArray));
    const ids=new Set(sent.map(r=>digest(r.wire)));
    check(ids.size===sent.length);
    const datagrams=new Map(), arrival=new Map(), disposition=new Map();
    const totals={opened:0,authentication:0,closed:0,missing:0,blackout:0,
        serverOnly:0,unobserved:0,serverWrites:0,retries:0,restored:0,erased:0,aggregate:0,muted:0,unwritable:0,writeFailed:0,noSubscriber:0,bufferOnly:0,socketOnly:0};
    for (const [source,seq,drop] of network) {
        const key=packetKey(source,seq);
        const copies=datagrams.get(key)??[];
        check(!copies.length || (scenario==='blackout' && copies.every(Boolean)),'duplicate-datagram');
        copies.push(!!drop);
        datagrams.set(key,copies);
    }
    for (const [wire,seq,missing] of arrivals) {
        const id=digest(wire);
        check(ids.has(id));
        insert(arrival,id,seq);
        if (missing) insert(disposition,id,'missing');
    }
    for (const [wire,auth] of refused) {
        const id=digest(wire);
        check(ids.has(id));
        insert(disposition,id,auth?'authentication':'closed');
    }
    for (const row of received) {
        const id=digest(row.wire);
        check(ids.has(id));
        insert(disposition,id,'opened');
    }
    let source;
    for (const [i,id] of [...ids].entries()) {
        let result=disposition.get(id);
        if (relay) {
            const write=relay.lookup(id,instrumented && scenario==='blackout',scenario,sent[i]);
            if (!write.copies) {
                check(!result && !arrival.has(id),'discarded-arrival');
                ++totals[write.outcome];
                continue;
            }
            totals.serverWrites+=write.copies;
            source??=write.source;
            check(source===write.source);
            if (instrumented) {
                const key=packetKey(source,write.sequence);
                check(datagrams.has(key),'datagram');
                check(datagrams.get(key).length===write.copies,'retry-count');
                if (write.copies>1 && !datagrams.get(key).at(-1)) check(result==='closed','post-stop');
                if (datagrams.get(key).at(-1)) {
                    check(scenario==='blackout' && !result && !arrival.has(id));
                    result='blackout';
                } else check(arrival.get(id)===write.sequence,'arrival');
                datagrams.delete(key);
            }
        }
        if (instrumented && result!=='blackout') {
            if (!result && !relay && ['blackout','serverMute'].includes(scenario) && !arrival.has(id)) result='unobserved';
            else check(arrival.has(id));
        }
        if (scenario.endsWith('Erased') && i>=5) {
            check(!result && arrival.has(id) && sent[i].probe,'probe-erasure');
            result='erased';
        }
        if (!instrumented && !result && scenario==='receiver' && detached) result=relay?'serverOnly':'unobserved';
        check(Object.hasOwn(totals,result) && result!=='serverWrites','disposition');
        ++totals[result];
    }
    if (scenario.endsWith('Erased')) check(totals.erased>0 && totals.erased===report.counts.postLoss &&
        totals.opened===5,'probe-erasure');
    if (!instrumented && detached) {
        const stats=report.inbound;
        check(stats?.source>0 && (!relay || stats.source===source),'receiver-source');
        check(stats.lost===0 && stats.packets===sent.length,'receiver-packets');
        check(stats.bytes===sent.reduce((n,r)=>n+Buffer.byteLength(r.wire,'base64'),0),'receiver-bytes');
        totals.aggregate=stats.packets;
    }
    if (relay) {
        for (const [key,copies] of datagrams) {
            check(copies.length===1 && !copies[0],'extra-datagram');
            relay.consumeBlank(key);
        }
        if (instrumented) check(datagrams.size===(report.counts.blanks??0),'blank-count');
    }
    check(totals.opened===received.length);
    if (instrumented) {
        check(totals.missing===report.counts.missingReceiver);
        const dropped=network.filter(row=>row[2]).length;
        check(dropped===report.counts.disrupted,'disrupted');
        const unique=new Map();
        for (const [source,seq,drop] of network) {
            const key=packetKey(source,seq);
            if (unique.has(key)) {
                ++totals.retries;
                if (!drop) ++totals.restored;
            }
            unique.set(key,drop);
        }
        check((relay || scenario!=='blackout' ? totals.blackout : totals.unobserved)+totals.retries===dropped,'drop-total');
        check(totals.closed>=totals.restored,'post-stop');
    }
    check(!totals.missing || (scenario==='receiver' && detached));
    check(!totals.authentication || ['negative','changed','shortened'].includes(scenario));
    return totals;
}
