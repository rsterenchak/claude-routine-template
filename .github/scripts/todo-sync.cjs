// Todo sync — gives a TODO.md entry that was committed straight to the repo the
// same todo row the app would have made for it.
//
// The Worker's inject route only appends to TODO.md; the todo the user sees is a
// Supabase `todos` row the PWA writes itself, linked to the entry by `entry_id`
// (the uuid in the entry's trailing `<!-- id: <uuid> -->` marker). An entry
// committed by anything other than the PWA therefore lands in the file with no
// todo. This script closes that gap from CI, where the repo's Supabase secrets
// already live (the same pair claude-triage.yml uses), so the committer never
// needs a credential of its own.
//
// It only acts on entries the caller asked for:
//   - push: the unchecked entries a push ADDED to the registered backlog file,
//     and only when one of the pushed commit messages carries a
//     `Todo-Sync: create` trailer. The PWA's own injects carry no trailer, so
//     they are never touched — the app stamps its todo a moment after the
//     Worker's commit, and creating a row in that window would duplicate it.
//   - workflow_dispatch: one entry, by id (a retry after a failed run).
//
// The row mirrors what listLogic.addEntryTodo + toTodoRowPayload write for a
// chat-shipped entry: title from the headline, description = the entry as it
// sits in the file (marker and all), entry_id set, everything else default —
// except `status`, which starts `in_progress` the way a pasted entry does
// (entryParse.commitEntryToActiveProject): an entry describes work that is
// already under way, so its todo should not read as plain ACTIVE.
// A todo that already carries the entry_id is left alone, so a re-run is a no-op.
//
// Repo-agnostic: the repo comes from GITHUB_REPOSITORY and the backlog path and
// project from the inject_targets registry, so the same two files work in any
// onboarded repo. No dependencies; Node 18+ (global fetch).
'use strict';

const { execFileSync } = require('child_process');
const { randomUUID } = require('crypto');
const fs = require('fs');

const ID_MARKER_RE = /<!--\s*id:\s*(\S+?)\s*-->/;
const SAFE_ID_RE = /^[A-Za-z0-9._-]+$/;

// Same block model as the Worker (todo.js splitTodoBlocks): blocks are separated
// by blank lines, and an entry block opens with a top-level checkbox.
function splitBlocks(text) {
    return String(text || '')
        .split(/\n[ \t]*\n+/)
        .map(function (b) { return b.replace(/\s+$/, ''); })
        .filter(function (b) { return b.length > 0; });
}

// Display title for an entry block. Mirrors deriveRunTitle in claudeSheet.js —
// first non-empty line, minus the checkbox, the **[PRIORITY]** tag, any inline
// marker and a completion note — so a synced todo reads like one the app created.
function titleOf(block) {
    const lines = String(block || '').split('\n');
    let line = '';
    for (let i = 0; i < lines.length; i++) {
        if (lines[i].trim()) { line = lines[i]; break; }
    }
    line = line
        .replace(/^\s*-\s*\[[ xX]?\]\s*/, '')
        .replace(/\*\*\[[^\]]*\]\*\*\s*/, '')
        .replace(/<!-- id: \S+ -->/, '')
        // A checked entry's ` — Completed: <date>` note (entryParse.js
        // COMPLETED_SUFFIX_RE) — only reachable on a manual run by id.
        .replace(/\s*[—-]\s*Completed:.*$/i, '')
        .trim();
    return line || 'Untitled entry';
}

// Every top-level entry that carries an id marker: { id, checked, block, title }.
function parseEntries(text) {
    const out = [];
    splitBlocks(text).forEach(function (block) {
        if (!/^- \[[ xX]\]/.test(block)) return;
        const m = ID_MARKER_RE.exec(block);
        if (!m) return;
        out.push({
            id: m[1],
            checked: /^- \[[xX]\]/.test(block),
            block: block,
            title: titleOf(block),
        });
    });
    return out;
}

