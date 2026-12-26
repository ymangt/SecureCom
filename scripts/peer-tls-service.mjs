import { suite } from './peer-tls-profile.mjs';
// Isolated service contract double. No network, persistence, tokens or real accounts.
import { verify } from 'node:crypto';
import { RelayLane } from './peer-tls-relay.mjs';
import { flatRecord, requireField } from './peer-tls-json.mjs';

function binary(text, max) {
    requireField(typeof text==='string' && text.length>0);
    const bytes=Buffer.from(text,'base64');
    requireField(bytes.length<=max && bytes.toString('base64')===text);
    return bytes;
}

// Keys, descriptor and expected bytes are independently prepared by the fixture.
// The service is never an authority for which remote device the app trusts.
export class ApprovalWindow {
    #id; #time; #pending=new Map(); #records=new Map(); #first; #deadline;
    #lanes=[]; #closed=false;
    constructor(callID,clock) { this.#id=callID; this.#time=clock; }
    issue(slot,request) {
        requireField(!this.#closed && [1,2].includes(slot) && !this.#records.has(slot));
        const now=this.#time();
        requireField(Number.isSafeInteger(now) && now>0 && request.issuedAt===now &&
            request.expires===now+60_000 && request.spki.length===1974 &&
            request.nonce.length===32 && request.message.length===224);
        this.#pending.set(slot,{...request,spki:Buffer.from(request.spki),
            nonce:Buffer.from(request.nonce),message:Buffer.from(request.message)});
    }
    approve(slot,body) {
        const input=flatRecord(body,['protocol','suite','callID','challengeID','mlDsaSignature','audioLease'],['ecdsaSignature']);
        const row=this.#pending.get(slot);
        requireField(!this.#closed && row && input.protocol==='sc3' && input.suite===suite &&
            input.callID===this.#id && input.challengeID===row.challengeID && input.audioLease==='v2');
        this.#pending.delete(slot);
        const signature=binary(input.mlDsaSignature,3309);
        const optional=input.ecdsaSignature===undefined ? null : binary(input.ecdsaSignature,72);
        const timely=now=>Number.isSafeInteger(now) && now>=row.issuedAt && now<row.expires &&
            (this.#first===undefined || (now>=this.#first && now<this.#first+60_000));
        requireField(timely(this.#time()) && signature.length===3309 &&
            verify(null,row.message,row.device,signature));
        let comparison='absent';
        if(optional) {
            comparison=row.ecdsa ? 'invalid' : 'unavailable';
            if(row.ecdsa && verify('sha256',row.message,row.ecdsa,optional)) comparison='valid';
        }
        const acceptedAt=this.#time();
        requireField(timely(acceptedAt));
        this.#records.set(slot,Object.freeze({
            protocol:'sc3',suite,callID:this.#id,slot,challengeID:row.challengeID,
            issuedAt:row.issuedAt,expires:row.expires,nonce:row.nonce.toString('base64url'),
            spki:row.spki.toString('base64'),mlDsaSignature:input.mlDsaSignature,acceptedAt
        }));
        if(this.#first===undefined) this.#first=acceptedAt;
        else {
            this.#deadline=acceptedAt+35_000;
            this.#lanes=[1,2].map(()=>new RelayLane(this.#id,this.#time,35_000,this.#deadline));
        }
        return comparison;
    }
    get acceptedSlots() { return [...this.#records.keys()].sort(); }
    records() {
        requireField(!this.#closed && this.#records.size===2 && this.#time()<this.#deadline);
        return [1,2].map(i=>this.#records.get(i));
    }
    lane(slot) {
        this.records();
        requireField(slot===1 || slot===2);
        return this.#lanes[slot-1];
    }
    close() {
        this.#closed=true;
        for(const lane of this.#lanes) lane.close();
        this.#pending.clear();
        this.#records.clear();
    }
}
