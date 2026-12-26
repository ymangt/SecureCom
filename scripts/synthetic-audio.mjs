// Test-only, one second of mono 48 kHz signed 16-bit little-endian PCM.
// Each 20 ms block carries a distinct tone. A and B occupy disjoint bands.
// Use already aligned PCM. Never try to find the best window in a longer
// recording, since that could hide missing or additional leading frames.
const blocks=50, samples=960, bytes=2*samples*blocks;

export function syntheticAudio(source) {
    if (!['A','B'].includes(source)) throw new Error('Expected source A or B');
    const pcm=Buffer.alloc(bytes);
    for (let block=0;block<blocks;block++) {
        const cycles=(source==='A'?8:58)+(block*17)%blocks;
        for (let i=0;i<samples;i++) {
            const value=Math.round(10000*Math.sin(2*Math.PI*cycles*i/samples));
            pcm.writeInt16LE(value,2*(block*samples+i));
        }
    }
    return pcm;
}

export function checkAudio(source,pcm) {
    const reference=syntheticAudio(source);
    if (!Buffer.isBuffer(pcm) || pcm.length!==bytes) return {ok:false,issue:'length'};
    const mismatches=[];
    for (let block=0;block<blocks;block++) {
        let dot=0,signal=0,received=0;
        for (let i=0;i<samples;i++) {
            const offset=2*(block*samples+i);
            const x=reference.readInt16LE(offset), y=pcm.readInt16LE(offset);
            dot+=x*y;
            signal+=x*x;
            received+=y*y;
        }
        // Fixture sanity check only. Calibrate separately for a real codec.
        if (received<signal*0.01 || dot/Math.sqrt(signal*received)<0.95) mismatches.push(block);
    }
    return {ok:!mismatches.length,mismatches};
}

if (import.meta.main) {
    const [action,source]=process.argv.slice(2);
    if (action==='emit' && !process.stdout.isTTY) {
        process.stdout.write(syntheticAudio(source));
    } else if (action==='check') {
        const chunks=[];
        let length=0;
        for await (const chunk of process.stdin) {
            length+=chunk.length;
            if (length>bytes) break;
            chunks.push(chunk);
        }
        const result=checkAudio(source,length>bytes ? null : Buffer.concat(chunks));
        console.log(JSON.stringify(result));
        if (!result.ok) process.exitCode=1;
    } else {
        console.error('Pipe emit A|B to check A|B. Use synthetic PCM only.');
        process.exitCode=2;
    }
}