// The unchecked entries in `afterText` whose marker appears nowhere in
// `beforeText` — i.e. what a push added. Matching on the bare marker (not on a
// parsed entry) means an entry that was merely edited, reflowed or reopened is
// never mistaken for a new one.
function addedEntries(beforeText, afterText) {
    const before = String(beforeText || '');
    return parseEntries(afterText).filter(function (e) {
        return !e.checked && before.indexOf('<!-- id: ' + e.id + ' -->') === -1;
    });
}

// Read the two commit-message trailers. `messages` is the array of pushed commit
// messages. sync is true when any carries `Todo-Sync: create`; project is the
// last `Todo-Project: <name>` seen, or ''.
function parseTrailers(messages) {
    let sync = false;
    let project = '';
    (Array.isArray(messages) ? messages : []).forEach(function (msg) {
        String(msg || '').split('\n').forEach(function (line) {
            const s = /^\s*Todo-Sync:\s*(\S+)\s*$/i.exec(line);
            if (s && s[1].toLowerCase() === 'create') sync = true;
            const p = /^\s*Todo-Project:\s*(.+?)\s*$/i.exec(line);
            if (p) project = p[1];
        });
    });
    return { sync: sync, project: project };
}

// Choose the project a todo lands in, from the projects routed to the target
// (already ordered by position). A named project must match exactly (case-
// insensitive); with no name the first routed project wins, which is the one
// claudeSheet's projectForRepo would pick. Returns null when nothing fits.
function pickProject(projects, wantedName) {
    const list = Array.isArray(projects) ? projects : [];
    const wanted = String(wantedName || '').trim().toLowerCase();
    if (wanted) {
        return list.find(function (p) {
            return String(p.name || '').trim().toLowerCase() === wanted;
        }) || null;
    }
    return list.length ? list[0] : null;
}

// The `todos` row for an entry — the shape toTodoRowPayload produces for a fresh
// addEntryTodo item (priority 1, position 0, not completed), with the status
// set to in_progress instead of the factory's 'active' default.
function buildTodoRow(entry, projectId, id) {
    return {
        id: id || randomUUID(),
        project_id: projectId,
        title: entry.title,
        description: entry.block,
        due_date: null,
        priority: '1',
        position: 0,
        completed: false,
        status: 'in_progress',
        recurrence: null,
        entry_id: entry.id,
    };
}

// ── CLI ──────────────────────────────────────────────────────────────

function notice(kind, msg) {
    console.log('::' + kind + '::' + String(msg).replace(/\r?\n/g, ' '));
}

function summary(line) {
    console.log(line);
    const file = process.env.GITHUB_STEP_SUMMARY;
    if (file) {
        try { fs.appendFileSync(file, line + '\n'); } catch (_) { /* best-effort */ }
    }
}

