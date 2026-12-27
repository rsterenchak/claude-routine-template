// Unattended runs — on a timer, starts the next backlog entry a person has
// marked as fine to run alone, always through the merge gate.
//
// An entry is marked by one line among its sub-bullets:
//     - Unattended: yes
// Only a person (or a chat pushing on a person's word) puts it there: the gate
// holds any pull request that changes the backlog file by more than its own
// entry's tick, so a run can never mark an entry.
//
// Each tick does at most one thing, and stops at the first reason not to:
//   1. it is switched off (the repository variable UNATTENDED_RUNS is not `on`);
//   2. no open entry carries the mark;
//   3. a Claude run is already queued or going;
//   4. something waits on a person: a pull request the gate judged and left
//      open, a run's pull request still open, or a last unattended run that
//      did not succeed;
//   5. the day's cap is reached (every Claude run a workflow started today
//      counts, whoever asked for it);
//   6. every marked entry has been started before (one attempt each, ever:
//      retrying is a person's).
// Otherwise it starts the first marked entry in file order that has never been
// started, by the same code the run trigger uses (run-trigger.cjs), so the
// entry is checked against the registry, the model follows the Models panel
// and the app gets its usual record of the run. The gate mode comes from the
// repository variable UNATTENDED_GATE: `merge`, or anything else for `report`.
// There is no way to start an unattended run without the gate.
//
// No model is called here. A tick that starts nothing costs a few seconds of a
// runner and no Claude usage. It never fails the workflow for a reason to
// wait: those are a green job with the reason in its summary. A red job means
// something broke (GitHub or the registry could not be read, or the start was
// refused).
//
// No dependencies; Node 18+ (global fetch).
'use strict';

const { randomUUID } = require('crypto');
const fs = require('fs');
const { parseEntries } = require('./todo-sync.cjs');
const trigger = require('./run-trigger.cjs');

const RUN_WORKFLOW_FILE = 'claude-run.yml';
const RULES_PATH = '.github/merge-gate.json';
const MARK_RE = /^\s*-\s*Unattended:\s*yes\s*$/im;
const DEFAULT_CAP = 10;

// ── Pure helpers ─────────────────────────────────────────────────────

// The open entries of a backlog file that carry the mark, in file order.
function markedEntries(text) {
    return parseEntries(text).filter(function (e) {
        return !e.checked && MARK_RE.test(e.block);
    });
}

// The day's cap from the variable: a whole number of 0 or more, else the default.
function readCap(value) {
    const s = String(value === undefined || value === null ? '' : value).trim();
    if (!/^\d+$/.test(s)) return DEFAULT_CAP;
    return parseInt(s, 10);
}

// The gate an unattended run starts with. Only the exact word `merge` merges.
function readGate(value) {
    return String(value || '').trim().toLowerCase() === 'merge' ? 'merge' : 'report';
}

// The clock in a time zone at an instant, as numbers.
function zoneParts(ms, timeZone) {
    const fmt = new Intl.DateTimeFormat('en-US', {
        timeZone: timeZone, hourCycle: 'h23',
        year: 'numeric', month: '2-digit', day: '2-digit',
        hour: '2-digit', minute: '2-digit', second: '2-digit',
    });
    const out = {};
    fmt.formatToParts(new Date(ms)).forEach(function (p) {
        if (p.type !== 'literal') out[p.type] = parseInt(p.value, 10);
    });
    return out;
}

// The instant the current day began in a time zone. A name Intl does not know
// falls back to UTC.
function startOfDay(nowMs, timeZone) {
    let zone = timeZone || 'UTC';
    try { zoneParts(nowMs, zone); } catch (_) { zone = 'UTC'; }
    function offset(ms) {
        const p = zoneParts(ms, zone);
        return Date.UTC(p.year, p.month - 1, p.day, p.hour, p.minute, p.second) - Math.floor(ms / 1000) * 1000;
    }
    const today = zoneParts(nowMs, zone);
    const wall = Date.UTC(today.year, today.month - 1, today.day);
    // Twice, so a day that begins across a clock change still lands on midnight.
    let start = wall - offset(wall);
    start = wall - offset(start);
    return start;
}

// Whether a workflow, not a person, started a run.
function startedByWorkflow(run) {
    const who = (run && (run.triggering_actor || run.actor)) || {};
    return who.type === 'Bot' || /\[bot\]$/i.test(String(who.login || ''));
}

