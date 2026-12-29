// The merge gate's optional rules, the ones an iOS repo's rules file asks for,
// and what the gate does without them. Run with `node --test tests/*.test.cjs`.
// The gate takes its network, clock and file reads as deps, so everything here
// runs against a fake GitHub.
'use strict';

const { describe, it } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const gate = require('../.github/scripts/merge-gate.cjs');

const ROOT = path.join(__dirname, '..');
const STARTER = JSON.parse(fs.readFileSync(path.join(ROOT, 'merge-gate-ios.json'), 'utf8'));
// The starter as an app would have it once its source folder is listed.
const IOS = Object.assign({}, STARTER, { allowed_roots: ['App/App/'] });

const ID = 'bbbbbbbb-0000-4000-8000-000000000002';
const REPO = 'someone/some_app';
const TITLE = '- [ ] **[MEDIUM]** Fix the day count';
const SRC = 'App/App/DayCount.swift';
const BACKLOG = [
    '# TODO LIST', '', TITLE,
    '  - Type: bug',
    '  - Description: The count is off by one.',
    '  - File: `' + SRC + '`',
    '  <!-- id: ' + ID + ' -->', '',
].join('\n');
const TICK = {
    filename: 'TODO.md', status: 'modified', additions: 1, deletions: 1,
    patch: '@@ -3,1 +3,1 @@\n-' + TITLE + '\n+- [x] **[MEDIUM]** Fix the day count',
};
const CHANGE = { filename: SRC, status: 'modified', additions: 4, deletions: 2 };
const PLAIN = 'import Foundation\n\nfunc dayCount() -> Int { 1 }\n';
const FIVE = [1, 2, 3, 4, 5].map(function (n) { return { number: n, pull_request: {} }; });

const SKIPPED = { id: 1, name: 'test', status: 'completed', conclusion: 'skipped' };
const PASSED = { id: 2, name: 'test', status: 'completed', conclusion: 'success' };
const FAILED = { id: 2, name: 'test', status: 'completed', conclusion: 'failure' };

// `afterStart` is what the check runs read once the check workflow was started.
function fakeGitHub(o) {
    const calls = [];
    let started = false;
    const pr = {
        number: 77, state: 'open', draft: false, mergeable: true,
        created_at: '2026-12-26T12:10:00Z',
        body: '<!-- id: ' + ID + ' -->',
        head: { ref: 'claude/fix-day-count', sha: 'abc123', repo: { full_name: REPO } },
    };
    function answer(status, data) {
        return { status: status, text: async function () { return data === undefined ? '' : JSON.stringify(data); } };
    }
    async function fetch(url, init) {
        const u = url.replace('https://api.github.com', '');
        const m = init.method;
        const has = function (part) { return u.indexOf(part) !== -1; };
        calls.push({ method: m, path: u, body: init.body ? JSON.parse(init.body) : null });
        if (m === 'POST' && has('/workflows/test.yml/dispatches')) { started = true; return answer(o.startStatus || 204); }
        if (m === 'POST' && has('/dispatches')) return answer(204);
        if (m === 'GET' && has('/actions/runs/555')) return answer(200, { created_at: '2026-12-26T12:00:00Z' });
        if (m === 'GET' && has('/pulls?state=open')) return answer(200, [pr]);
        if (m === 'GET' && has('/pulls/77/files')) return answer(200, o.files || [CHANGE, TICK]);
        if (m === 'GET' && has('/check-runs')) {
            return answer(200, { check_runs: started ? (o.afterStart || [SKIPPED, PASSED]) : (o.checks || [SKIPPED]) });
        }
        if (m === 'GET' && has('/contents/')) {
            if (o.contentStatus) return answer(o.contentStatus, {});
            return answer(200, { encoding: 'base64', content: Buffer.from(o.head || PLAIN).toString('base64') });
        }
        if (m === 'GET' && has('/compare/')) return answer(o.compareStatus || 200, o.compare || { ahead_by: 0, files: [] });
        if (m === 'GET' && has('/pulls/77')) return answer(200, pr);
        if (m === 'GET' && has('/issues?state=all')) return answer(200, FIVE);
        if (m === 'PUT') return answer(200, { merged: true });
        if (m === 'DELETE') return answer(204);
        if (m === 'POST' && has('/comments')) return answer(201, {});
        if (m === 'POST' && has('/labels')) return answer(200, []);
        if (m === 'POST') return answer(201, {});
        return answer(404, {});
    }
    return { fetch: fetch, calls: calls };
}

