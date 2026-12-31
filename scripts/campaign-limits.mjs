// Dec 21 v0.4 simulator campaign, ten accepted calls per row. These are maxima,
// not percentiles. Keep app CPU and memory separate from Mac screen observations.
export const maxima={
    standard:{
        A:{cpu7Ms:1715,peakMiB:367.47,observedLiveMs:3322,observedIdleMs:3085},
        B:{cpu7Ms:1760,peakMiB:372.08,observedLiveMs:7365,observedIdleMs:5683,rejoinMs:7890,confirmationMs:1133.446}
    },
    instrumented:{
        A:{cpu7Ms:1677,peakMiB:369.98,observedLiveMs:3797,observedIdleMs:8184},
        B:{cpu7Ms:1733,peakMiB:373.27,observedLiveMs:6182,observedIdleMs:3172,rejoinMs:4056,confirmationMs:1112.738}
    }
};

export function limitsFor(variant,scenario) {
    // No pre-grant decline or post-hangup cold launch baseline existed in v0.4.
    if (scenario==='E') return {};
    const maximaForPath=maxima[variant][['A','C'].includes(scenario)?'A':'B'];
    const applicable=Object.entries(maximaForPath).filter(([key])=>
        scenario!=='F' || ['cpu7Ms','observedLiveMs'].includes(key));
    return Object.fromEntries(applicable.map(([key,value])=>[key,Math.ceil(value*1.2)]));
}
