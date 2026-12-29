// Merge gate — decides whether a Claude run's pull request may merge without a
// person, from written rules, and says why.
//
// A run started with `gate: report` or `gate: merge` opens its pull request and
// leaves it open (claude-run.yml tells the routine not to merge). This script
// then runs in its own job, with its own token, and:
//   - finds the pull request this run opened, by the entry's id marker;
//   - reads what it changed and waits for its checks;
//   - holds it against the rules in .github/merge-gate.json;
//   - writes the verdict on the pull request, every time;
//   - in `merge` mode, when every rule passes, merges it, deletes the branch
//     and starts the workflows a merge by a person would have started (a merge
//     made with a workflow's own token starts none).
// Anything else leaves the pull request open and, when the rules say so, asks
// for a review, which is how the repo's owner hears about it.
//
// What a run cannot bend: the rules file, the entry's File list and this script
// are read from the commit the run was started on, never from the run's branch.
// A change under .github/ is on the never list, so a run cannot merge a change
// to its own gate. The backlog file may change by exactly this entry's own tick
// and the date it was completed.
//
// Three more rules are off unless the rules file asks for them:
//   - `checks.start`: a workflow to start on the pull request's branch, for a
//     repo whose own checks skip a run's pull request (an iOS repo's Test does,
//     to save a Mac). Its result is then the one that counts, not the routine's
//     word that the tests passed. It is started only when nothing else holds
//     the pull request.
//   - `checks.main_may_change`: the only files that may have changed on the
//     default branch since the run branched. Anything else means the tested code
//     is not the code a merge would make, so the pull request is held.
//   - `content_holds`: text that holds a changed source file wherever it stands,
//     before or after the change (a view's `import SwiftUI`, a stored type's
//     `@Model`), so a file with an unlisted name is still caught.
//
// It never fails a run. A pull request it could not judge stays open, which is
// the safe side, and the reason is in the job summary.
//
// Repo-agnostic: everything about the project lives in the rules file. No
// dependencies; Node 18+ (global fetch).
'use strict';

const fs = require('fs');
const { parseEntries } = require('./todo-sync.cjs');