async function judge(o, rules) {
    const opts = o || {};
    const gh = fakeGitHub(opts);
    const disk = {
        '.github/merge-gate.json': JSON.stringify(rules || IOS),
        'TODO.md': BACKLOG,
    };
    disk[SRC] = opts.base === undefined ? PLAIN : opts.base;
    let clock = 0;
    const log = console.log;
    console.log = function () {};
    try {
        await gate.run({
            env: {
                GITHUB_REPOSITORY: REPO, GH_TOKEN: 't', ENTRY_ID: ID, GATE: opts.gate || 'merge',
                AUTO_MERGE: 'true', RUN_ID: '555', DEFAULT_BRANCH: 'main',
            },
            fetch: gh.fetch,
            sleep: async function (ms) { clock += ms; },
            now: function () { return clock; },
            readFile: function (p) {
                if (typeof disk[p] !== 'string') throw new Error('no such file ' + p);
                return disk[p];
            },
        });
    } finally {
        console.log = log;
    }
    const did = function (method, part) {
        return gh.calls.filter(function (c) { return c.method === method && c.path.indexOf(part) !== -1; });
    };
    return {
        merged: did('PUT', '/merge').length === 1,
        starts: did('POST', '/dispatches'),
        compares: did('GET', '/compare/').length,
        reads: did('GET', '/contents/').length,
        said: did('POST', '/comments')[0].body.body,
    };
}

describe('checks.start', function () {
    it('starts the tests on the run\'s branch and merges on their pass, whatever was skipped', async function () {
        const r = await judge();
        assert.equal(r.starts.length, 1);
        assert.match(r.starts[0].path, /\/workflows\/test\.yml\/dispatches$/);
        assert.deepEqual(r.starts[0].body, { ref: 'claude/fix-day-count' });
        assert.equal(r.merged, true);
        assert.match(r.said, /Nothing was started after the merge/);
    });
    it('holds when the started tests fail', async function () {
        const r = await judge({ afterStart: [SKIPPED, FAILED] });
        assert.equal(r.merged, false);
        assert.match(r.said, /A check failed: test/);
    });
    it('holds when the started tests never report, after the whole wait', async function () {
        const r = await judge({ afterStart: [SKIPPED] });
        assert.equal(r.merged, false);
        assert.match(r.said, /had not finished after 50 minutes/);
    });
    it('holds when the tests could not be started', async function () {
        const r = await judge({ startStatus: 422 });
        assert.equal(r.merged, false);
        assert.match(r.said, /test\.yml could not be started on its branch \(422\)/i);
    });
    it('does not start them twice when they have already run on that commit', async function () {
        const r = await judge({ checks: [SKIPPED, PASSED] });
        assert.equal(r.starts.length, 0);
        assert.equal(r.merged, true);
    });
    it('spends no Mac on a pull request that is held anyway', async function () {
        const r = await judge({ files: [CHANGE, TICK, { filename: 'App/App/Info.plist', status: 'modified', additions: 1, deletions: 1 }] });
        assert.equal(r.starts.length, 0);
        assert.equal(r.merged, false);
        assert.match(r.said, /Checks: not started, because it is held anyway/);
    });
    it('starts them in report mode too, and merges nothing', async function () {
        const r = await judge({ gate: 'report' });
        assert.equal(r.starts.length, 1);
        assert.equal(r.merged, false);
        assert.match(r.said, /would merge/);
    });
});