// What the repo's Claude runs say, from the newest-first runs list:
// { inFlight, startedToday, lastFailed } — a run still queued or going, how
// many a workflow started since `dayStart`, and the newest finished run when a
// workflow started it and it did not succeed.
function readRuns(runs, dayStart) {
    const list = Array.isArray(runs) ? runs : [];
    const inFlight = list.filter(function (r) { return r && r.status !== 'completed'; })[0] || null;
    const startedToday = list.filter(function (r) {
        return r && startedByWorkflow(r) && Date.parse(r.created_at) >= dayStart;
    }).length;
    const newestDone = list.filter(function (r) { return r && r.status === 'completed'; })[0] || null;
    const lastFailed = newestDone && startedByWorkflow(newestDone) && newestDone.conclusion !== 'success'
        ? newestDone : null;
    return { inFlight: inFlight, startedToday: startedToday, lastFailed: lastFailed };
}

// The open pull requests that wait on a person before anything new starts:
// one carrying the gate's label, or one a bot opened on a run's branch.
function waitingPulls(pulls, label, branchPrefix) {
    return (Array.isArray(pulls) ? pulls : []).filter(function (p) {
        if (!p) return false;
        const labelled = (Array.isArray(p.labels) ? p.labels : []).some(function (l) { return l && l.name === label; });
        const botBranch = p.user && p.user.type === 'Bot'
            && branchPrefix && String((p.head && p.head.ref) || '').indexOf(branchPrefix) === 0;
        return labelled || botBranch;
    });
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

async function github(deps, path) {
    const env = deps.env;
    const base = String(env.GITHUB_API_URL || 'https://api.github.com').replace(/\/+$/, '');
    const res = await deps.fetch(base + path, {
        method: 'GET',
        headers: {
            Accept: 'application/vnd.github+json',
            Authorization: 'Bearer ' + env.GH_TOKEN,
            'X-GitHub-Api-Version': '2022-11-28',
            'User-Agent': 'unattended-runs',
        },
    });
    const text = await res.text();
    let data = null;
    if (text) {
        try { data = JSON.parse(text); } catch (_) { data = text; }
    }
    return { status: res.status, data: data };
}

// Whether an entry has ever been started: the app's record of a run for it, or
// any pull request carrying its id. Returns true, false, or null when neither
// could be asked (the tick then starts nothing).
async function startedBefore(deps, repo, entryId) {
    const env = deps.env;
    const url = String(env.SUPABASE_URL || '').replace(/\/+$/, '') + '/rest/v1/agent_queue?entry_id=eq.'
        + encodeURIComponent(entryId) + '&select=id&limit=1';
    const res = await deps.fetch(url, {
        method: 'GET',
        headers: {
            apikey: env.SUPABASE_SERVICE_ROLE_KEY,
            Authorization: 'Bearer ' + env.SUPABASE_SERVICE_ROLE_KEY,
        },
    });
    if (res.status !== 200) return null;
    let rows = null;
    try { rows = JSON.parse(await res.text()); } catch (_) { rows = null; }
    if (!Array.isArray(rows)) return null;
    if (rows.length) return true;
    const q = encodeURIComponent('"' + entryId + '" repo:' + repo + ' is:pr in:body');
    const found = await github(deps, '/search/issues?per_page=1&q=' + q);
    if (found.status !== 200 || !found.data || typeof found.data.total_count !== 'number') return null;
    return found.data.total_count > 0;
}

async function run(deps) {
    const env = deps.env;
    const summary = makeSummary(env);
    const repo = String(env.GITHUB_REPOSITORY || '');
    const dryRun = String(env.DRY_RUN || '').toLowerCase() === 'true';
    const on = String(env.UNATTENDED_RUNS || '').trim() === 'on';
    const cap = readCap(env.UNATTENDED_DAILY_CAP);
    const gate = readGate(env.UNATTENDED_GATE);

    summary('## Unattended runs');
    if (!on && !dryRun) {
        summary('- Switched off: the repository variable UNATTENDED_RUNS is not `on`. Nothing was looked at.');
        return 0;
    }
    if (!on) summary('- Switched off (UNATTENDED_RUNS is not `on`). This is a dry run, so it goes on to say what a tick would do.');

    let rules = {};
    try { rules = JSON.parse(deps.readFile(RULES_PATH)) || {}; } catch (_) { rules = {}; }
    const backlog = typeof rules.backlog === 'string' && rules.backlog ? rules.backlog : 'TODO.md';
    const label = typeof rules.label === 'string' && rules.label ? rules.label : 'merge-gate';
    const branchPrefix = typeof rules.branch_prefix === 'string' ? rules.branch_prefix : 'claude/';

    let marked;
    try {
        marked = markedEntries(deps.readFile(backlog));
    } catch (e) {
        notice('error', 'Could not read `' + backlog + '`. Nothing was started.');
        return 1;
    }
    if (!marked.length) {
        summary('- No open entry is marked `Unattended: yes`. Nothing to do.');
        return 0;
    }
    summary('- ' + marked.length + ' marked open ' + (marked.length === 1 ? 'entry' : 'entries') + '. Gate: ' + gate + '. Cap: ' + cap + ' a day.');

    if (!repo || !env.GH_TOKEN) { notice('error', 'No repository or token to work with. Nothing was started.'); return 1; }
    if (!env.SUPABASE_URL || !env.SUPABASE_SERVICE_ROLE_KEY) {
        notice('error', 'SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY secrets are not set on this repo. Nothing was started.');
        return 1;
    }

    const listed = await github(deps, '/repos/' + repo + '/actions/workflows/' + RUN_WORKFLOW_FILE + '/runs?per_page=100');
    if (listed.status !== 200 || !listed.data || !Array.isArray(listed.data.workflow_runs)) {
        notice('error', 'Could not read the repo\'s Claude runs (' + listed.status + '). Nothing was started.');
        return 1;
    }
    const runs = readRuns(listed.data.workflow_runs, startOfDay(deps.now(), env.TZ_NAME));
    if (runs.inFlight) {
        summary('- A Claude run is already queued or going. Nothing was started.');
        return 0;
    }

    const pulls = await github(deps, '/repos/' + repo + '/pulls?state=open&per_page=100');
    if (pulls.status !== 200 || !Array.isArray(pulls.data)) {
        notice('error', 'Could not read the open pull requests (' + pulls.status + '). Nothing was started.');
        return 1;
    }
    const waiting = waitingPulls(pulls.data, label, branchPrefix);
    if (waiting.length) {
        summary('- Waiting on a person: pull request ' + waiting.map(function (p) { return '#' + p.number; }).join(', ')
            + ' is open. Nothing new starts until it is merged or closed.');
        return 0;
    }
    if (runs.lastFailed) {
        summary('- Waiting on a person: the last unattended run did not succeed (' + (runs.lastFailed.html_url || runs.lastFailed.id)
            + '). Nothing new starts until a later run has succeeded.');
        return 0;
    }
    if (runs.startedToday >= cap) {
        summary('- The day\'s cap is reached: ' + runs.startedToday + ' of ' + cap + ' runs started by a workflow today. Nothing was started.');
        return 0;
    }

    let pick = null;
    for (let i = 0; i < marked.length; i++) {
        const before = await startedBefore(deps, repo, marked[i].id);
        if (before === null) {
            notice('error', 'Could not tell whether "' + marked[i].title + '" has been started before. Nothing was started.');
            return 1;
        }
        if (before) {
            summary('- Skipped, started before: ' + marked[i].title);
            continue;
        }
        pick = marked[i];
        break;
    }
    if (!pick) {
        summary('- Every marked entry has been started before. Retrying one is a person\'s. Nothing was started.');
        return 0;
    }

    if (dryRun) {
        summary('- Dry run, would start: ' + pick.title + ' (gate: ' + gate + ')');
        return 0;
    }
    summary('- Starting: ' + pick.title + ' (gate: ' + gate + ')');
    // The run trigger's own job, as its manual Run would do it for this entry.
    const startEnv = Object.assign({}, env, {
        GITHUB_EVENT_NAME: 'workflow_dispatch',
        ENTRY_ID: pick.id,
        GATE: gate,
        HOLD: 'false',
        DRY_RUN: 'false',
        COMMITS: '',
    });
    const code = await deps.start({
        env: startEnv,
        fetch: deps.fetch,
        sleep: deps.sleep,
        readFile: deps.readFile,
        newId: deps.newId,
    });
    if (code !== 0) notice('error', 'The start was refused. See the lines above for why.');
    return code;
}

if (require.main === module) {
    run({
        env: process.env,
        fetch: fetch,
        sleep: function (ms) { return new Promise(function (resolve) { setTimeout(resolve, ms); }); },
        now: Date.now,
        readFile: function (p) { return fs.readFileSync(p, 'utf8'); },
        newId: randomUUID,
        start: trigger.run,
    }).then(function (code) {
        process.exit(code);
    }).catch(function (e) {
        notice('error', e && e.message ? e.message : String(e));
        process.exit(1);
    });
}

module.exports = {
    markedEntries,
    readCap,
    readGate,
    startOfDay,
    startedByWorkflow,
    readRuns,
    waitingPulls,
    startedBefore,
    run,
};