const RULES_PATH = '.github/merge-gate.json';
const SAFE_ID_RE = /^[A-Za-z0-9._-]+$/;
// The note the routine appends to an entry's title line when it ticks it.
const COMPLETED_SUFFIX_RE = /^ [—-] Completed: \d{4}-\d{2}-\d{2}( \(PR #\d+\))?$/;
// The same note on a line of its own, as the entry format in CLAUDE.md shows it.
const COMPLETED_LINE_RE = /^ {2}- Completed: \d{4}-\d{2}-\d{2}( \(PR #\d+\))?$/;
// Check conclusions that are not a failure.
const QUIET_CONCLUSIONS = ['success', 'neutral', 'skipped'];

// ── Rules ────────────────────────────────────────────────────────────

// A glob as a RegExp over a whole repo-relative path. `**` crosses folders,
// `*` stays inside one, and a leading `**/` also matches the repo root.
function globToRegExp(glob) {
    const g = String(glob || '');
    let out = '';
    for (let i = 0; i < g.length; i++) {
        const c = g[i];
        if (c === '*') {
            if (g[i + 1] === '*') {
                if (g[i + 2] === '/') { out += '(?:.*/)?'; i += 2; } else { out += '.*'; i += 1; }
            } else {
                out += '[^/]*';
            }
        } else {
            out += c.replace(/[.+?^${}()|[\]\\]/g, '\\$&');
        }
    }
    return new RegExp('^' + out + '$');
}

function matchesAny(path, globs) {
    return (Array.isArray(globs) ? globs : []).some(function (g) {
        return globToRegExp(g).test(path);
    });
}

// The rules with every list and number present, so the checks below never
// read an undefined. What a rules file leaves out falls on the side that
// holds: no allowed folder, a limit of zero, the first five runs held. (A
// never list left out forbids nothing by itself, but a file must still be in
// an allowed folder and named by the entry.)
function normalizeRules(raw) {
    const r = raw && typeof raw === 'object' ? raw : {};
    const visual = r.visual && typeof r.visual === 'object' ? r.visual : {};
    const limits = r.limits && typeof r.limits === 'object' ? r.limits : {};
    const checks = r.checks && typeof r.checks === 'object' ? r.checks : {};
    function list(v) {
        return (Array.isArray(v) ? v : []).filter(function (x) { return typeof x === 'string' && x; });
    }
    function count(v) {
        return typeof v === 'number' && v >= 0 ? Math.floor(v) : 0;
    }
    return {
        normalized: true,
        backlog: typeof r.backlog === 'string' && r.backlog ? r.backlog : 'TODO.md',
        branchPrefix: typeof r.branch_prefix === 'string' ? r.branch_prefix : 'claude/',
        label: typeof r.label === 'string' && r.label ? r.label : 'merge-gate',
        holdFirst: typeof r.hold_first === 'number' ? count(r.hold_first) : 5,
        requestReviewFrom: typeof r.request_review_from === 'string' ? r.request_review_from : '',
        holdVerify: visual.hold_entries_with_verify_line !== false,
        holdVisualFiles: visual.hold_files !== false,
        visualSkipsLimits: visual.skip_limits === true,
        visualFiles: list(visual.files),
        allowedRoots: list(r.allowed_roots),
        tests: list(r.tests),
        bookkeeping: list(r.bookkeeping),
        never: list(r.never),
        maxSourceFiles: count(limits.source_files),
        maxChangedLines: count(limits.changed_lines),
        requiredChecks: list(checks.required),
        startCheck: typeof checks.start === 'string' ? checks.start : '',
        // null is the rule switched off; an empty list allows no change at all.
        mainMayChange: Array.isArray(checks.main_may_change) ? list(checks.main_may_change) : null,
        contentHolds: (Array.isArray(r.content_holds) ? r.content_holds : []).map(function (h) {
            const hold = h && typeof h === 'object' ? h : {};
            return {
                contains: list(hold.contains),
                reason: typeof hold.reason === 'string' && hold.reason ? hold.reason : 'holds something the rules file keeps for a person',
            };
        }).filter(function (h) { return h.contains.length > 0; }),
        waitMinutes: typeof checks.wait_minutes === 'number' && checks.wait_minutes > 0 ? checks.wait_minutes : 20,
        afterMerge: list(r.after_merge_workflows),
    };
}

// ── The entry ────────────────────────────────────────────────────────

// The repo-relative paths an entry's `File:` line names. Paths are the
// backticked items; a line with no backticks is split on commas.
function entryFiles(block) {
    const out = [];
    String(block || '').split('\n').forEach(function (line) {
        const m = /^\s*-\s*File:\s*(.*)$/i.exec(line);
        if (!m) return;
        const ticked = m[1].match(/`[^`]+`/g);
        const items = ticked
            ? ticked.map(function (t) { return t.slice(1, -1); })
            : m[1].split(',');
        items.forEach(function (item) {
            const p = item.trim().replace(/^\.\//, '');
            if (p && out.indexOf(p) === -1) out.push(p);
        });
    });
    return out;
}

function hasVerifyLine(block) {
    return /^\s*-\s*Verify:\s*\S/im.test(String(block || ''));
}

// Whether the entry is about something you look at: it has a Verify line, or its
// File line names a file on the visual list. Read from the entry a person
// approved and never from what the run changed, so a run cannot make itself one.
function isVisualEntry(block, rules) {
    return hasVerifyLine(block) || entryFiles(block).some(function (p) {
        return matchesAny(p, rules.visualFiles);
    });
}

// The entry's first line, as it stands in the backlog file.
function titleLine(block) {
    return String(block || '').split('\n')[0] || '';
}

// Whether a pull request's change to the backlog file is exactly this entry's
// tick: one line out, the same line back in with its box checked and, at most,
// the completion note the routine appends, on that line or on one of its own
// right above this entry's id marker. `patch` is the file's diff as the
// pull request files list gives it. Returns '' when it is, else the reason.
function backlogChangeProblem(patch, entryBlock) {
    if (typeof patch !== 'string' || !patch) return 'the change to the backlog file could not be read';
    const removed = [];
    const added = [];
    const marker = String(entryBlock || '').split('\n').filter(function (l) { return /^\s*<!--\s*id:/.test(l); })[0] || '';
    let noteLines = 0;
    patch.split('\n').forEach(function (line, i, all) {
        if (line.indexOf('@@') === 0 || line.indexOf('\\') === 0) return;
        if (line[0] === '-') removed.push(line.slice(1));
        if (line[0] !== '+') return;
        if (marker && COMPLETED_LINE_RE.test(line.slice(1)) && all[i + 1] === ' ' + marker) { noteLines += 1; return; }
        added.push(line.slice(1));
    });
    if (noteLines > 1) return 'the backlog file changes by more than this entry\'s tick';
    if (removed.length !== 1 || added.length !== 1) {
        return 'the backlog file changes by more than this entry\'s tick';
    }
    const open = titleLine(entryBlock);
    if (!/^- \[ \] /.test(open) || removed[0] !== open) {
        return 'the line taken out of the backlog file is not this entry\'s title';
    }
    const title = open.slice('- [ ] '.length);
    if (!/^- \[[xX]\] /.test(added[0]) || added[0].slice('- [x] '.length).indexOf(title) !== 0) {
        return 'the line put into the backlog file is not this entry, ticked';
    }
    const rest = added[0].slice('- [x] '.length + title.length);
    if (rest && !COMPLETED_SUFFIX_RE.test(rest)) {
        return 'the ticked line carries more than a completion date';
    }
    return '';
}

// ── The change ───────────────────────────────────────────────────────

// What kind of file a changed path is, for the rules: 'backlog', 'test',
// 'bookkeeping' or 'source'.
function fileKind(path, rules) {
    if (path === rules.backlog) return 'backlog';
    if (matchesAny(path, rules.tests)) return 'test';
    if (matchesAny(path, rules.bookkeeping)) return 'bookkeeping';
    return 'source';
}

// Hold a pull request's files against the rules. `files` is the pull request
// files list ({ filename, status, additions, deletions, previous_filename,
// patch }). Returns { reasons, facts }: every rule it breaks, in plain words,
// and the counts the verdict quotes. Checks and mergeability are judged apart.
function judgeChange(entryBlock, files, rawRules) {
    const rules = rawRules && rawRules.normalized === true ? rawRules : normalizeRules(rawRules);
    const reasons = [];
    const named = entryFiles(entryBlock);
    const list = Array.isArray(files) ? files : [];
    let sourceFiles = 0;
    let changedLines = 0;
    let backlogSeen = false;

    if (rules.holdVerify && hasVerifyLine(entryBlock)) {
        reasons.push('the entry has a Verify line, so it changes something you look at');
    }
    if (!list.length) reasons.push('the pull request changes no files');

    list.forEach(function (f) {
        const path = String((f && f.filename) || '');
        const was = f && f.previous_filename ? String(f.previous_filename) : '';
        const tick = '`' + path + '`';
        if (!path) { reasons.push('a changed file has no name'); return; }
        // The never list is asked first and of both names of a moved file, so
        // no other rule can let one of its files through.
        if (matchesAny(path, rules.never) || (was && matchesAny(was, rules.never))) {
            reasons.push(tick + ' is on the never list');
            return;
        }
        if (f.status === 'removed') { reasons.push(tick + ' is deleted'); return; }
        if (f.status === 'renamed' || f.status === 'copied' || was) {
            reasons.push(tick + ' is moved or copied');
            return;
        }
        const kind = fileKind(path, rules);
        if (kind === 'backlog') {
            backlogSeen = true;
            const problem = backlogChangeProblem(f.patch, entryBlock);
            if (problem) reasons.push(problem);
            return;
        }
        if (rules.holdVisualFiles && matchesAny(path, rules.visualFiles)) {
            reasons.push(tick + ' is a file you look at');
            return;
        }
        if (kind === 'test' || kind === 'bookkeeping') return;
        const inRoot = rules.allowedRoots.some(function (root) { return path.indexOf(root) === 0; });
        if (!inRoot) { reasons.push(tick + ' is outside the folders a run may change alone'); return; }
        if (named.indexOf(path) === -1) { reasons.push(tick + ' is not a file the entry named'); return; }
        sourceFiles += 1;
        changedLines += (Number(f.additions) || 0) + (Number(f.deletions) || 0);
    });

    if (list.length && !backlogSeen) reasons.push('the entry is not ticked in this pull request');
    const overFiles = sourceFiles > rules.maxSourceFiles;
    const overLines = changedLines > rules.maxChangedLines;
    const limitsLifted = (overFiles || overLines) && rules.visualSkipsLimits && isVisualEntry(entryBlock, rules);
    if (overFiles && !limitsLifted) {
        reasons.push(sourceFiles + ' source files change, and the limit is ' + rules.maxSourceFiles);
    }
    if (overLines && !limitsLifted) {
        reasons.push(changedLines + ' lines change outside tests, and the limit is ' + rules.maxChangedLines);
    }
    return {
        reasons: reasons,
        facts: {
            sourceFiles: sourceFiles, changedLines: changedLines, files: list.length, limitsLifted: limitsLifted,
        },
    };
}

// Why a source file's text holds the pull request, or '' when it does not.
function contentProblem(text, rules) {
    const found = rules.contentHolds.filter(function (h) {
        return h.contains.some(function (c) { return String(text || '').indexOf(c) !== -1; });
    })[0];
    return found ? found.reason : '';
}

// The check runs without the required ones that were skipped. A repo that
// names a workflow to start has a check of the same name that skips a run's
// pull request, and that one says nothing about the code.
function withoutSkipped(checkRuns, required) {
    return (Array.isArray(checkRuns) ? checkRuns : []).filter(function (r) {
        return !(r && r.conclusion === 'skipped' && (required || []).indexOf(r.name) !== -1);
    });
}

// Where a commit's checks stand against the required ones: 'green', 'failed',
// 'pending' (something is still running, or a required check has not shown
// up yet) with the names that decide it.
function checksState(checkRuns, required) {
    const runs = Array.isArray(checkRuns) ? checkRuns : [];
    // The newest run of each name is the one that counts (a re-run replaces).
    const latest = {};
    runs.forEach(function (r) {
        if (!r || !r.name) return;
        const seen = latest[r.name];
        if (!seen || Number(r.id) > Number(seen.id)) latest[r.name] = r;
    });
    const names = Object.keys(latest);
    const failed = names.filter(function (n) {
        const r = latest[n];
        return r.status === 'completed' && QUIET_CONCLUSIONS.indexOf(r.conclusion) === -1;
    });
    if (failed.length) return { state: 'failed', names: failed };
    const running = names.filter(function (n) { return latest[n].status !== 'completed'; });
    const missing = (Array.isArray(required) ? required : []).filter(function (n) {
        return !latest[n];
    });
    if (running.length || missing.length) return { state: 'pending', names: running.concat(missing) };
    const notPassed = (Array.isArray(required) ? required : []).filter(function (n) {
        return latest[n].conclusion !== 'success';
    });
    if (notPassed.length) return { state: 'failed', names: notPassed };
    return { state: 'green', names: [] };
}

// What the gate does with a judged pull request: 'merge', 'would-merge' (every
// rule passed but this run may not merge) or 'hold'. `why` says, for
// would-merge, which of the three reasons keeps it open.
function decide(opts) {
    const o = opts || {};
    if (o.reasons && o.reasons.length) return { action: 'hold', why: '' };
    if (o.mode !== 'merge') return { action: 'would-merge', why: 'report' };
    if (o.autoMerge === 'false') return { action: 'would-merge', why: 'held-run' };
    if (o.judgedBefore < o.holdFirst) return { action: 'would-merge', why: 'first-runs' };
    return { action: 'merge', why: '' };
}

function plural(n, word) {
    const count = Number(n) || 0;
    return count + ' ' + word + (count === 1 ? '' : 's');
}

// The verdict, as the comment on the pull request.
function buildComment(v) {
    const lines = [];
    const facts = v.facts || {};
    if (v.action === 'merge') {
        lines.push('**Merge gate: merged.** Every low-risk rule passed.');
    } else if (v.action === 'would-merge') {
        lines.push('**Merge gate: would merge.** Every low-risk rule passed, and nothing was merged.');
        if (v.why === 'first-runs') {
            lines.push('');
            lines.push('This is gated run ' + (v.judgedBefore + 1) + ' of the first ' + v.holdFirst + ', which all wait for a person.');
        } else if (v.why === 'held-run') {
            lines.push('');
            lines.push('The run was started with its pull request held, so merging is a person\'s.');
        } else {
            lines.push('');
            lines.push('The gate ran in report mode, which never merges.');
        }
    } else {
        lines.push('**Merge gate: held.** This pull request waits for a person.');
        lines.push('');
        (v.reasons || []).forEach(function (r) { lines.push('- ' + r.charAt(0).toUpperCase() + r.slice(1) + '.'); });
    }
    lines.push('');
    lines.push('Counted: ' + plural(facts.sourceFiles, 'source file') + ' and ' + plural(facts.changedLines, 'changed line')
        + ' outside tests, of ' + plural(facts.files, 'file') + ' in all. Checks: ' + (v.checks || 'not read') + '.');
    if (facts.limitsLifted) {
        lines.push('');
        lines.push('It is over the size limit, which does not hold an entry about something you look at.');
    }
    if (v.started && v.started.length) {
        lines.push('');
        lines.push('Started after the merge: ' + v.started.join(', ') + '.');
    } else if (v.action === 'merge' && v.startsNothing) {
        lines.push('');
        lines.push('Nothing was started after the merge, so this change is in no new build yet.');
    }
    return lines.join('\n');
}

// ── CLI ──────────────────────────────────────────────────────────────

function notice(kind, msg) {
    console.log('::' + kind + '::' + String(msg).replace(/\r?\n/g, ' '));
}

function makeSummary(env) {
    return function (line) {
        console.log(line);
        const file = env.GITHUB_STEP_SUMMARY;
        if (file) {
            try { fs.appendFileSync(file, line + '\n'); } catch (_) { /* best-effort */ }
        }
    };
}

function sleepMs(ms) {
    return new Promise(function (resolve) { setTimeout(resolve, ms); });
}

// One GitHub REST call with the job's own token. Resolves to { status, data }
// and never throws on an HTTP error.
async function github(deps, method, path, body) {
    const env = deps.env;
    const base = String(env.GITHUB_API_URL || 'https://api.github.com').replace(/\/+$/, '');
    const headers = {
        Accept: 'application/vnd.github+json',
        Authorization: 'Bearer ' + env.GH_TOKEN,
        'X-GitHub-Api-Version': '2022-11-28',
        'User-Agent': 'merge-gate',
    };
    if (body) headers['Content-Type'] = 'application/json';
    const res = await deps.fetch(base + path, {
        method: method,
        headers: headers,
        body: body ? JSON.stringify(body) : undefined,
    });
    const text = await res.text();
    let data = null;
    if (text) {
        try { data = JSON.parse(text); } catch (_) { data = text; }
    }
    return { status: res.status, data: data };
}

// Every page of a list call (100 a page, at most `maxPages`). `pick` takes the
// array out of a page's body. Returns null when a page could not be read.
async function listAll(deps, path, pick, maxPages) {
    const out = [];
    const sep = path.indexOf('?') === -1 ? '?' : '&';
    for (let page = 1; page <= (maxPages || 10); page++) {
        const res = await github(deps, 'GET', path + sep + 'per_page=100&page=' + page);
        if (res.status !== 200) return null;
        const items = pick ? pick(res.data) : res.data;
        if (!Array.isArray(items)) return null;
        items.forEach(function (i) { out.push(i); });
        if (items.length < 100) return out;
    }
    return out;
}

// Wait for the head commit's checks to settle: { state, names } as
// checksState gives it, with 'pending' meaning the wait ran out.
async function waitForChecks(deps, repo, sha, rules) {
    const deadline = deps.now() + rules.waitMinutes * 60 * 1000;
    let last = { state: 'pending', names: rules.requiredChecks.slice() };
    for (;;) {
        const runs = await listAll(deps, '/repos/' + repo + '/commits/' + sha + '/check-runs',
            function (d) { return d && d.check_runs; }, 3);
        if (runs) {
            last = checksState(rules.startCheck ? withoutSkipped(runs, rules.requiredChecks) : runs, rules.requiredChecks);
            if (last.state !== 'pending') return last;
        }
        if (deps.now() >= deadline) return last;
        await deps.sleep(20000);
    }
}

// Start the rules file's check workflow on the pull request's branch, unless
// the required checks are already there. Returns '' or why it could not.
async function startCheckWorkflow(deps, repo, head, rules) {
    const runs = await listAll(deps, '/repos/' + repo + '/commits/' + head.sha + '/check-runs',
        function (d) { return d && d.check_runs; }, 3);
    if (!runs) return 'its checks could not be read';
    const there = withoutSkipped(runs, rules.requiredChecks).map(function (r) { return r && r.name; });
    if (rules.requiredChecks.every(function (n) { return there.indexOf(n) !== -1; })) return '';
    const res = await github(deps, 'POST', '/repos/' + repo + '/actions/workflows/' + encodeURIComponent(rules.startCheck) + '/dispatches', { ref: head.ref });
    // 204 on github.com today; 200 when the answer carries the new run's id.
    if (res.status !== 204 && res.status !== 200) return rules.startCheck + ' could not be started on its branch (' + res.status + ')';
    return '';
}

// Hold a pull request's changed source files against `content_holds`, each as
// it was on the commit the run started on and as the run left it.
async function contentReasons(deps, repo, sha, files, rules) {
    const out = [];
    for (let i = 0; i < files.length; i++) {
        const f = files[i] || {};
        const path = String(f.filename || '');
        if (!path || f.status === 'removed' || fileKind(path, rules) !== 'source') continue;
        // Held already, whatever is in it.
        if (matchesAny(path, rules.never) || (rules.holdVisualFiles && matchesAny(path, rules.visualFiles))) continue;
        let before = '';
        if (f.status !== 'added') {
            try { before = deps.readFile(path); } catch (_) { before = null; }
        }
        const res = await github(deps, 'GET', '/repos/' + repo + '/contents/' + path.split('/').map(encodeURIComponent).join('/') + '?ref=' + sha);
        const after = res.status === 200 && res.data && res.data.encoding === 'base64' && typeof res.data.content === 'string'
            ? Buffer.from(res.data.content, 'base64').toString('utf8') : null;
        if (before === null || after === null) {
            out.push('`' + path + '` could not be read to check what is in it');
            continue;
        }
        const problem = contentProblem(before, rules) || contentProblem(after, rules);
        if (problem) out.push('`' + path + '` ' + problem);
    }
    return out;
}

// Whether the default branch has moved, since the run branched, in a file that
// could change what was tested. Returns '' or the reason to hold.
async function mainMovedProblem(deps, repo, sha, defaultBranch, rules) {
    const res = await github(deps, 'GET', '/repos/' + repo + '/compare/' + sha + '...' + encodeURIComponent(defaultBranch) + '?per_page=100');
    if (res.status !== 200 || !res.data || typeof res.data.ahead_by !== 'number') {
        return 'whether ' + defaultBranch + ' moved while it ran could not be read';
    }
    if (res.data.ahead_by === 0) return '';
    const files = Array.isArray(res.data.files) ? res.data.files : null;
    // GitHub lists at most 300 files here, so a full list may be a cut one.
    if (!files || files.length >= 300) return defaultBranch + ' moved while it ran, by more than could be read';
    const other = files.filter(function (f) {
        return !matchesAny(String(f.filename || ''), rules.mainMayChange)
            || (f.previous_filename && !matchesAny(String(f.previous_filename), rules.mainMayChange));
    })[0];
    return other ? defaultBranch + ' changed `' + other.filename + '` while it ran, so what was tested is not what would be merged' : '';
}

// The pull request, asked again until GitHub has worked out whether it can
// merge (it answers null for a few seconds after a push).
async function readMergeable(deps, repo, number) {
    let pr = null;
    for (let i = 0; i < 6; i++) {
        const res = await github(deps, 'GET', '/repos/' + repo + '/pulls/' + number);
        if (res.status !== 200) return null;
        pr = res.data;
        if (pr && pr.mergeable !== null && pr.mergeable !== undefined) return pr;
        await deps.sleep(5000);
    }
    return pr;
}

async function run(deps) {
    const env = deps.env;
    const summary = makeSummary(env);
    const repo = String(env.GITHUB_REPOSITORY || '');
    const entryId = String(env.ENTRY_ID || '').trim();
    const mode = String(env.GATE || '').trim().toLowerCase();
    const autoMerge = String(env.AUTO_MERGE || '').trim().toLowerCase();
    const defaultBranch = String(env.DEFAULT_BRANCH || 'main');

    summary('## Merge gate');
    if (mode !== 'report' && mode !== 'merge') {
        summary('- The run was not started with the gate. Nothing to do.');
        return 0;
    }
    if (!repo || !env.GH_TOKEN) {
        summary('- No repository or token to work with. The pull request, if any, stays open.');
        return 0;
    }
    if (!entryId || !SAFE_ID_RE.test(entryId)) {
        summary('- The run names no single entry, so there is nothing to hold its pull request against. It stays open.');
        return 0;
    }

    let rules;
    try {
        rules = normalizeRules(JSON.parse(deps.readFile(RULES_PATH)));
    } catch (e) {
        summary('- No readable rules file at `' + RULES_PATH + '`. The pull request stays open.');
        return 0;
    }

    let entry = null;
    try {
        entry = parseEntries(deps.readFile(rules.backlog)).filter(function (e) { return e.id === entryId; })[0] || null;
    } catch (_) { entry = null; }
    if (!entry) {
        summary('- The entry is not in `' + rules.backlog + '` at the commit this run started on. The pull request stays open.');
        return 0;
    }

    // The pull request this run opened: open, against the default branch,
    // carrying the entry's marker, and no older than the run itself.
    const runRes = env.RUN_ID ? await github(deps, 'GET', '/repos/' + repo + '/actions/runs/' + env.RUN_ID) : null;
    const runStarted = runRes && runRes.status === 200 && runRes.data ? Date.parse(runRes.data.created_at) : NaN;
    if (isNaN(runStarted)) {
        // Without it an older pull request for the same entry, one a person is
        // holding, could be taken for this run's.
        summary('- When this run started could not be read, so its pull request cannot be told from an older one. Nothing was merged.');
        return 0;
    }
    const open = await listAll(deps, '/repos/' + repo + '/pulls?state=open&base=' + encodeURIComponent(defaultBranch), null, 3);
    if (!open) {
        summary('- The open pull requests could not be listed. Nothing was merged.');
        return 0;
    }
    const marker = new RegExp('<!--\\s*id:\\s*' + entryId.replace(/[.]/g, '\\.') + '\\s*-->');
    const mine = open.filter(function (p) {
        if (!p || typeof p.body !== 'string' || !marker.test(p.body)) return false;
        return Date.parse(p.created_at) >= runStarted;
    });
    if (!mine.length) {
        summary('- This run opened no pull request for "' + entry.title + '". Nothing to judge.');
        return 0;
    }
    if (mine.length > 1) {
        summary('- ' + mine.length + ' open pull requests carry this entry\'s id. None was merged.');
        return 0;
    }
    const number = mine[0].number;
    summary('- Pull request #' + number + ' for "' + entry.title + '".');

    const reasons = [];
    const head = mine[0].head || {};
    const headRepo = head.repo && head.repo.full_name;
    if (headRepo !== repo) reasons.push('its branch is in another repository');
    if (rules.branchPrefix && String(head.ref || '').indexOf(rules.branchPrefix) !== 0) {
        reasons.push('its branch is not one a run makes');
    }
    if (mine[0].draft) reasons.push('it is a draft');

    const files = await listAll(deps, '/repos/' + repo + '/pulls/' + number + '/files', null, 10);
    let facts = { sourceFiles: 0, changedLines: 0, files: 0 };
    if (!files) {
        reasons.push('its files could not be listed');
    } else {
        const judged = judgeChange(entry.block, files, rules);
        judged.reasons.forEach(function (r) { reasons.push(r); });
        facts = judged.facts;
        if (rules.contentHolds.length) {
            (await contentReasons(deps, repo, head.sha, files, rules)).forEach(function (r) { reasons.push(r); });
        }
    }

    // A check this job has to start costs a runner, so it is not spent on a
    // pull request a person will look at anyway.
    let startProblem = '';
    const spared = !!rules.startCheck && reasons.length > 0;
    if (rules.startCheck && rules.requiredChecks.length && !spared) {
        startProblem = await startCheckWorkflow(deps, repo, head, rules);
    }
    const checks = spared || startProblem
        ? { state: 'unread', names: [] }
        : await waitForChecks(deps, repo, head.sha, rules);
    let checksLine = 'green';
    if (spared) {
        checksLine = 'not started, because it is held anyway';
    } else if (startProblem) {
        checksLine = 'not started';
        reasons.push(startProblem);
    } else if (!rules.requiredChecks.length) {
        checksLine = 'none required by the rules file';
        reasons.push('the rules file names no check that must pass');
    } else if (checks.state === 'failed') {
        checksLine = 'failed (' + checks.names.join(', ') + ')';
        reasons.push('a check failed: ' + checks.names.join(', '));
    } else if (checks.state === 'pending') {
        checksLine = 'not finished after ' + rules.waitMinutes + ' minutes (' + checks.names.join(', ') + ')';
        reasons.push('its checks had not finished after ' + rules.waitMinutes + ' minutes: ' + checks.names.join(', '));
    }

    if (rules.mainMayChange && !reasons.length) {
        const moved = await mainMovedProblem(deps, repo, head.sha, defaultBranch, rules);
        if (moved) reasons.push(moved);
    }

    const pr = await readMergeable(deps, repo, number);
    if (!pr) {
        reasons.push('it could not be read again before merging');
    } else {
        if (pr.state !== 'open') reasons.push('it is no longer open');
        if (pr.head && pr.head.sha !== head.sha) reasons.push('its branch changed while it was being judged');
        if (pr.mergeable !== true) reasons.push('GitHub says it cannot merge cleanly');
    }

    // How many pull requests the gate has judged before this one.
    const labelled = await listAll(deps, '/repos/' + repo + '/issues?state=all&labels=' + encodeURIComponent(rules.label), null, 3);
    let judgedBefore = 0;
    if (labelled) {
        judgedBefore = labelled.filter(function (i) { return i && i.pull_request && i.number !== number; }).length;
    } else if (rules.holdFirst > 0) {
        reasons.push('the earlier gated pull requests could not be counted');
    }

    const decision = decide({
        reasons: reasons,
        mode: mode,
        autoMerge: autoMerge,
        judgedBefore: judgedBefore,
        holdFirst: rules.holdFirst,
    });
    let action = decision.action;
    const started = [];

    if (action === 'merge') {
        const merged = await github(deps, 'PUT', '/repos/' + repo + '/pulls/' + number + '/merge', {
            merge_method: 'merge',
            sha: head.sha,
        });
        if (merged.status !== 200) {
            action = 'hold';
            reasons.push('GitHub refused the merge (' + merged.status + ')');
        } else {
            const gone = await github(deps, 'DELETE', '/repos/' + repo + '/git/refs/heads/' + String(head.ref).split('/').map(encodeURIComponent).join('/'));
            if (gone.status !== 204) notice('warning', 'Merged, but the branch ' + head.ref + ' was not deleted (' + gone.status + ').');
            for (let i = 0; i < rules.afterMerge.length; i++) {
                const wf = rules.afterMerge[i];
                const res = await github(deps, 'POST', '/repos/' + repo + '/actions/workflows/' + encodeURIComponent(wf) + '/dispatches', { ref: defaultBranch });
                if (res.status === 204) started.push(wf);
                else notice('warning', 'Merged, but ' + wf + ' was not started (' + res.status + '). Start it by hand.');
            }
        }
    }

    const body = buildComment({
        action: action,
        why: decision.why,
        reasons: reasons,
        facts: facts,
        checks: checksLine,
        judgedBefore: judgedBefore,
        holdFirst: rules.holdFirst,
        started: started,
        startsNothing: !rules.afterMerge.length,
    });
    const said = await github(deps, 'POST', '/repos/' + repo + '/issues/' + number + '/comments', { body: body });
    if (said.status !== 201) notice('warning', 'The verdict could not be written on the pull request (' + said.status + ').');
    const tagged = await github(deps, 'POST', '/repos/' + repo + '/issues/' + number + '/labels', { labels: [rules.label] });
    if (tagged.status !== 200) notice('warning', 'The pull request could not be labelled (' + tagged.status + '), so it will not count toward the first ' + rules.holdFirst + '.');

    if (action !== 'merge' && rules.requestReviewFrom) {
        const who = rules.requestReviewFrom === 'owner' ? repo.split('/')[0] : rules.requestReviewFrom;
        const asked = await github(deps, 'POST', '/repos/' + repo + '/pulls/' + number + '/requested_reviewers', { reviewers: [who] });
        if (asked.status !== 201) notice('warning', 'A review could not be requested from ' + who + ' (' + asked.status + ').');
    }

    summary('');
    summary(body);
    return 0;
}

if (require.main === module) {
    run({
        env: process.env,
        fetch: fetch,
        sleep: sleepMs,
        now: Date.now,
        readFile: function (p) { return fs.readFileSync(p, 'utf8'); },
    }).then(function (code) {
        process.exit(code);
    }).catch(function (e) {
        // A gate that broke leaves the pull request open, which is the safe side.
        notice('warning', 'The merge gate stopped: ' + (e && e.message ? e.message : String(e)) + '. Nothing was merged.');
        process.exit(0);
    });
}

module.exports = {
    globToRegExp,
    matchesAny,
    normalizeRules,
    entryFiles,
    hasVerifyLine,
    isVisualEntry,
    backlogChangeProblem,
    fileKind,
    judgeChange,
    contentProblem,
    checksState,
    decide,
    buildComment,
    run,
};
