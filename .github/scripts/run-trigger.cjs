// Run trigger — starts a Claude run for one TODO.md entry because a commit asked
// for it, and gives that run the same record in the app a press of Run gives it.
//
// The app's Run button goes through the Worker, which needs the signed-in
// admin's session. Anything that can push to main but holds no session (a Claude
// chat pushing through GitHub) can therefore inject an entry but never start
// it. This script closes that gap from CI: a commit names an entry, and the
// workflow dispatches claude-run.yml for it with its own token.
//
// It only acts when asked, and on one entry at a time:
//   - push: a commit message carries the trailer `Run-Entry: <entry id>` on a
//     line of its own, starting in the first column. An optional second
//     trailer, `Run-Auto-Merge: false`, starts the run with its pull request
//     left open for a person to merge. A third, `Run-Gate: report` or
//     `Run-Gate: merge`, hands the pull request to the merge gate
//     (.github/scripts/merge-gate.cjs) instead of letting the run merge it.
//   - workflow_dispatch: one entry, by id — the retry path, and with dry_run a
//     safe way to see what would be started.
//
// What it refuses, each with a red job and nothing started:
//   - an id that is not an open (unchecked) entry in a registered backlog file
//     at the pushed commit;
//   - a push that names more than one entry (claude-run.yml runs one at a time
//     and GitHub keeps a single waiting run, so a second would silently replace
//     the first);
//   - a repo that already has a Claude run queued or in progress — the same
//     one-run-per-repo rule the app's Run button holds to.
// Commits made by a bot are never read, and the workflow's own `if` drops every
// push a bot made, so a run's commits and its merge can never start another run.
//
// After the dispatch it writes the run's `agent_queue` row the way the app does
// (todoMdViewer.recordEntryRunOnQueue → listLogic.insertDispatchedRun): the
// todo's newest row is patched, otherwise one is inserted. That row is what the
// app's Running list, run lock, Finished list and screenshots read, on every
// device. Best effort — the run is already going, so a failed write is a warning.
//
// The model follows the Models panel the way the Worker's dispatch does: the
// repo's `run` pick, then the owner's global one, then the workflow default. A
// third-party model starts with auto-merge off unless the registry says it is
// trusted, as it does from the app.
//
// Repo-agnostic: the repo comes from GITHUB_REPOSITORY and the backlog path from
// the inject_targets registry. No dependencies; Node 18+ (global fetch).
'use strict';

const { randomUUID } = require('crypto');
const fs = require('fs');
const { parseEntries } = require('./todo-sync.cjs');

const RUN_WORKFLOW_FILE = 'claude-run.yml';
const SAFE_ID_RE = /^[A-Za-z0-9._-]+$/;
// A trailer is a whole line that starts in the first column, so prose that
// mentions the words (an entry's text, a PR title) never reads as a request.
const RUN_ENTRY_RE = /^Run-Entry:[ \t]*(\S+)[ \t]*$/;
const RUN_AUTO_MERGE_RE = /^Run-Auto-Merge:[ \t]*(\S+)[ \t]*$/;
const RUN_GATE_RE = /^Run-Gate:[ \t]*(\S+)[ \t]*$/;

// A gate value as claude-run.yml takes it: 'merge', 'report' or '' (no gate).
// A value that is none of them reads as 'report', the one that never merges,
// so a typo cannot turn a gated run into one that merges by itself.
function normalizeGate(value) {
    const v = String(value || '').trim().toLowerCase();
    if (!v || v === 'off' || v === 'false') return '';
    return v === 'merge' ? 'merge' : 'report';
}

// Of two gate values, the one that merges less.
function stricterGate(a, b) {
    if (a === 'report' || b === 'report') return 'report';
    return a || b || '';
}

// The trailers in one commit message: { entryIds, hold } and, when the message
// asks for the merge gate, gate ('report' or 'merge'). entryIds keeps every id
// named, in order and without repeats; hold is true when auto-merge is
// switched off.
function parseRunTrailers(message) {
    const entryIds = [];
    let hold = false;
    let gate = '';
    String(message || '').split(/\r?\n/).forEach(function (line) {
        const e = RUN_ENTRY_RE.exec(line);
        if (e && entryIds.indexOf(e[1]) === -1) entryIds.push(e[1]);
        const a = RUN_AUTO_MERGE_RE.exec(line);
        if (a && a[1].toLowerCase() === 'false') hold = true;
        const g = RUN_GATE_RE.exec(line);
        if (g) gate = stricterGate(gate, normalizeGate(g[1]));
    });
    const out = { entryIds: entryIds, hold: hold };
    if (gate) out.gate = gate;
    return out;
}

