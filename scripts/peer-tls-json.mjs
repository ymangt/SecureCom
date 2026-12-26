export function requireField(ok) {
    if(!ok) throw new Error('invalid envelope');
}

// Only flat envelopes with strings and unsigned integers. Count names before
// JSON.parse can collapse escaped duplicates. JSON.parse validates syntax.
export function flatRecord(body, required, optional=[]) {
    requireField(Buffer.isBuffer(body) && body.length>0 && body.length<=16384);
    const text=new TextDecoder('utf-8',{fatal:true,ignoreBOM:true}).decode(body);
    let names=0, quoted=false, escaped=false;
    for(const ch of text) {
        if(quoted) {
            if(escaped) escaped=false;
            else if(ch==='\\') escaped=true;
            else if(ch==='"') quoted=false;
        } else if(ch==='"') quoted=true;
        else if(ch===':') names++;
        else requireField(/[0-9{}, \t\n\r]/.test(ch));
    }
    let value;
    try { value=JSON.parse(text); } catch { throw new Error('malformed fixture'); }
    const keys=Object.keys(value);
    requireField(names===keys.length && required.every(k=>Object.hasOwn(value,k)) &&
        keys.every(k=>required.includes(k) || optional.includes(k)));
    return value;
}
