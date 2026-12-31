import { suite } from './peer-tls-profile.mjs';
// Bounded, in-memory fixture only. One lane per call and direction. No HTTP or credentials.
import { flatRecord } from './peer-tls-json.mjs';
const syntax = () => new Error('invalid push');
export function parsePush(body) {
    const packet=flatRecord(body,['protocol','suite','callID','seq','data']);
    if (packet.protocol !== 'sc3' || packet.suite !== suite ||
        typeof packet.callID !== 'string' || !/^[a-f0-9]{8}-(?:[a-f0-9]{4}-)4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/.test(packet.callID) ||
        !Number.isInteger(packet.seq) || packet.seq < 1 || packet.seq > 0xffffffff ||
        typeof packet.data !== 'string' || !packet.data || packet.data.length > 10924) throw syntax();
    const raw = Buffer.from(packet.data,'base64');
    if (raw.length > 8192 || raw.toString('base64') !== packet.data) throw syntax();
    return packet;
}

export class RelayLane {
    #id; #clock; #deadline; #closed=false; #last; #cursor=0; #offered=0;
    #queue=[]; #waiter;
    peak=0;
    constructor(id,clock=()=>performance.now(),leaseMs=35000,absoluteDeadline=Infinity) {
        this.#id=id;
        this.#clock=clock;
        this.#deadline=Math.min(clock()+leaseMs,absoluteDeadline);
    }
    get depth() { return this.#queue.length; }
    close() {
        this.#closed=true;
        this.#queue.length=0;
        this.#last=undefined;
        this.#waiter?.(true);
    }
    #check(ok) {
        if(!ok || this.#closed || this.#clock()>=this.#deadline) {
            this.close();
            throw new Error('lane closed');
        }
    }
    push(packet) {
        this.#check(packet.callID===this.#id);
        const {seq,data}=parsePush(Buffer.from(JSON.stringify(packet)));
        if(seq===this.#last?.seq) {
            this.#check(data===this.#last.data);
            return seq;
        }
        this.#check(seq===(this.#last?.seq ?? 0)+1);
        if(this.depth===8) throw new Error('lane full');
        this.#last={seq,data};
        this.#queue.push(this.#last);
        this.peak=Math.max(this.peak,this.depth);
        this.#waiter?.(false);
        return seq;
    }
    async pull(id,after,{timeout=6000,signal}={}) {
        this.#check(!this.#waiter && !signal?.aborted && id===this.#id &&
            (after===this.#cursor || after===this.#offered) && timeout>0 && timeout<=6000);
        if(after>this.#cursor) {
            this.#queue.shift();
            this.#cursor=after;
        }
        if(!this.depth) {
            try { await this.#wait(timeout,signal); }
            finally { this.#waiter=undefined; }
        }
        this.#check(!signal?.aborted);
        if(!this.depth) return null;
        this.#offered=this.#queue[0].seq;
        return {...this.#queue[0]};
    }
    #wait(timeout,signal) {
        return new Promise((resolve,reject)=>{
            const cancel=()=>this.close();
            const finish=closed=>{
                clearTimeout(timer);
                signal?.removeEventListener('abort',cancel);
                // Reserve this lane through the continuation after await.
                this.#waiter=()=>{};
                if(closed) reject(new Error('lane closed'));
                else resolve();
            };
            this.#waiter=finish;
            const timer=setTimeout(()=>finish(false),Math.min(timeout,this.#deadline-this.#clock()));
            signal?.addEventListener('abort',cancel,{once:true});
        });
    }
}