// Whether a pushed commit was written or committed by a bot. A Claude run's
// commits are claude[bot]'s; GitHub's own merge commits for it are too.
function isBotCommit(commit) {
    const c = commit || {};
    return [c.author, c.committer].some(function (who) {
        const w = who || {};
        return [w.username, w.name, w.email].some(function (v) {
            return typeof v === 'string' && v.toLowerCase().indexOf('[bot]') !== -1;
        });
    });
}

// What a push asks for, from its commits (the push event's `commits` array):
// { entryId, hold } (and gate, when asked for) for the one entry it names, { entryId: '' } when it names
// none, or { error } when it names more than one or an id that is not safe to
// query with.
function readPushRequest(commits) {
    const ids = [];
    let hold = false;
    let gate = '';
    (Array.isArray(commits) ? commits : []).forEach(function (commit) {
        if (isBotCommit(commit)) return;
        const t = parseRunTrailers(commit && commit.message);
        if (!t.entryIds.length) return;
        t.entryIds.forEach(function (id) { if (ids.indexOf(id) === -1) ids.push(id); });
        if (t.hold) hold = true;
        gate = stricterGate(gate, t.gate || '');
    });
    if (!ids.length) return { entryId: '', hold: false };
    if (ids.length > 1) {
        return { error: 'This push names ' + ids.length + ' entries. A repo runs one entry at a time, so nothing was started — push one trailer per run.' };
    }
    if (!SAFE_ID_RE.test(ids[0])) {
        return { error: 'The entry id in this push has characters an id never has — nothing was started.' };
    }
    const asked = { entryId: ids[0], hold: hold };
    if (gate) asked.gate = gate;
    return asked;
}

// The entry with this id in a backlog file's text: { entry } when it is open,
// otherwise { reason: 'missing' | 'checked' }.
function findOpenEntry(text, entryId) {
    const match = parseEntries(text).filter(function (e) { return e.id === entryId; })[0];
    if (!match) return { reason: 'missing' };
    if (match.checked) return { reason: 'checked' };
    return { entry: match };
}

// The Claude runs GitHub has not finished, from a workflow-runs list.
function unfinishedRuns(runs) {
    return (Array.isArray(runs) ? runs : []).filter(function (r) {
        return r && typeof r.status === 'string' && r.status !== 'completed';
    });
}

// The run's model and third-party trust from the registry rows (every enabled
// inject_targets row, the per-user '*' rows included): the repo row's `run`
// pick, then its owner's global pick, then '' for the workflow default. Trust
// is true when either scope says so. Mirrors resolveModels in the Worker.
function resolveRunModel(rows, repo) {
    const list = Array.isArray(rows) ? rows : [];
    const wanted = String(repo || '').toLowerCase();
    const row = list.filter(function (r) {
        return r && typeof r.repo === 'string' && r.repo !== '*' && r.repo.toLowerCase() === wanted;
    })[0] || null;
    const owner = row ? String(row.user_id || '') : '';
    const global = list.filter(function (r) {
        return r && r.repo === '*' && owner && String(r.user_id || '') === owner;
    })[0] || null;
    function pick(r) {
        const m = r && r.models && typeof r.models === 'object' ? r.models.run : '';
        return typeof m === 'string' ? m.trim() : '';
    }
    const repoPick = pick(row);
    const globalPick = pick(global);
    return {
        model: repoPick || globalPick || '',
        source: repoPick ? 'repo' : globalPick ? 'global' : 'default',
        autoMerge3p: !!((row && row.auto_merge_3p === true) || (global && global.auto_merge_3p === true)),
    };
}

// claude-run.yml keeps `claude-*` (and no pick) on the plan and routes anything
// else through the gateway; the same test decides the manual-merge gate here.
function isThirdPartyModel(model) {
    return !!model && !/^claude-/.test(model);
}

