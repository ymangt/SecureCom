// Offline checks only. Read the public template and examples, never operator results.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { phoneDeployment } from '../Backend/phone-policy.mjs';

const guide = new URL('../docs/diagnostics-hardware.md', import.meta.url);
const ledger = readFileSync(guide, 'utf8');

test('the hardware matrix has one blank result per case and applicable signed build or service', () => {
    const cases = new Set();
    const expected = [];
    for (const line of ledger.split('\n').filter(row => /^\| [A-Z]+-\d/.test(row))) {
        const cells = line.split('|').slice(1, -1).map(cell => cell.trim());
        assert.equal(cells.length, 4);
        const [label, scope, action, evidence] = cells;
        const [id, title] = label.split(' · ');
        assert.match(id, /^[A-Z]+-\d{2}$/);
        assert.ok(title && action && evidence, id);
        assert.ok(!cases.has(id), id);
        cases.add(id);
        assert.ok(['Standard', 'Developer', 'Service', 'Both'].includes(scope), id);
        for (const build of scope === 'Both' ? ['Standard', 'Developer'] : [scope]) {
            expected.push([id, title, build, 'Not Tested']);
        }
    }
    for (const prefix of ['PRE','ID','CALL','MIC','ROUTE','REC','MED','LOG','STD','UI','PERF','NET']) {
        assert.ok(cases.has(prefix + '-01'), prefix);
    }
    for (const [id] of ledger.matchAll(/\b[A-Z]+-\d{2}\b/g)) assert.ok(cases.has(id), id);

    // The versioned template uses plain, comma-free fields. Never parse filled copies here.
    const [head, ...rows] = readFileSync(new URL('phone-results.csv', guide),'utf8').trimEnd().split(/\r?\n/);
    const columns = head.split(',');
    assert.deepEqual(columns.slice(0, 4), ['Case','Check','Build','Result']);
    assert.equal(columns.length, new Set(columns).size);
    assert.equal(rows.length, expected.length);
    rows.forEach((row, index) => {
        const fields = row.split(',');
        assert.equal(fields.length, columns.length);
        assert.ok(fields.slice(4).every(value => value === ''), 'Keep observations outside the repository');
        assert.deepEqual(fields.slice(0, 4), expected[index]);
    });
});

test('the documented phone profile matches both build settings and passes the existing deployment policy', t => {
    const example = ledger.match(/\x60{3}json\n([\s\S]*?)\n\x60{3}/);
    assert.ok(example);
    const plan = JSON.parse(example[1]);
    const plist = readFileSync(new URL('../SecureCom-Info.plist', guide), 'utf8');
    for (const [setting, value] of [['SC_APPROVAL_ORIGIN', plan.approval], ['SC_MEDIA_ORIGIN', plan.media]]) {
        assert.ok(ledger.includes('| `' + setting + '` | `' + value + '` |'));
        assert.ok(plist.includes('$(' + setting + ')'));
    }
    const root = mkdtempSync(join(tmpdir(), 'sc-preflight-'));
    t.after(() => rmSync(root, { recursive: true, force: true }));
    chmodSync(root, 0o700);
    // The deployment reader checks file metadata. No TLS key or provider account is needed.
    for (const file of ['https-cert.pem', 'https-key.pem', 'livekit.json']) {
        writeFileSync(join(root, file), '', {mode: 0o600});
    }
    writeFileSync(join(root, 'deployment.json'), example[1], {mode: 0o600});
    const selection = {host: plan.bind, approval: plan.approval};
    assert.deepEqual(phoneDeployment(root, 8788, selection, [plan.bind]), plan);
    assert.ok(!existsSync(join(root, 'approval-v2')));
});

test('all local links in the hardware ledger resolve to the named files and sections', () => {
    for (const [, target] of ledger.matchAll(/\]\(([^)]+)\)/g)) {
        if (target.startsWith('https://')) continue;
        const url = new URL(target, guide);
        assert.equal(url.protocol, 'file:');
        const path = fileURLToPath(url);
        assert.ok(existsSync(path), target);
        if (url.hash) {
            const sections = [...readFileSync(path, 'utf8').matchAll(/^#+ (.+)$/gm)]
                .map(([, title]) => '#' + title.toLowerCase().replace(/[^a-z0-9 -]/g, '').replaceAll(' ', '-'));
            assert.ok(sections.includes(url.hash), target);
        }
    }
});