// Some runs write the completion date on a line of its own, as the entry format
// in CLAUDE.md shows it, instead of at the end of the ticked title.
describe('the completion date on its own line', function () {
    const ENTRY = BACKLOG.split('\n').slice(2, 7).join('\n');
    const MARKER = ' ' + ENTRY.split('\n')[4];
    const DATE = '+  - Completed: 2026-12-29';
    const FILE_LINE = '   - File: `' + SRC + '`';
    const TICKED = ['@@ -3,5 +3,6 @@', '-' + TITLE, '+' + TITLE.replace('[ ]', '[x]')];
    const problem = function (lines) { return gate.backlogChangeProblem(lines.join('\n'), ENTRY); };

    it('accepts one date right above the entry\'s marker, with or without the pull request', function () {
        assert.equal(problem(TICKED.concat([FILE_LINE, DATE, MARKER])), '');
        assert.equal(problem(TICKED.concat([FILE_LINE, DATE + ' (PR #67)', MARKER])), '');
    });
    it('accepts it in a part of the diff of its own, as a long entry gives it', function () {
        assert.equal(problem(TICKED.concat(['   - Type: bug', '@@ -20,2 +20,3 @@', FILE_LINE, DATE, MARKER])), '');
    });
    it('merges a run that wrote it', async function () {
        const tick = Object.assign({}, TICK, { additions: 2, patch: TICKED.concat([FILE_LINE, DATE, MARKER]).join('\n') });
        const r = await judge({ files: [CHANGE, tick] });
        assert.equal(r.merged, true);
    });
    it('refuses a second date line', function () {
        assert.match(problem(TICKED.concat([FILE_LINE, DATE, DATE, MARKER])), /more than this entry's tick/);
    });
    it('refuses anything but the date on it', function () {
        [' and more', ' (PR 67)', ' '].forEach(function (extra) {
            assert.match(problem(TICKED.concat([FILE_LINE, DATE + extra, MARKER])), /more than this entry's tick/);
        });
        ['+  - Completed: yesterday', '+- Completed: 2026-12-29', '+  - Unattended: yes'].forEach(function (line) {
            assert.match(problem(TICKED.concat([FILE_LINE, line, MARKER])), /more than this entry's tick/);
        });
    });
    it('refuses it anywhere but right above this entry\'s marker', function () {
        const other = MARKER.replace(ID, 'cccccccc-0000-4000-8000-000000000003');
        assert.match(problem(TICKED.concat([DATE, FILE_LINE, MARKER])), /more than this entry's tick/);
        assert.match(problem(TICKED.concat([FILE_LINE, MARKER, DATE])), /more than this entry's tick/);
        assert.match(problem(TICKED.concat([FILE_LINE, DATE, other])), /more than this entry's tick/);
    });
    it('refuses it without the tick', function () {
        assert.match(problem(['@@ -6,2 +6,3 @@', FILE_LINE, DATE, MARKER]), /more than this entry's tick/);
    });
});

describe('a rules file that lets visual changes through', function () {
    const VIEW = 'App/App/DayView.swift';
    const DRAWS = 'import SwiftUI\n\nstruct DayView: View {}\n';
    const OPEN = Object.assign({}, IOS, {
        visual: Object.assign({}, IOS.visual, {
            hold_entries_with_verify_line: false, hold_files: false, skip_limits: true,
        }),
        // An app that lets its screens merge also stops holding what draws them.
        content_holds: IOS.content_holds.slice(1),
    });
    const entry = function (file, extra) { return TITLE + '\n  - File: `' + file + '`' + (extra || ''); };
    const change = function (file, lines) { return { filename: file, status: 'modified', additions: lines, deletions: 0 }; };
    const reasons = function (block, file, lines, rules) { return gate.judgeChange(block, [change(file, lines), TICK], rules).reasons; };

    it('passes a visual entry of any size', function () {
        assert.deepEqual(reasons(entry(VIEW), VIEW, 900, OPEN), []);
        assert.deepEqual(reasons(entry(SRC, '\n  - Verify: 390x844'), SRC, 900, OPEN), []);
    });
    it('keeps the size limits on an entry that is not visual', function () {
        assert.deepEqual(reasons(entry(SRC), SRC, 900, OPEN), ['900 lines change outside tests, and the limit is 300']);
    });
    it('goes by the file the entry named, not by what the run changed', function () {
        const files = [change(SRC, 900), change(VIEW, 1), TICK];
        assert.deepEqual(gate.judgeChange(entry(SRC), files, OPEN).reasons, [
            '`' + VIEW + '` is not a file the entry named',
            '900 lines change outside tests, and the limit is 300',
        ]);
    });
    it('merges a visual file, and still reads it for stored data', async function () {
        const rules = Object.assign({}, OPEN, { visual: Object.assign({}, OPEN.visual, { files: [SRC] }) });
        const big = [change(SRC, 900), TICK];
        const passes = await judge({ base: DRAWS, head: DRAWS, files: big }, rules);
        assert.equal(passes.merged, true);
        assert.match(passes.said, /over the size limit, which does not hold an entry about something you look at/);
        const stores = await judge({ base: DRAWS, head: DRAWS + '// UserDefaults\n', files: big }, rules);
        assert.equal(stores.merged, false);
        assert.match(stores.said, /reads or writes what is stored on the phone/);
    });
    it('holds all of it when the rules file leaves the settings out', function () {
        assert.deepEqual(reasons(entry(VIEW), VIEW, 900, IOS), [
            '`' + VIEW + '` is a file you look at',
        ]);
        assert.deepEqual(reasons(entry(SRC, '\n  - Verify: 390x844'), SRC, 900, IOS), [
            'the entry has a Verify line, so it changes something you look at',
            '900 lines change outside tests, and the limit is 300',
        ]);
    });
});

describe('content_holds', function () {
    it('holds a file that draws, whatever its name', async function () {
        const r = await judge({ head: 'import SwiftUI\n' });
        assert.equal(r.merged, false);
        assert.match(r.said, /DayCount\.swift` makes something you see, hear or feel/);
    });
    it('holds a file that drew before the change took the import out', async function () {
        const r = await judge({ base: 'import SwiftUI\n' });
        assert.equal(r.merged, false);
    });
    it('holds a file that touches stored data', async function () {
        const r = await judge({ head: PLAIN + '@Model final class Day {}\n' });
        assert.match(r.said, /reads or writes what is stored on the phone/);
    });
    it('reads a new file only as the run left it', async function () {
        const added = Object.assign({}, CHANGE, { status: 'added' });
        assert.equal((await judge({ files: [added, TICK], base: null })).merged, true);
    });
    it('holds a file it cannot read', async function () {
        assert.match((await judge({ contentStatus: 404 })).said, /could not be read to check what is in it/);
        assert.match((await judge({ base: null })).said, /could not be read to check what is in it/);
    });
});

describe('checks.main_may_change', function () {
    it('merges when main moved only in the backlog and documentation', async function () {
        const r = await judge({ compare: { ahead_by: 2, files: [{ filename: 'TODO.md' }, { filename: 'docs/a/b.html' }] } });
        assert.equal(r.compares, 1);
        assert.equal(r.merged, true);
    });
    it('holds when main moved in code, since that mix was never tested', async function () {
        const r = await judge({ compare: { ahead_by: 1, files: [{ filename: 'TODO.md' }, { filename: 'App/App/Other.swift' }] } });
        assert.equal(r.merged, false);
        assert.match(r.said, /changed `App\/App\/Other\.swift` while it ran/);
    });
    it('holds a file moved out of code into documentation', async function () {
        const r = await judge({ compare: { ahead_by: 1, files: [{ filename: 'docs/x.md', previous_filename: 'App/App/x.swift' }] } });
        assert.equal(r.merged, false);
    });
    it('holds when it cannot tell', async function () {
        const many = Array.from({ length: 300 }, function (_, i) { return { filename: 'docs/' + i + '.md' }; });
        assert.equal((await judge({ compareStatus: 500 })).merged, false);
        assert.equal((await judge({ compare: { ahead_by: 9, files: many } })).merged, false);
    });
});

describe('a rules file without the optional rules', function () {
    const plain = {
        allowed_roots: ['App/App/'], hold_first: 5,
        limits: { source_files: 6, changed_lines: 300 },
        checks: { required: ['test'], wait_minutes: 20 },
        after_merge_workflows: ['deploy.yml'],
    };
    it('starts no check, reads no file and compares nothing', async function () {
        const r = await judge({ checks: [PASSED], head: 'import SwiftUI\n' }, plain);
        assert.equal(r.merged, true);
        assert.equal(r.reads, 0);
        assert.equal(r.compares, 0);
        assert.deepEqual(r.starts.map(function (s) { return s.path.split('/workflows/')[1]; }), ['deploy.yml/dispatches']);
        assert.doesNotMatch(r.said, /Nothing was started/);
    });
    it('still fails a required check that was only skipped', async function () {
        const r = await judge({ checks: [SKIPPED] }, plain);
        assert.equal(r.merged, false);
        assert.match(r.said, /A check failed: test/);
    });
});

describe('the iOS starter', function () {
    const rules = gate.normalizeRules(STARTER);
    const entry = [TITLE, '  - File: `' + SRC + '`'].join('\n');
    function reasons(name) {
        return gate.judgeChange(entry, [{ filename: name, status: 'modified', additions: 1, deletions: 1 }, TICK], rules).reasons;
    }
    it('merges no source file until the app\'s folders are listed', async function () {
        const r = await judge({}, STARTER);
        assert.equal(r.merged, false);
        assert.equal(r.starts.length, 0);
        assert.match(r.said, /outside the folders a run may change alone/);
    });
    it('lets a change that is only tests through', function () {
        assert.deepEqual(reasons('App/AppTests/DayCountTests.swift'), []);
    });
    it('keeps signing, project, pipeline and look for a person', function () {
        [
            'App/App/App.entitlements', 'App/App/Info.plist', 'App/App/PrivacyInfo.xcprivacy',
            'App/App.xcodeproj/project.xcproj', 'App/Config.xcconfig', 'scripts/xcode-test.sh',
            '.github/workflows/test.yml', '.github/merge-gate.json', '.claude/routine.md', 'CLAUDE.md',
        ].forEach(function (f) { assert.match(reasons(f)[0], /never list/, f); });
        ['App/App/DayView.swift', 'App/App/Assets.xcassets/AppIcon.appiconset/Contents.json'].forEach(function (f) {
            assert.match(reasons(f)[0], /is a file you look at/, f);
        });
    });
    it('uploads nothing after a merge', function () {
        assert.deepEqual(rules.afterMerge, []);
    });
    it('lets main move only in what starts no Test, so the two lists agree', function () {
        const yml = fs.readFileSync(path.join(ROOT, '.github/workflows/test-ios.yml'), 'utf8');
        const lists = yml.split('paths-ignore:').slice(-2).map(function (part) {
            const out = [];
            part.split('\n').slice(1).every(function (line) {
                const m = /^\s+- '([^']+)'$/.exec(line);
                if (m) out.push(m[1]);
                return !!m;
            });
            return out;
        });
        assert.deepEqual(lists[0], lists[1]);
        assert.deepEqual(rules.mainMayChange, lists[0]);
    });
    it('waits less than the gate job may run', function () {
        const yml = fs.readFileSync(path.join(ROOT, '.github/workflows/claude-run.yml'), 'utf8');
        const minutes = Number(/timeout-minutes: (\d+)/.exec(yml.slice(yml.indexOf('\n  gate:\n')))[1]);
        assert.ok(rules.waitMinutes + 10 <= minutes);
    });
});