// The inputs claude-run.yml is dispatched with. `model`, `auto_merge` and
// `gate` are sent only when they differ from the workflow's own defaults, as
// the Worker does.
function buildDispatchInputs(opts) {
    const o = opts || {};
    const inputs = { mode: 'entry', entry_id: o.entryId, correlation_id: o.correlationId };
    if (o.model) inputs.model = o.model;
    if (o.hold || (isThirdPartyModel(o.model) && !o.autoMerge3p)) inputs.auto_merge = 'false';
    if (o.gate === 'report' || o.gate === 'merge') inputs.gate = o.gate;
    return inputs;
}

// The agent_queue row for a run with no row yet — the shape
// listLogic.insertDispatchedRun writes.
function buildQueueRow(todo, run) {
    const row = {
        project_id: todo.project_id,
        todo_id: todo.id,
        state: 'dispatched',
        auto: false,
        entry_id: run.entryId,
        correlation_id: run.correlationId,
        context: { title: todo.title, description: todo.description || null },
    };
    if (run.runId != null) row.run_id = run.runId;
    if (run.model) row.model = run.model;
    return row;
}

// The patch for a todo that already has a row — the keys
// todoMdViewer.recordEntryRunOnQueue sends.
function buildQueuePatch(run) {
    const patch = { state: 'dispatched', entry_id: run.entryId, correlation_id: run.correlationId };
    if (run.runId != null) patch.run_id = run.runId;
    if (run.model) patch.model = run.model;
    return patch;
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

// One GitHub REST call with the workflow's own token. Resolves to
// { status, data } and never throws on an HTTP error.
async function github(deps, method, path, body) {
    const env = deps.env;
    const base = String(env.GITHUB_API_URL || 'https://api.github.com').replace(/\/+$/, '');
    const headers = {
        Accept: 'application/vnd.github+json',
        Authorization: 'Bearer ' + env.GH_TOKEN,
        'X-GitHub-Api-Version': '2022-11-28',
        'User-Agent': 'run-trigger',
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

// One Supabase REST call with the service role key. Throws on an HTTP error.
async function supabase(deps, method, pathAndQuery, body) {
    const env = deps.env;
    const base = String(env.SUPABASE_URL).replace(/\/+$/, '');
    const headers = {
        apikey: env.SUPABASE_SERVICE_ROLE_KEY,
        Authorization: 'Bearer ' + env.SUPABASE_SERVICE_ROLE_KEY,
        Accept: 'application/json',
    };
    if (body) {
        headers['Content-Type'] = 'application/json';
        headers.Prefer = 'return=minimal';
    }
    const res = await deps.fetch(base + '/rest/v1/' + pathAndQuery, {
        method: method,
        headers: headers,
        body: body ? JSON.stringify(body) : undefined,
    });
    const text = await res.text();
    if (!res.ok) {
        throw new Error(method + ' ' + pathAndQuery.split('?')[0] + ' failed (' + res.status + '): ' + text.slice(0, 300));
    }
    if (!text) return null;
    try { return JSON.parse(text); } catch (_) { return null; }
}

// The run GitHub made for this dispatch, found by the correlation id in its
// name the way the Worker's status route finds it. workflow_dispatch answers
// with no run id, and the run takes a few seconds to be listed. null when it
// has not shown up in time — the run is still going, only its id is unknown.
async function findDispatchedRun(deps, repo, correlationId) {
    for (let attempt = 0; attempt < 10; attempt++) {
        await deps.sleep(3000);
        let res;
        try {
            res = await github(deps, 'GET', '/repos/' + repo + '/actions/workflows/' + RUN_WORKFLOW_FILE + '/runs?per_page=20');
        } catch (_) {
            continue;
        }
        const runs = res.status === 200 && res.data && Array.isArray(res.data.workflow_runs) ? res.data.workflow_runs : [];
        const match = runs.filter(function (r) {
            return r && typeof r.name === 'string' && r.name.indexOf(correlationId) !== -1;
        })[0];
        if (match) return { id: match.id, url: match.html_url || '' };
    }
    return null;
}

// The todo an entry belongs to. When the same push also asked Todo sync to
// create it, that workflow is running beside this one, so wait for the row.
async function findTodo(deps, entryId, waitForSync) {
    const query = 'todos?entry_id=eq.' + encodeURIComponent(entryId) + '&select=id,project_id,title,description&limit=1';
    const attempts = waitForSync ? 18 : 1;
    for (let attempt = 0; attempt < attempts; attempt++) {
        if (attempt > 0) await deps.sleep(5000);
        const rows = await supabase(deps, 'GET', query);
        if (rows && rows.length) return rows[0];
    }
    return null;
}

// Record the dispatched run on its todo's queue row. Returns a line saying what
// was written; throws when the write failed.
async function recordRunOnQueue(deps, todo, run) {
    const byTodo = await supabase(deps, 'GET',
        'agent_queue?todo_id=eq.' + encodeURIComponent(todo.id) + '&select=id&order=created_at.desc&limit=1');
    let existing = byTodo && byTodo.length ? byTodo[0] : null;
    if (!existing) {
        const byEntry = await supabase(deps, 'GET',
            'agent_queue?entry_id=eq.' + encodeURIComponent(run.entryId) + '&select=id&order=created_at.desc&limit=1');
        existing = byEntry && byEntry.length ? byEntry[0] : null;
    }
    if (existing) {
        await supabase(deps, 'PATCH', 'agent_queue?id=eq.' + encodeURIComponent(existing.id), buildQueuePatch(run));
        return 'updated the todo\'s existing queue row';
    }
    await supabase(deps, 'POST', 'agent_queue', buildQueueRow(todo, run));
    return 'added a queue row for the todo';
}

// The whole job. `deps` carries { env, fetch, sleep, readFile, newId } so the
// tests can run it against fakes. Returns the exit code.
async function run(deps) {
    const env = deps.env;
    const summary = makeSummary(env);
    const repo = String(env.GITHUB_REPOSITORY || '');
    const isPush = env.GITHUB_EVENT_NAME === 'push';
    const dryRun = String(env.DRY_RUN || '').toLowerCase() === 'true';

    let entryId;
    let hold;
    let gate;
    let pushHasSync = false;
    if (isPush) {
        let commits = [];
        try { commits = JSON.parse(env.COMMITS || '[]'); } catch (_) { commits = []; }
        const asked = readPushRequest(commits);
        if (asked.error) { notice('error', asked.error); return 1; }
        if (!asked.entryId) {
            summary('No run trailer from a person in this push — nothing to do.');
            return 0;
        }
        entryId = asked.entryId;
        hold = asked.hold;
        gate = asked.gate || '';
        pushHasSync = (Array.isArray(commits) ? commits : []).some(function (c) {
            return /^\s*Todo-Sync:/im.test(String((c && c.message) || ''));
        });
    } else {
        entryId = String(env.ENTRY_ID || '').trim();
        hold = String(env.HOLD || '').toLowerCase() === 'true';
        gate = normalizeGate(env.GATE);
        if (!entryId) { notice('error', 'A manual run needs an entry_id.'); return 1; }
        if (!SAFE_ID_RE.test(entryId)) { notice('error', 'That entry id has characters an id never has.'); return 1; }
    }

    if (!env.GH_TOKEN) { notice('error', 'No GitHub token was passed to the script.'); return 1; }
    if (!env.SUPABASE_URL || !env.SUPABASE_SERVICE_ROLE_KEY) {
        notice('error', 'SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY secrets are not set on this repo, so the registry cannot be read. Nothing was started.');
        return 1;
    }

    // The registry: this repo's backlog files, and the rows the model comes from.
    let rows;
    try {
        rows = await supabase(deps, 'GET', 'inject_targets?enabled=eq.true&select=repo,file_path,user_id,models,auto_merge_3p');
    } catch (e) {
        notice('error', 'Could not read the registry, so the entry and its model cannot be checked. Nothing was started. ' + (e && e.message ? e.message : e));
        return 1;
    }
    const targets = (rows || []).filter(function (t) {
        return t && typeof t.repo === 'string' && t.repo.toLowerCase() === repo.toLowerCase() && t.file_path;
    });
    if (!targets.length) {
        notice('error', repo + ' has no enabled inject_targets row. Nothing was started.');
        return 1;
    }

    // The id has to be an open entry in a registered backlog file at this commit.
    let entry = null;
    let sawChecked = false;
    targets.forEach(function (target) {
        if (entry) return;
        let text;
        try { text = deps.readFile(target.file_path); } catch (_) { return; }
        const found = findOpenEntry(text, entryId);
        if (found.entry) entry = found.entry;
        else if (found.reason === 'checked') sawChecked = true;
    });
    if (!entry) {
        notice('error', sawChecked
            ? 'Entry ' + entryId + ' is already checked off, so there is nothing to run.'
            : 'No open entry with id ' + entryId + ' in this repo\'s backlog file at this commit. Nothing was started.');
        return 1;
    }

    // One run per repo at a time — refuse rather than queue behind another.
    const listed = await github(deps, 'GET', '/repos/' + repo + '/actions/workflows/' + RUN_WORKFLOW_FILE + '/runs?per_page=20');
    if (listed.status !== 200 || !listed.data || !Array.isArray(listed.data.workflow_runs)) {
        notice('error', 'Could not ask GitHub whether a Claude run is in flight (' + listed.status + '). Nothing was started.');
        return 1;
    }
    const busy = unfinishedRuns(listed.data.workflow_runs);
    if (busy.length) {
        notice('error', 'A Claude run is already queued or in progress in ' + repo + ' (' + (busy[0].html_url || busy[0].id) + '). "' + entry.title + '" was not started — ask again when that run has finished.');
        return 1;
    }

    const model = resolveRunModel(rows, repo);
    const correlationId = deps.newId();
    const inputs = buildDispatchInputs({
        entryId: entryId,
        correlationId: correlationId,
        model: model.model,
        autoMerge3p: model.autoMerge3p,
        hold: hold,
        gate: gate,
    });
    let merges = inputs.auto_merge === 'false' ? 'pull request left open' : 'auto-merge on';
    if (inputs.gate) {
        merges = inputs.auto_merge === 'false'
            ? 'pull request left open, with the merge gate\'s verdict on it'
            : 'pull request handed to the merge gate (' + inputs.gate + ')';
    }
    const modelLine = model.model ? model.model + ' (' + model.source + ' pick)' : 'the workflow default';

    if (dryRun) {
        summary('- Dry run, would start: ' + entry.title);
        summary('- Model: ' + modelLine + '; ' + merges);
        return 0;
    }

    const ref = String(env.DEFAULT_BRANCH || 'main');
    const dispatched = await github(deps, 'POST',
        '/repos/' + repo + '/actions/workflows/' + RUN_WORKFLOW_FILE + '/dispatches',
        { ref: ref, inputs: inputs });
    if (dispatched.status !== 204 && dispatched.status !== 200) {
        const detail = typeof dispatched.data === 'string' ? dispatched.data : JSON.stringify(dispatched.data || {});
        notice('error', 'GitHub refused to start the run (' + dispatched.status + '): ' + detail.slice(0, 300));
        return 1;
    }
    summary('- Started: ' + entry.title);
    summary('- Model: ' + modelLine + '; ' + merges);

    // From here the run is going. Nothing below may fail the job.
    let found = null;
    try {
        found = await findDispatchedRun(deps, repo, correlationId);
    } catch (_) { /* the id is a nicety */ }
    if (found && found.url) summary('- Run: ' + found.url);

    try {
        const todo = await findTodo(deps, entryId, pushHasSync);
        if (!todo) {
            notice('warning', 'The run started, but "' + entry.title + '" has no todo, so the app will not list the run until it merges.');
            return 0;
        }
        const wrote = await recordRunOnQueue(deps, todo, {
            entryId: entryId,
            correlationId: correlationId,
            runId: found ? found.id : null,
            model: model.model,
        });
        summary('- App record: ' + wrote);
    } catch (e) {
        notice('warning', 'The run started, but its record for the app was not written: ' + (e && e.message ? e.message : e));
    }
    return 0;
}

if (require.main === module) {
    run({
        env: process.env,
        fetch: fetch,
        sleep: sleepMs,
        readFile: function (p) { return fs.readFileSync(p, 'utf8'); },
        newId: randomUUID,
    }).then(function (code) {
        process.exit(code);
    }).catch(function (e) {
        notice('error', e && e.message ? e.message : String(e));
        process.exit(1);
    });
}

module.exports = {
    parseRunTrailers,
    isBotCommit,
    readPushRequest,
    findOpenEntry,
    unfinishedRuns,
    resolveRunModel,
    isThirdPartyModel,
    normalizeGate,
    stricterGate,
    buildDispatchInputs,
    buildQueueRow,
    buildQueuePatch,
    run,
};
