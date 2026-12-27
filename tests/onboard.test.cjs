// onboard.sh and the merge gate's rules file: the starter is written once, on an
// iOS repo that has none, and no refresh level touches it afterwards. Runs the
// real script on a throwaway repo with a local origin; `gh` and `curl` are
// stubs that fail, so nothing leaves the machine.
'use strict';

const { describe, it } = require('node:test');
const assert = require('node:assert/strict');
const { execFileSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const ROOT = path.join(__dirname, '..');
const RULES = '.github/merge-gate.json';
const MANAGED = [
    '.github/workflows/claude-unattended.yml', '.github/workflows/claude-run-trigger.yml',
    '.github/scripts/unattended.cjs', '.github/scripts/run-trigger.cjs', '.github/scripts/merge-gate.cjs',
];

function onboard(shape, files, env) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'onboard-'));
    const target = path.join(dir, 'app');
    const bin = path.join(dir, 'bin');
    fs.mkdirSync(bin);
    ['gh', 'curl'].forEach(function (name) {
        fs.writeFileSync(path.join(bin, name), '#!/bin/sh\nexit 7\n', { mode: 0o755 });
    });
    const vars = {
        PATH: bin + ':' + process.env.PATH, HOME: dir,
        GIT_AUTHOR_NAME: 't', GIT_AUTHOR_EMAIL: 't@example.com',
        GIT_COMMITTER_NAME: 't', GIT_COMMITTER_EMAIL: 't@example.com',
    };
    const git = function (args) { execFileSync('git', args, { cwd: target, env: vars, stdio: 'pipe' }); };
    Object.keys(files).forEach(function (f) {
        fs.mkdirSync(path.dirname(path.join(target, f)), { recursive: true });
        fs.writeFileSync(path.join(target, f), files[f]);
    });
    execFileSync('git', ['init', '-q', '--bare', '-b', 'main', path.join(dir, 'origin.git')], { env: vars });
    git(['init', '-q', '-b', 'main']);
    git(['remote', 'add', 'origin', 'file://' + path.join(dir, 'origin.git')]);
    git(['add', '-A']);
    git(['commit', '-q', '-m', 'start']);
    execFileSync('bash', [path.join(ROOT, 'onboard.sh'), target], {
        env: Object.assign({}, vars, { ONBOARD_NONINTERACTIVE: '1', ONBOARD_SHAPE: shape, ONBOARD_PURPOSE: 'P' }, env || {}),
        stdio: 'pipe',
    });
    const read = function (f) {
        const p = path.join(target, f);
        return fs.existsSync(p) ? fs.readFileSync(p, 'utf8') : null;
    };
    const out = { rules: read(RULES), managed: MANAGED.map(read) };
    fs.rmSync(dir, { recursive: true, force: true });
    return out;
}

const APP = { 'App/App.xcodeproj/project.pbxproj': '// project\n', 'App/App/App.swift': 'import SwiftUI\n' };
const canonical = MANAGED.map(function (f) { return fs.readFileSync(path.join(ROOT, f), 'utf8'); });

describe('onboarding', function () {
    it('gives an iOS repo the scripts and the starter rules', function () {
        const r = onboard('ios', APP);
        assert.deepEqual(r.managed, canonical);
        assert.equal(r.rules, fs.readFileSync(path.join(ROOT, 'merge-gate-ios.json'), 'utf8'));
    });
    it('never changes a repo\'s own rules, even when everything stale is overwritten', function () {
        const mine = '{"allowed_roots":["App/App/"]}\n';
        const files = Object.assign({}, APP);
        files[RULES] = mine;
        files['.github/scripts/merge-gate.cjs'] = '// an edited copy\n';
        const r = onboard('ios', files, { ONBOARD_BACKFILL_STALE: '1', ONBOARD_BACKFILL_FORCE: '1' });
        assert.equal(r.rules, mine);
        assert.deepEqual(r.managed, canonical);
    });
    it('gives any other repo the scripts and no rules file, so the gate merges nothing there', function () {
        const r = onboard('repo', { 'README.md': 'x\n' });
        assert.deepEqual(r.managed, canonical);
        assert.equal(r.rules, null);
    });
});
