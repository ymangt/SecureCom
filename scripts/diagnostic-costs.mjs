import { readFileSync } from 'node:fs';
import assert from 'node:assert/strict';
for (const path of process.argv.slice(2)) {
    const rows=JSON.parse(readFileSync(path));
    console.log('arm,field,n,min,p25,median,p75,max');
    for (const arm of [0,1,2,3]) {
        const group=rows.filter(row=>row.arm===arm);
        assert.equal(group.length,20);
        assert.ok(group.every(row=>!row.drops));
        for (const key of Object.keys(group[0]).sort().filter(x=>x!=='arm')) {
            const x=group.map(row=>row[key]).sort((a,b)=>a-b);
            assert.ok(x.every(Number.isFinite));
            const q=p=>{
                const h=p*(x.length-1), i=Math.floor(h);
                return +(x[i]+(h-i)*(x[Math.ceil(h)]-x[i])).toFixed(3);
            };
            console.log([arm,key,x.length,...[0,.25,.5,.75,1].map(q)].join(','));
        }
    }
}