async function rest(env, method, pathAndQuery, body) {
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
    const res = await fetch(base + '/rest/v1/' + pathAndQuery, {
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

// The file as it was at `sha`, '' when it did not exist there, or null when the
// commit itself is not available (a new branch's all-zero `before`, a force-push
// whose old tip is gone) — the caller then refuses to guess what was added.
function fileAt(sha, filePath) {
    if (!sha || /^0+$/.test(sha)) return null;
    try {
        execFileSync('git', ['cat-file', '-e', sha + '^{commit}'], { stdio: 'ignore' });
    } catch (_) {
        return null;
    }
    try {
        return execFileSync('git', ['show', sha + ':' + filePath], {
            encoding: 'utf8',
            stdio: ['ignore', 'pipe', 'ignore'],
            maxBuffer: 32 * 1024 * 1024,
        });
    } catch (_) {
        return '';
    }
}

async function main() {
    const env = process.env;
    const repo = String(env.GITHUB_REPOSITORY || '');
    const dryRun = String(env.DRY_RUN || '').toLowerCase() === 'true';
    const manualId = String(env.ENTRY_ID || '').trim();
    const isPush = env.GITHUB_EVENT_NAME === 'push';

    if (!env.SUPABASE_URL || !env.SUPABASE_SERVICE_ROLE_KEY) {
        notice('error', 'SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY secrets are not set on this repo.');
        return 1;
    }

    let wantedProject = String(env.PROJECT_NAME || '').trim();
    if (isPush) {
        let messages = [];
        try { messages = JSON.parse(env.COMMIT_MESSAGES || '[]'); } catch (_) { messages = []; }
        const trailers = parseTrailers(messages);
        if (!trailers.sync) {
            summary('No `Todo-Sync: create` trailer in this push — nothing to do.');
            return 0;
        }
        if (trailers.project) wantedProject = trailers.project;
    } else if (!manualId) {
        notice('error', 'A manual run needs an entry_id.');
        return 1;
    }

    // This repo's enabled registry rows. Compared in JS rather than with an
    // ilike filter: `_` is a LIKE wildcard and repo names are full of them.
    const allTargets = await rest(env, 'GET', 'inject_targets?enabled=eq.true&select=id,repo,file_path');
    const targets = (allTargets || []).filter(function (t) {
        return t && typeof t.repo === 'string' && t.repo.toLowerCase() === repo.toLowerCase() && t.file_path;
    });
    if (!targets.length) {
        notice('error', repo + ' has no enabled inject_targets row, so there is no project to put a todo in.');
        return 1;
    }

    let failures = 0;
    let handled = 0;

    for (const target of targets) {
        let afterText;
        try {
            afterText = fs.readFileSync(target.file_path, 'utf8');
        } catch (_) {
            notice('warning', 'Registered backlog file ' + target.file_path + ' is not in this checkout — skipped.');
            continue;
        }

        let entries;
        if (isPush) {
            const beforeText = fileAt(String(env.BEFORE_SHA || ''), target.file_path);
            if (beforeText === null) {
                notice('error', 'The pre-push commit is not available, so the added entries cannot be told apart. Run this workflow manually with the entry id instead.');
                failures++;
                continue;
            }
            entries = addedEntries(beforeText, afterText);
        } else {
            entries = parseEntries(afterText).filter(function (e) { return e.id === manualId; });
        }
        if (!entries.length) continue;

        const projects = await rest(env, 'GET',
            'projects?target_id=eq.' + encodeURIComponent(target.id) + '&select=id,name,position&order=position.asc');
        const project = pickProject(projects, wantedProject);

        for (const entry of entries) {
            handled++;
            if (!SAFE_ID_RE.test(entry.id)) {
                notice('error', 'Entry "' + entry.title + '" has an id this workflow will not query with — skipped.');
                failures++;
                continue;
            }
            const existing = await rest(env, 'GET',
                'todos?entry_id=eq.' + encodeURIComponent(entry.id) + '&select=id&limit=1');
            if (existing && existing.length) {
                summary('- Already has a todo: ' + entry.title);
                continue;
            }
            if (!project) {
                notice('error', wantedProject
                    ? 'No project named "' + wantedProject + '" routes to ' + repo + ' — no todo created for "' + entry.title + '".'
                    : 'No project routes to ' + repo + ' — no todo created for "' + entry.title + '".');
                failures++;
                continue;
            }
            const row = buildTodoRow(entry, project.id);
            if (dryRun) {
                summary('- Dry run, would create in ' + project.name + ': ' + entry.title);
                continue;
            }
            try {
                await rest(env, 'POST', 'todos', row);
                summary('- Created in ' + project.name + ': ' + entry.title);
            } catch (e) {
                notice('error', 'Could not create the todo for "' + entry.title + '": ' + (e && e.message ? e.message : e));
                failures++;
            }
        }
    }

    if (!handled && !failures) {
        if (isPush) {
            summary('The push added no new unchecked entries with an id marker — nothing to do.');
        } else {
            notice('error', 'No entry with id ' + manualId + ' in the registered backlog file.');
            return 1;
        }
    }
    return failures ? 1 : 0;
}

if (require.main === module) {
    main().then(function (code) {
        process.exit(code);
    }).catch(function (e) {
        notice('error', e && e.message ? e.message : String(e));
        process.exit(1);
    });
}

module.exports = {
    splitBlocks,
    titleOf,
    parseEntries,
    addedEntries,
    parseTrailers,
    pickProject,
    buildTodoRow,
};
