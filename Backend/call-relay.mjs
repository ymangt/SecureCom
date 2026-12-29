import { fail, ServiceFailure } from './approval-v3.mjs';

// Only a second read of the exact outstanding cursor is retryable. The
// original reader retains its timer, signal and exclusive claim on the lane.
export class RelayPullPending extends ServiceFailure {
    constructor() {
        super(409,'Pull already pending');
        this.code = 'RELAY_PULL_PENDING';
    }
}

// One writer (the authenticated sender) and one reader (the other slot).
// The service owns expiry. A waiter never snapshots or extends a lease.
export class RelayLane {
    #queue = [];
    #last;
    #ack = 0;
    #offered = 0;
    #reading = false;
    #wake;
    #closed = false;

    get waiting() { return !!this.#wake; }
    get bytes() { return this.#queue.reduce((total, item) => total + item.bytes.length, 0); }

    close() {
        if (this.#closed) return;
        this.#closed = true;
        for (const item of this.#queue) item.bytes.fill(0);
        this.#queue.length = 0;
        this.#last?.bytes.fill(0);
        this.#last = undefined;
        this.#wake?.();
    }

    push(seq, bytes) {
        if (this.#closed) fail(409,'Relay closed');
        if (seq === this.#last?.seq && bytes.equals(this.#last.bytes)) return 'retry';
        if (seq !== (this.#last?.seq ?? 0) + 1 || seq > 0xffffffff) fail(409,'Relay sequence conflict');
        if (this.#queue.length >= 8) fail(429,'Relay full');
        if (!this.#queue.length) this.#last?.bytes.fill(0);
        this.#last = {seq,bytes};
        this.#queue.push(this.#last);
        this.#wake?.();
        return 'queued';
    }

    async pull(after, check, signal) {
        if (this.#closed || signal?.aborted) fail(409,'Relay closed');
        if (after !== this.#ack && after !== this.#offered) fail(409,'Relay cursor conflict');
        if (this.#reading) {
            if (after !== this.#ack) fail(409,'Relay cursor conflict');
            throw new RelayPullPending();
        }
        this.#reading = true;
        try {
            if (after !== this.#ack) {
                const item = this.#queue.shift();
                if (item !== this.#last) item.bytes.fill(0);
                this.#ack = after;
            }
            if (!this.#queue.length) {
                await new Promise(resolve => {
                    const finish = () => {
                        clearTimeout(timer);
                        this.#wake = undefined;
                        signal?.removeEventListener('abort',finish);
                        resolve();
                    };
                    const timer = setTimeout(finish,6000);
                    this.#wake = finish;
                    signal?.addEventListener('abort',finish,{once:true});
                });
            }
            check();
            if (this.#closed || signal?.aborted) fail(409,'Relay closed');
            const item = this.#queue[0];
            if (!item) return {idle:true};
            this.#offered = item.seq;
            return {seq:item.seq,data:item.bytes.toString('base64')};
        } finally {
            this.#reading = false;
        }
    }
}
