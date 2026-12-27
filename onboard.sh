#!/usr/bin/env bash
#
# onboard.sh — add the Claude routine to an EXISTING repository.
#
# Usage:
#   ./onboard.sh <path-to-target-repo>
#   ./onboard.sh ~/code/my-existing-project
#
# What it does:
#   1. Fetches the canonical routine files from the public
#      claude-routine-template repo (always current — no bundled staleness).
#   2. Detects the target project's shape (ESM vs CommonJS, working dir,
#      source dir, test/build commands) from its package.json.
#   3. Shows you a plan of what it will create and what it detected.
#   4. On your confirmation, writes ONLY the files that don't already exist
#      (never clobbers — existing files are reported and skipped).
#   5. Inside a Codespace, detects broken cross-repo git auth (the pinned
#      GITHUB_TOKEN is scoped to the launching repo, not the target) and
#      offers to swap git's credential helper to gh's full-user credentials
#      so the upcoming push works.
#   6. Offers to commit + push the files the script just created — staged
#      selectively from a tracked list so the user's other untracked files
#      are left alone. Declining prints the equivalent manual commands.
#   7. Prints a checklist of remaining manual steps with detected values
#      pre-filled where possible.
#
# Requirements: bash, curl, standard unix tools (grep, sed). No npm deps.
# Network access required (fetches from raw.githubusercontent.com) unless the
# script runs from a checkout of the template, in which case the scaffold files
# are copied from that checkout and no second host is involved.
# For the Codespace auth-fix path: gh CLI (preinstalled in Codespaces).
#
# Design decisions (see the conversation that produced this):
#   - Skip-existing, never clobber: safest default. If a file exists, the
#     script reports it and moves on. You merge manually if needed.
#   - Fetch-from-template: the template repo is the evolving source of truth.
#     This script pulls current versions so improvements propagate.
#   - Detect-then-confirm: auto-detection is a convenience, but you approve
#     the plan before anything is written.
#   - Selective git add: only files this run created are staged for commit.
#     Other untracked content in the target stays untouched.
set -euo pipefail
# ─────────────────────────────────────────────────────────────────
# Configuration — update if your template repo moves.
# ─────────────────────────────────────────────────────────────────
TEMPLATE_OWNER="rsterenchak"
TEMPLATE_REPO="claude-routine-template"
TEMPLATE_BRANCH="main"
RAW_BASE="https://raw.githubusercontent.com/${TEMPLATE_OWNER}/${TEMPLATE_REPO}/${TEMPLATE_BRANCH}"
# The set of files to fetch from the template, as repo-relative paths.
# UPDATE THIS LIST when you add new files to the template.
# Note: both manifest variants are fetched; the script keeps the right one
# based on detection and deletes the other.
#
# Files truly universal to EVERY shape (Node web apps and .NET projects):
UNIVERSAL_FILES=(
  "CLAUDE.md"
  "TODO.md"
  ".claude/routine-base.md"
  ".claude/routine.md"
  ".claude/triage.md"
  ".github/workflows/claude-run.yml"
  ".github/workflows/claude-triage.yml"
  # Todo sync: gives a TODO.md entry committed from outside the PWA (a push
  # carrying a `Todo-Sync: create` trailer) the todo row the app would have
  # made for it. Shape-agnostic — it runs on ubuntu with the runner's own Node,
  # reads the repo and backlog path from the inject_targets registry, and uses
  # the same Supabase secrets as claude-triage.yml. The script lives under
  # .github/ (not scripts/) so it lands at one fixed path in every shape and is
  # never WORKING_DIR-prefixed (see dest_path_for).
  ".github/workflows/claude-todo-sync.yml"
  ".github/scripts/todo-sync.cjs"
  # Unattended runs, all of it off until switched on. The timer does nothing
  # unless the repository variable UNATTENDED_RUNS is `on`, the trigger acts only
  # on a commit that asks for a run, and the gate judges only a run started with
  # it. The scripts sit beside todo-sync.cjs, which they load, and are managed
  # copies like it. What the gate may merge is the repo's own file,
  # .github/merge-gate.json: see IOS_FILES for the one starter there is. A repo
  # without that file never has anything merged by the gate.
  ".github/workflows/claude-unattended.yml"
  ".github/workflows/claude-run-trigger.yml"
  ".github/scripts/unattended.cjs"
  ".github/scripts/run-trigger.cjs"
  ".github/scripts/merge-gate.cjs"
)
# Node-shape files (build-pipeline + served-from-source): the npm test workflow,
# the manifest generators, and the on-demand complexity-scan workflow (Node
# shapes only — the scan reads .js/.ts-family source, so the .NET/sql shapes
# would get inert chrome; same deliberate scoping as CAPTURE_FILES).
NODE_FILES=(
  ".github/workflows/test.yml"
  "scripts/gen-src-manifest.js"
  "scripts/gen-src-manifest.cjs"
  "scripts/render-check.mjs"
  ".github/workflows/claude-complexity-scan.yml"
  ".github/workflows/claude-scan.yml"
  # The code-book pass (web shapes only — it needs the symbols index the web
  # generator writes): the routine the agent executes and the workflow that
  # dispatches it, validates codebook.json with the generator, and commits it.
  ".claude/book.md"
  ".github/workflows/claude-book.yml"
)
# Shape-specific files.
#   build-pipeline (build -> dist/ -> gh-pages): deploy.yml
#   served-from-source (served straight from main): manifest.yml
#   console (.NET console / cross-platform, no web deploy): a dotnet test
#     workflow on ubuntu, fetched from the template as test-dotnet.yml and
#     written to the target as test.yml (the "SRC>DEST" syntax in the fetch
#     loop handles the rename). No manifest generators, no deploy/manifest.
#   desktop (.NET WinForms/WPF — Windows Desktop SDK): same as console but the
#     test workflow runs on windows-latest, because WinForms/WPF don't build on
#     Linux. Fetched from the template as test-dotnet-windows.yml -> test.yml.
#   maui (.NET MAUI mobile): builds the Android head on ubuntu (installs the
#     maui-android workload). No web deploy, no manifest. Fetched from the
#     template as test-maui.yml -> test.yml. Detected BEFORE desktop, since a
#     MAUI multi-target usually lists net*-windows too.
#   ios (native iPhone app, Xcode project): build + test on a macOS runner via
#     scripts/xcode-test.sh, and a TestFlight upload after tests pass on main.
#     Fetched as test-ios.yml -> test.yml plus testflight.yml and two scripts.
#     Detected by an *.xcodeproj in a repo with no package.json and no .NET
#     project, so a React Native or MAUI repo's ios/ folder does not match.
#   sql (.sql schema/migrations repo): no build, no test. Publishes a source
#     manifest in sql mode (CREATE TABLE -> column outline) served from main
#     root, like the .NET manifest path. Gets manifest-sql.yml -> manifest.yml
#     plus the generator; no test workflow.
BUILD_PIPELINE_FILES=( ".github/workflows/deploy.yml" )
SERVED_FROM_SOURCE_FILES=( ".github/workflows/manifest.yml" )
CONSOLE_FILES=( ".github/workflows/test-dotnet.yml>.github/workflows/test.yml" )
# Capture workflow — CONSOLE ONLY. run-capture.yml does `dotnet run` on the
# auto-discovered app and reports its stdout/stderr/exit back to the Worker.
# A desktop (WinForms/WPF) app's `dotnet run` launches a GUI that hangs
# headless in CI, and maui is a mobile build with no runnable head — so this
# is deliberately NOT added to DESKTOP_FILES or MAUI_FILES.
CAPTURE_FILES=( ".github/workflows/run-capture.yml" )
DESKTOP_FILES=( ".github/workflows/test-dotnet-windows.yml>.github/workflows/test.yml" )
MAUI_FILES=( ".github/workflows/test-maui.yml>.github/workflows/test.yml" )
# ios (a native iPhone app in an Xcode project): builds and tests on a macOS
# runner and uploads to TestFlight. No web deploy, no manifest. The two scripts
# are managed copies (refreshed like the generators); scripts/ios-config.sh is
# the one authored file that holds the app's own values, written once and never
# overwritten. The template stores it at the root as ios-config.sh, so it is
# never mistaken for a script the template repo itself runs.
# .github/merge-gate.json is authored too: the merge gate's rules for this app,
# written once from a starter that merges nothing but tests until the app's
# source folders are listed in it. No refresh level touches it (neither the
# stale report nor the backfill has a case for it), so a repo's rules stay its own.
IOS_FILES=(
  ".github/workflows/test-ios.yml>.github/workflows/test.yml"
  ".github/workflows/testflight.yml"
  "scripts/xcode-test.sh"
  "scripts/testflight-upload.sh"
  "ios-config.sh>scripts/ios-config.sh"
  "merge-gate-ios.json>.github/merge-gate.json"
)
# .NET manifest publishing — the (CommonJS) scanner + a publish workflow that
# runs it in csharp mode, commits src-manifest.json to main and publishes the
# generated files alone to gh-pages, which is what Pages serves, so the
# Structure tab can fetch a C# repo's file tree without the repo's source
# being served beside it.
# Added to all three .NET shapes; repo-only stays manifest-less. The template
# stores the workflow as manifest-dotnet.yml and onboard writes it into the
# target as plain manifest.yml (the SRC>DEST rename, same as test-dotnet.yml).
DOTNET_MANIFEST_FILES=(
  "scripts/gen-src-manifest.js"
  ".github/workflows/manifest-dotnet.yml>.github/workflows/manifest.yml"
  # The code-book pass: csharp mode now builds the symbols index the book and
  # tours resolve against, so .NET repos get the Understanding tab too.
  ".claude/book.md"
  ".github/workflows/claude-book.yml"
)
# SQL manifest publishing — the same scanner run in sql mode + a publish
# workflow that serves src-manifest.json from main root (like served-from-
# source), so the Structure tab gets a Code lens + a SQL table outline. No test
# workflow (nothing to test in a schema repo); the generator alone + its
# publish workflow. Written to the target as plain manifest.yml (SRC>DEST).
SQL_MANIFEST_FILES=(
  "scripts/gen-src-manifest.js"
  ".github/workflows/manifest-sql.yml>.github/workflows/manifest.yml"
)
TEMPLATE_FILES=()  # assembled after shape detection
# Files actually created by THIS run (not skipped as already-existing). Used
# later for selective `git add` so the auto-commit-push step never sweeps up
# files the script didn't author.
files_created=()
# Files this run planned to create but could not get (fetch failed). A run
# with any of these ends non-zero so a half-scaffolded repo never reads as done.
files_failed=()
# Backfill bookkeeping (ONBOARD_BACKFILL_STALE): files this run refreshed to
# the current template (staged for commit alongside files_created), and stale
# files held back because local edits couldn't be ruled out (reported only).
files_refreshed=()
files_heldback=()
files_forced=()     # subset of files_refreshed written under ONBOARD_BACKFILL_FORCE
WRITE_FILES=true   # set by the create-prompt below; may flip false to skip writes
# ─────────────────────────────────────────────────────────────────
# Preflight (ONBOARD_PREFLIGHT=1): report-only. Runs detection and the
# create/skip listing, emits a JSON report, and exits BEFORE the fetch/write
# loop and before any repo-settings mutation. Nothing in the target repo or on
# GitHub is touched. ONBOARD_PREFLIGHT_OUT optionally names a file to also
# write the report to (the CI path uses this to POST it to the Worker).
# ─────────────────────────────────────────────────────────────────
PREFLIGHT="${ONBOARD_PREFLIGHT:-}"
PREFLIGHT_OUT="${ONBOARD_PREFLIGHT_OUT:-}"
PF_CREATE=()
PF_SKIP=()
PF_STALE=()   # preflight only: routine files that exist but differ from the template
# Where a template file actually LANDS in the target repo. Almost everything is
# repo-root relative and must stay that way: .github/workflows/* because GitHub
# only reads workflows from the root, and CLAUDE.md / TODO.md / .claude/* because
# the routine and the inject_targets row point at them there.
#
# scripts/gen-src-manifest.* is the exception. deploy.yml and manifest.yml both
# run it as `node scripts/gen-src-manifest.js` under
# `working-directory: $WORKING_DIR`, so on a repo whose project lives in a
# subfolder the generator has to sit under that subfolder. Writing it to the repo
# root instead fails the manifest step with "Cannot find module", and checking for
# it at the root reports a create for a file that already exists one level down —
# which is what made WeatherApp_TOP show a phantom missing file.
dest_path_for() {
  case "$1" in
    scripts/gen-src-manifest.*|scripts/render-check.mjs)
      if [ "$WORKING_DIR" = "." ] || [ -z "$WORKING_DIR" ]; then
        printf '%s' "$1"
      else
        printf '%s/%s' "$WORKING_DIR" "$1"
      fi
      ;;
    *) printf '%s' "$1" ;;
  esac
}
# Minimal JSON emitters — no jq dependency; values here are plain strings.
pf_esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }
pf_arr() {
  local first=1 x
  printf '['
  for x in "$@"; do
    [ $first -eq 1 ] || printf ','
    printf '"%s"' "$(pf_esc "$x")"
    first=0
  done
  printf ']'
}
# Emit an array of already-formed JSON objects (each argument is one object).
pf_objarr() {
  local first=1 x
  printf '['
  for x in "$@"; do
    [ $first -eq 1 ] || printf ','
    printf '%s' "$x"
    first=0
  done
  printf ']'
}
# One `stale[]` entry. $2 empty => JSON null (anchor line missing).
# $6 is the local-edit verdict for the file — "no" (the copy IS some template
# revision; a refresh=stale run will overwrite it), "yes" (carries edits; only
# refresh=all touches it) or "unknown" (no template history to walk). The app
# counts the "no" entries to label its Onboard button ("Onboard + refresh N"),
# so a report without this field makes that count 0 by construction.
pf_stale_obj() { # $1=file  $2=lines|""  $3=src  $4=test  $5=reason|""  $6=local_edits
  local lines="null"; [ -n "$2" ] && lines="$2"
  printf '{"file":"%s","lines":%s,"src":"%s","test":"%s","local_edits":"%s"' \
    "$(pf_esc "$1")" "$lines" "$(pf_esc "$3")" "$(pf_esc "$4")" "$(pf_esc "${6:-unknown}")"
  [ -n "$5" ] && printf ',"reason":"%s"' "$(pf_esc "$5")"
  printf '}'
}
# Collapse rc_local_edits' "no:<sha>" / "yes" / "unknown" to the three words
# the report carries.
pf_le() { case "$1" in no:*) printf 'no' ;; yes) printf 'yes' ;; *) printf 'unknown' ;; esac; }
# The routine-file comparison lives in scripts/lib/routine-compare.sh so
# check-routine-drift.sh and this script agree byte-for-byte on what "stale"
# means. Sourced from beside this script when run inside a template checkout
# (CI always is); fetched otherwise. Absent lib => preflight simply reports no
# stale files, and says so, rather than failing a read-only run.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || pwd)"
RC_LIB=""
if [ -f "$SCRIPT_DIR/scripts/lib/routine-compare.sh" ]; then
  RC_LIB="$SCRIPT_DIR/scripts/lib/routine-compare.sh"
else
  RC_LIB_TMP="$(mktemp)"
  if curl -fsSL "${RAW_BASE}/scripts/lib/routine-compare.sh" -o "$RC_LIB_TMP" 2>/dev/null; then
    RC_LIB="$RC_LIB_TMP"
  else
    rm -f "$RC_LIB_TMP"
  fi
fi
[ -n "$RC_LIB" ] && . "$RC_LIB"
# Is this script sitting in a checkout of the template itself? onboard.yml always
# runs it that way, and a laptop clone does too. Then the scaffold files are
# already on disk and section 4 copies them instead of downloading each one —
# a runner that cannot resolve raw.githubusercontent.com for a minute no longer
# leaves files missing. Both markers must exist: onboard.yml is the control
# repo's own workflow and is never scaffolded into a target, so a stray copy of
# onboard.sh dropped into some other project cannot pass for a checkout and
# have that project's CLAUDE.md or TODO.md copied into the target.
TEMPLATE_CHECKOUT=""
if [ -f "$SCRIPT_DIR/scripts/lib/routine-compare.sh" ] && [ -f "$SCRIPT_DIR/.github/workflows/onboard.yml" ]; then
  TEMPLATE_CHECKOUT="$SCRIPT_DIR"
fi
# Retry flags for the download fallback. --retry alone does not retry a failed
# name lookup; --retry-all-errors does, and is only passed where this curl has it.
CURL_RETRY=(--retry 3 --retry-delay 2)
# Captured first, not piped into grep -q: under pipefail an early-exiting grep
# can fail the pipeline and the flag would be dropped without a word.
curl_help="$(curl --help all 2>/dev/null || true)"
case "$curl_help" in
  *--retry-all-errors*) CURL_RETRY+=(--retry-all-errors) ;;
esac
# ─────────────────────────────────────────────────────────────────
# Helpers
# ─────────────────────────────────────────────────────────────────
c_bold=$'\033[1m'; c_dim=$'\033[2m'; c_grn=$'\033[32m'; c_yel=$'\033[33m'
c_red=$'\033[31m'; c_rst=$'\033[0m'
die() { echo "${c_red}error:${c_rst} $*" >&2; exit 1; }
info() { echo "${c_dim}$*${c_rst}"; }
# ─────────────────────────────────────────────────────────────────
# Non-interactive mode
# When ONBOARD_NONINTERACTIVE=1 (set explicitly, or inferred from CI), every
# prompt answer is taken from the environment instead of the terminal, so the
# script can run head-less in CI (onboard.yml drives it this way). Unset ->
# unchanged interactive behavior, so laptop runs are identical to before.
# Value inputs (project name, tokens, Supabase creds) come from ONBOARD_* /
# secret env vars; y/N confirmations get a fixed auto-answer chosen per prompt.
# ─────────────────────────────────────────────────────────────────
NONINTERACTIVE="${ONBOARD_NONINTERACTIVE:-}"
if [ -z "$NONINTERACTIVE" ] && [ -n "${CI:-}" ]; then NONINTERACTIVE=1; fi
# ONBOARD_BACKFILL_FORCE=1: the refresh=all level. ONBOARD_BACKFILL_STALE
# overwrites managed files it can PROVE unedited and holds the rest; FORCE
# overwrites the held ones too — a hand-bumped claude-run.yml, a test.yml that
# predates onboarding — with the current template. The proof still runs (the
# log says which files were forced), and the authored files (CLAUDE.md,
# routine.md, style docs, briefs, TODO.md) are never candidates in either
# level. FORCE implies STALE; it is meaningless on its own.
if [ -n "${ONBOARD_BACKFILL_FORCE:-}" ]; then ONBOARD_BACKFILL_STALE=1; fi
# ni_read VAR "prompt" "ni_value" — interactive: read VAR from the terminal;
# non-interactive: VAR=ni_value (no terminal read).
ni_read() {
  local __niv="$1"; local __nip="$2"; local __nid="$3"
  if [ -n "$NONINTERACTIVE" ]; then printf -v "$__niv" '%s' "$__nid"; return 0; fi
  read -r -p "$__nip" "$__niv"
}
# ni_read_secret VAR "prompt" "ni_value" — same, but no echo on the interactive
# read (the caller prints its own hidden-input prompt just above) and no trailing
# newline; the existing 'echo' after the original read still supplies it.
ni_read_secret() {
  local __niv="$1"; local __nip="$2"; local __nid="$3"
  if [ -n "$NONINTERACTIVE" ]; then printf -v "$__niv" '%s' "$__nid"; return 0; fi
  [ -n "$__nip" ] && printf '%s' "$__nip"
  read -rs "$__niv"
}
# enable_pages_main_root "<label suffix>" — enable GitHub Pages serving from
# main/root (served-from-source, whose site IS main's root, and the SQL manifest
# shape, which commits src-manifest.json to main). A repo with no Pages site yet needs POST to CREATE
# it — PUT only UPDATES an existing site and 404s when there is none, which was
# the "FAILED Pages source config" cause on fresh onboards. POST creates the site
# WITH the source set; a 409 means it already exists (already enabled), so that's
# also success. Any other failure surfaces the real API error instead of being
# swallowed. Non-fatal (always returns 0) — a Pages hiccup shouldn't abort the
# onboard. Sets GH_PAGES_DONE on success.
enable_pages_main_root() {
  local __label="$1" __out __rc=0
  __out=$(gh api -X POST "/repos/$REPO_FOR_GH/pages" \
    -f "source[branch]=main" -f "source[path]=/" 2>&1) || __rc=$?
  if [ "$__rc" -eq 0 ] || printf '%s' "$__out" | grep -qiE "409|already exists"; then
    echo "  ${c_grn}set${c_rst}    Pages source: main branch, root${__label}"
    GH_PAGES_DONE=true
    return 0
  fi
  echo "  ${c_red}FAILED${c_rst} Pages source config (set manually: Settings -> Pages -> main / root)"
  echo "         ${c_dim}${__out}${c_rst}"
  return 0
}
# ensure_pages_branch — make sure the target has a gh-pages branch for Pages to
# serve. An existing branch is left alone (its workflow keeps it current). A
# missing one is created as a single commit holding the manifest outputs the
# target already has at its root, so a repo being moved off main/root keeps
# serving the same files with no gap; a fresh repo gets just .nojekyll and its
# first manifest run fills the rest. Built in a scratch repo and pushed to the
# target's own remote, so the target clone's index and work tree are untouched.
# Returns non-zero when the branch could not be created.
ensure_pages_branch() {
  local __remote __tmp __f __err="" __rc=0
  __remote="$(cd "$TARGET" && git remote get-url origin 2>/dev/null)" || return 1
  [ -n "$__remote" ] || return 1
  if git ls-remote --exit-code --heads "$__remote" gh-pages >/dev/null 2>&1; then
    return 0
  fi
  __tmp="$(mktemp -d)" || return 1
  for __f in src-manifest.json src-symbols.json src-tours.json src-book.json; do
    if [ -f "$TARGET/$__f" ]; then cp "$TARGET/$__f" "$__tmp/$__f"; fi
  done
  : > "$__tmp/.nojekyll"
  __err="$(
    cd "$__tmp" \
      && git init -q -b gh-pages \
      && git add -A \
      && git -c user.name="claude-onboard[bot]" \
             -c user.email="claude-onboard@users.noreply.github.com" \
             commit -q -m "Publish manifest outputs" \
      && git push -q "$__remote" gh-pages:gh-pages 2>&1 >/dev/null
  )" || __rc=$?
  rm -rf "$__tmp"
  if [ "$__rc" -ne 0 ] && [ -n "$__err" ]; then
    # The remote URL can carry a token — never echo it.
    printf '%s\n' "$__err" | sed -E 's#://[^@/ ]+@#://#g' | sed "s/^/         /"
  fi
  return "$__rc"
}
# rebuild_pages_site — start a Pages build from gh-pages by pushing it a commit
# that changes no file. Pointing Pages at a branch does not rebuild the site:
# it keeps serving its last build until the source branch is next pushed to. A
# repo moved off main/root would otherwise go on serving main, because
# ensure_pages_branch seeds gh-pages BEFORE the source moves and the target's
# manifest run then finds the branch already current and pushes nothing. The
# commit is a child of the branch's tip with the same tree, built in a scratch
# repo so the target clone is untouched. Returns non-zero when it could not push.
rebuild_pages_site() {
  local __remote __tmp __err="" __rc=0
  __remote="$(cd "$TARGET" && git remote get-url origin 2>/dev/null)" || return 1
  [ -n "$__remote" ] || return 1
  __tmp="$(mktemp -d)" || return 1
  __err="$(
    cd "$__tmp" \
      && git init -q \
      && git fetch -q --depth 1 "$__remote" gh-pages 2>&1 \
      && __new="$(git -c user.name="claude-onboard[bot]" \
                      -c user.email="claude-onboard@users.noreply.github.com" \
                      commit-tree 'FETCH_HEAD^{tree}' -p FETCH_HEAD \
                      -m "Rebuild Pages from gh-pages")" \
      && git push -q "$__remote" "${__new}:refs/heads/gh-pages" 2>&1 >/dev/null
  )" || __rc=$?
  rm -rf "$__tmp"
  if [ "$__rc" -ne 0 ] && [ -n "$__err" ]; then
    # The remote URL can carry a token — never echo it.
    printf '%s\n' "$__err" | sed -E 's#://[^@/ ]+@#://#g' | sed "s/^/         /"
  fi
  return "$__rc"
}
# enable_pages_gh_pages "<label suffix>" — serve Pages from gh-pages/root (the
# .NET manifest shapes). A Pages site is public even when the repo is private,
# so these shapes must not serve main: gh-pages holds only the generated
# manifest files. POST creates a site that does not exist yet; a 409 means one
# does — possibly still pointed at main/root by an earlier onboard — so PUT
# moves its source. The branch is created first, because Pages refuses a source
# branch that does not exist, and rebuild_pages_site runs last, because the
# site only changes when gh-pages is pushed to while it is the source.
# Non-fatal like enable_pages_main_root; sets GH_PAGES_DONE on success.
enable_pages_gh_pages() {
  local __label="$1" __out __rc=0
  if ! ensure_pages_branch; then
    echo "  ${c_red}FAILED${c_rst} creating the gh-pages branch — Pages source left as it was"
    echo "         ${c_dim}After the first manifest run creates gh-pages: Settings -> Pages -> gh-pages / root${c_rst}"
    return 0
  fi
  __out=$(gh api -X POST "/repos/$REPO_FOR_GH/pages" \
    -f "source[branch]=gh-pages" -f "source[path]=/" 2>&1) || __rc=$?
  if [ "$__rc" -ne 0 ] && printf '%s' "$__out" | grep -qiE "409|already exists"; then
    __rc=0
    __out=$(gh api -X PUT "/repos/$REPO_FOR_GH/pages" \
      -f "source[branch]=gh-pages" -f "source[path]=/" 2>&1) || __rc=$?
  fi
  if [ "$__rc" -eq 0 ]; then
    echo "  ${c_grn}set${c_rst}    Pages source: gh-pages branch, root${__label}"
    GH_PAGES_DONE=true
    if rebuild_pages_site; then
      echo "  ${c_grn}pushed${c_rst} gh-pages to start a Pages build from it"
    else
      echo "  ${c_red}FAILED${c_rst} starting a Pages build — the site keeps serving its previous build"
      echo "         ${c_dim}Push any commit to gh-pages, or re-save the source in Settings -> Pages.${c_rst}"
    fi
    return 0
  fi
  echo "  ${c_red}FAILED${c_rst} Pages source config (set manually: Settings -> Pages -> gh-pages / root)"
  echo "         ${c_dim}${__out}${c_rst}"
  return 0
}
# ─────────────────────────────────────────────────────────────────
# 1. Validate target
# ─────────────────────────────────────────────────────────────────
[ $# -eq 1 ] || die "usage: $0 <path-to-target-repo>"
TARGET="$1"
[ -d "$TARGET" ] || die "target is not a directory: $TARGET"
[ -d "$TARGET/.git" ] || die "target is not a git repo (no .git/): $TARGET"
TARGET="$(cd "$TARGET" && pwd)"  # normalize to absolute
echo "${c_bold}Onboarding target:${c_rst} $TARGET"
echo
# ─────────────────────────────────────────────────────────────────
# 1b. Already-onboarded detection
# .claude/routine.md is the distinctive signal — only routine-onboarded repos
# have it. TODO.md alone is too common (many repos have one independently).
# If detected, prompt cautiously: re-running is safe (skip-existing handles
# duplicates) but is usually accidental, and the noise wastes a minute.
# Re-running IS legitimate when picking up new template files added after
# first onboarding — so 'y' to continue is allowed.
# ─────────────────────────────────────────────────────────────────
if [ -f "$TARGET/.claude/routine.md" ]; then
  echo "${c_yel}Note:${c_rst} this repo looks already onboarded — found ${c_bold}.claude/routine.md${c_rst}."
  echo "  Re-running is safe (the script never overwrites existing files), but it's"
  echo "  usually accidental. Continue only if you want to pick up template files added"
  echo "  since the first onboarding."
  ni_read reonboard_confirm "  Continue anyway? [y/N] " "y"
  case "$reonboard_confirm" in
    [yY]|[yY][eE][sS]) echo "  -> continuing"; echo ;;
    *) echo "  Aborted. No changes made."; exit 0 ;;
  esac
  # Unpushed-commit guard. A half-finished earlier run can leave scaffold files
  # committed locally but never pushed (e.g. the push 403'd on cross-repo
  # Codespace auth). Those files then read as "already exists", so THIS run skips
  # them AND the commit step stages nothing new — they silently never reach
  # origin, and re-running keeps looping on the same no-op. Surface any unpushed
  # commits here so they get pushed instead of re-diagnosed turns later.
  if git -C "$TARGET" rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
    ob_ahead="$(git -C "$TARGET" rev-list --count '@{u}..HEAD' 2>/dev/null || echo 0)"
    if [ "${ob_ahead:-0}" -gt 0 ]; then
      ob_branch="$(git -C "$TARGET" symbolic-ref --short HEAD 2>/dev/null || echo main)"
      echo "  ${c_yel}heads-up:${c_rst} ${c_bold}${ob_ahead}${c_rst} local commit(s) on ${c_bold}${ob_branch}${c_rst} are NOT on origin yet:"
      git -C "$TARGET" log --oneline '@{u}..HEAD' 2>/dev/null | sed 's/^/        /'
      echo "  An earlier run probably committed scaffold files but failed to push. Since"
      echo "  they exist locally now, this run will SKIP them and commit nothing new — so"
      echo "  they never reach origin. Push them first:"
      echo "      ${c_dim}git -C \"$TARGET\" push origin ${ob_branch}${c_rst}"
      echo "      ${c_dim}(403? unset GITHUB_TOKEN && gh auth setup-git, then retry the push)${c_rst}"
      ni_read ob_push_first "  Stop here so you can push first? [Y/n] " "n"
      case "$ob_push_first" in
        [nN]|[nN][oO]) echo "  -> continuing anyway"; echo ;;
        *) echo "  Stopped. Push the commits above, then re-run if you still need files."; exit 0 ;;
      esac
    fi
  fi
fi
# ─────────────────────────────────────────────────────────────────
# 2. Detect project shape
# ─────────────────────────────────────────────────────────────────
# Find package.json — check root first, then one level down (common for
# nested project structures like the canonical toDoList_main/ case).
PKG=""
WORKING_DIR="."
if [ -f "$TARGET/package.json" ]; then
  PKG="$TARGET/package.json"
  WORKING_DIR="."
else
  # look one level deep for a package.json
  while IFS= read -r found; do
    PKG="$found"
    WORKING_DIR="$(dirname "${found#$TARGET/}")"
    break
  done < <(find "$TARGET" -maxdepth 2 -name package.json -not -path '*/node_modules/*' 2>/dev/null)
fi
# ── .NET / C# detection (runs before Node detection) ──
# A C# project has a .csproj or .sln, no package.json, and doesn't deploy to the
# web. If detected, it's one of two .NET shapes:
#   console — cross-platform (.NET console / class lib): dotnet test/build on
#             ubuntu, no manifest, no deploy.
#   desktop — WinForms/WPF (Windows Desktop SDK): same, but the test workflow
#             runs on windows-latest because these don't build on Linux.
# We short-circuit the Node detection below for both.
IS_DOTNET="false"
IS_DESKTOP="false"
IS_MAUI="false"
DOTNET_PROJ=""
# `.slnx` is the XML solution format and the DEFAULT for `dotnet new sln` on
# SDK 10, so a repo scaffolded today has one unless --format sln was passed.
# `-name '*.sln'` does not match it; without this a solution is invisible,
# WORKING_DIR falls back to whichever .csproj is found first (arbitrary between
# src/ and tests/), and the test workflow builds `.` instead of the solution.
if find "$TARGET" -maxdepth 2 \( -name '*.csproj' -o -name '*.sln' -o -name '*.slnx' \) -not -path '*/bin/*' -not -path '*/obj/*' 2>/dev/null | grep -q .; then
  IS_DOTNET="true"
  DOTNET_PROJ="$(find "$TARGET" -maxdepth 2 \( -name '*.csproj' -o -name '*.sln' -o -name '*.slnx' \) -not -path '*/bin/*' -not -path '*/obj/*' 2>/dev/null | head -1)"
  # Working dir = where the .sln lives, else where the first .csproj lives.
  sln="$(find "$TARGET" -maxdepth 2 \( -name '*.sln' -o -name '*.slnx' \) -not -path '*/bin/*' -not -path '*/obj/*' 2>/dev/null | head -1)"
  anchor="${sln:-$DOTNET_PROJ}"
  WORKING_DIR="$(dirname "${anchor#$TARGET/}")"
  [ "$WORKING_DIR" = "$TARGET" ] && WORKING_DIR="."
  # MAUI signal: <UseMaui>true</UseMaui> or a mobile TFM (-android/-ios/
  # -maccatalyst). Resolved FIRST in the shape block below, because a MAUI
  # multi-target usually also lists net*-windows, which would otherwise trip the
  # desktop signal and misroute it to the windows-latest workflow.
  if find "$TARGET" -maxdepth 3 -name '*.csproj' -not -path '*/bin/*' -not -path '*/obj/*' -print0 2>/dev/null \
       | xargs -0 grep -liE '<UseMaui>[[:space:]]*true|<TargetFrameworks?>[^<]*-android|<TargetFrameworks?>[^<]*-ios|<TargetFrameworks?>[^<]*-maccatalyst' 2>/dev/null \
       | grep -q .; then
    IS_MAUI="true"
  fi
  # Desktop signal: WinForms/WPF or a Windows-target TFM. These need the Windows
  # Desktop targeting packs (ship with the SDK only on Windows), so they route
  # to the desktop shape (windows-latest) instead of console (ubuntu). Scan the
  # .csproj files one level deeper than the anchor — the .sln often sits a folder
  # above the project that actually carries these properties.
  if find "$TARGET" -maxdepth 3 -name '*.csproj' -not -path '*/bin/*' -not -path '*/obj/*' -print0 2>/dev/null \
       | xargs -0 grep -liE '<UseWindowsForms>[[:space:]]*true|<UseWPF>[[:space:]]*true|<TargetFrameworks?>[^<]*-windows' 2>/dev/null \
       | grep -q .; then
    IS_DESKTOP="true"
  fi
fi
# ── iOS / Xcode detection ──
# A native iPhone app: an *.xcodeproj (a directory) within three levels, in a
# repo that is neither Node nor .NET. Both of those also carry an Xcode project
# when they target iOS (React Native's ios/, a MAUI head), and they keep their
# own shape, so they are excluded here rather than ordered around.
IS_IOS="false"
IOS_PROJ=""
if [ "$IS_DOTNET" != "true" ] && [ -z "$PKG" ]; then
  IOS_PROJ="$(find "$TARGET" -maxdepth 3 -name '*.xcodeproj' -not -path '*/.git/*' -not -path '*/Pods/*' -not -path '*/node_modules/*' 2>/dev/null | sort | head -1)"
  [ -n "$IOS_PROJ" ] && IS_IOS="true"
fi
# The values an ios repo reports, whether the shape was detected or picked by
# hand. Called again after the shape prompt, because an override to ios on a
# repo with no Xcode project yet has detected nothing.
ios_values() {
  TEST_CMD="bash ./scripts/xcode-test.sh"
  BUILD_CMD="bash ./scripts/xcode-test.sh build"
  MANIFEST_VARIANT="(none — ios project)"
  WORKING_DIR="."
  SRC_PREFIX=""
  IOS_TEST_DIR=""
  if [ -n "$IOS_PROJ" ]; then
    # Source lives beside the .xcodeproj: MyApp/MyApp.xcodeproj -> MyApp/.
    local projdir; projdir="$(dirname "${IOS_PROJ#$TARGET/}")"
    [ "$projdir" != "." ] && SRC_PREFIX="$projdir/"
    # The unit test folder, by Xcode's naming (MyAppTests, not MyAppUITests).
    local t; t="$(find "$(dirname "$IOS_PROJ")" -maxdepth 1 -type d -name '*Tests' -not -name '*UITests' 2>/dev/null | sort | head -1)"
    [ -n "$t" ] && IOS_TEST_DIR="${t#$TARGET/}/"
  fi
  return 0
}
IS_ESM="false"
TEST_CMD="(not detected — fill in manually)"
BUILD_CMD="(not detected — fill in manually)"
if [ "$IS_IOS" = "true" ]; then
  SHAPE="ios"
  SHAPE_REASON="Xcode project ($(basename "$IOS_PROJ")) — builds and tests on a macOS runner, uploads to TestFlight"
  WD_ABS="$TARGET"
  ios_values
elif [ "$IS_DOTNET" = "true" ]; then
  # .NET project — fixed dotnet commands. console builds cross-platform on
  # ubuntu; desktop (WinForms/WPF) needs windows-latest. Shapes differ only in
  # which test workflow is fetched.
  TEST_CMD="dotnet test"
  BUILD_CMD="dotnet build"
  if [ "$IS_MAUI" = "true" ]; then
    SHAPE="maui"
    SHAPE_REASON="C#/.NET MAUI mobile ($(basename "$DOTNET_PROJ")) — Android head builds on ubuntu"
  elif [ "$IS_DESKTOP" = "true" ]; then
    SHAPE="desktop"
    SHAPE_REASON="C#/.NET desktop GUI ($(basename "$DOTNET_PROJ")) — WinForms/WPF, builds on windows-latest"
  else
    SHAPE="console"
    SHAPE_REASON="C#/.NET project ($(basename "$DOTNET_PROJ")) — no web deploy"
  fi
  WD_ABS="$TARGET"; [ "$WORKING_DIR" != "." ] && WD_ABS="$TARGET/$WORKING_DIR"
  # .NET source layout: .cs files usually live alongside the .csproj, sometimes
  # under src/. Check src/ first, else use the working dir itself.
  if [ -d "$WD_ABS/src" ]; then
    SRC_PREFIX="$([ "$WORKING_DIR" = "." ] && echo "src/" || echo "$WORKING_DIR/src/")"
  else
    SRC_PREFIX="$([ "$WORKING_DIR" = "." ] && echo "" || echo "$WORKING_DIR/")"
  fi
  MANIFEST_VARIANT="(none — $SHAPE project)"
elif [ -n "$PKG" ] && [ -f "$PKG" ]; then
  # ESM detection: "type": "module" in package.json
  if grep -Eq '"type"[[:space:]]*:[[:space:]]*"module"' "$PKG"; then
    IS_ESM="true"
  fi
  # Test/build command detection from the scripts block (best-effort grep).
  for key in "test:run" "test:ci" "test"; do
    if grep -Eq "\"$key\"[[:space:]]*:" "$PKG"; then
      TEST_CMD="npm run $key"
      [ "$key" = "test" ] && TEST_CMD="npm test"
      break
    fi
  done
  for key in "build:prod" "build"; do
    if grep -Eq "\"$key\"[[:space:]]*:" "$PKG"; then
      BUILD_CMD="npm run $key"
      break
    fi
  done
else
  info "No package.json found — this may not be a Node project, or the layout is unusual."
  info "WORKING_DIR defaults to '.'; you'll fill in commands manually."
fi
if [ "$IS_DOTNET" != "true" ] && [ "$IS_IOS" != "true" ]; then
  # Source directory detection — look for a src/ relative to the working dir.
  SRC_PREFIX="(not detected — fill in manually, e.g. src/)"
  WD_ABS="$TARGET"
  [ "$WORKING_DIR" != "." ] && WD_ABS="$TARGET/$WORKING_DIR"
  for candidate in "src" "app/src" "lib" "source"; do
    if [ -d "$WD_ABS/$candidate" ]; then
      if [ "$WORKING_DIR" = "." ]; then
        SRC_PREFIX="$candidate/"
      else
        SRC_PREFIX="$WORKING_DIR/$candidate/"
      fi
      break
    fi
  done
  MANIFEST_VARIANT="gen-src-manifest.js"
  [ "$IS_ESM" = "true" ] && MANIFEST_VARIANT="gen-src-manifest.cjs"
  # ───────────────────────────────────────────────────────────────
  # 2c. Detect project SHAPE: build-pipeline vs served-from-source.
  #   build-pipeline    — has a build step that outputs to dist/ (or build/),
  #                       published to gh-pages. Gets deploy.yml + dist-mode
  #                       manifest.
  #   served-from-source — no build; files served straight from main's root
  #                       (or a src/ dir). Gets manifest.yml + root-mode manifest.
  # Signals (file-based — the authoritative Pages setting isn't in the repo, so
  # this is a heuristic the user confirms):
  #   build-pipeline: a real build script + a bundler config
  #                   (vite/webpack/rollup, or angular.json — the Angular CLI
  #                   wraps its bundler and exposes no vite/webpack config of
  #                   its own, so angular.json is the equivalent signal). A repo
  #                   with a build script but NO recognized config still lands
  #                   here via the HAS_BUILD-only fallback below, flagged
  #                   "verify" — that path catches Parcel, esbuild, Next, etc.
  #   served-from-source: no build script, OR html served at the repo root with
  #                       no bundler config.
  # ───────────────────────────────────────────────────────────────
  HAS_BUNDLER="false"
  if [ -n "$PKG" ]; then
    pkgdir="$(dirname "$PKG")"
    for cfg in vite.config.js vite.config.ts webpack.config.js webpack.config.cjs rollup.config.js rollup.config.mjs angular.json; do
      [ -f "$pkgdir/$cfg" ] && HAS_BUNDLER="true" && break
    done
  fi
  HAS_BUILD="false"
  [ "${BUILD_CMD#\(}" = "$BUILD_CMD" ] && HAS_BUILD="true"   # BUILD_CMD doesn't start with "(not detected"
  HAS_ROOT_HTML="false"
  [ -f "$TARGET/index.html" ] && HAS_ROOT_HTML="true"
  # SQL shape signal: .sql files present in a repo with no package.json (and not
  # .NET, handled above). A schema/migrations repo — no build, no test, but it
  # DOES publish a source manifest (Code + SQL lens), unlike repo-only.
  HAS_SQL="false"
  if find "$TARGET" -maxdepth 4 -name '*.sql' -not -path '*/node_modules/*' -not -path '*/.git/*' 2>/dev/null | grep -q .; then
    HAS_SQL="true"
  fi
  SHAPE="unknown"
  SHAPE_REASON=""
  if [ -z "$PKG" ] && [ "$HAS_SQL" = "true" ]; then
    # .sql files, no package.json → schema/migrations repo. Walk the repo root
    # (paths emitted repo-root-relative), publish the manifest in sql mode. No
    # build/test workflow — like repo-only, but with a manifest.
    SHAPE="sql"
    SHAPE_REASON="no package.json, no .NET — .sql files present (schema/migrations repo)"
    SRC_PREFIX=""
    TEST_CMD="none (sql — schema/migrations repo)"
    BUILD_CMD="none (sql — schema/migrations repo)"
    MANIFEST_VARIANT="gen-src-manifest.js"
  elif [ "$HAS_BUILD" = "true" ] && [ "$HAS_BUNDLER" = "true" ]; then
    SHAPE="build-pipeline"
    SHAPE_REASON="has a build script and a bundler config"
  elif [ "$HAS_BUILD" != "true" ] && { [ "$HAS_ROOT_HTML" = "true" ] || [ -d "$WD_ABS/src" ]; }; then
    SHAPE="served-from-source"
    SHAPE_REASON="no build script; files served directly (root index.html and/or src/)"
  elif [ "$HAS_BUILD" = "true" ]; then
    SHAPE="build-pipeline"
    SHAPE_REASON="has a build script (no bundler config detected — verify)"
  elif [ -z "$PKG" ] && [ "$HAS_ROOT_HTML" != "true" ] && [ ! -d "$WD_ABS/src" ]; then
    # Nothing buildable or servable and not .NET: SQL scripts, docs, notes,
    # study repos. The routine + TODO.md still work as a backlog/storage tracker,
    # but there's nothing to build, test, or deploy — so no test/deploy/manifest.
    SHAPE="repo-only"
    SHAPE_REASON="no package.json, no web entry point, no .NET — backlog/storage repo (no build/test/deploy)"
    TEST_CMD="none (repo-only)"
    BUILD_CMD="none (repo-only)"
    MANIFEST_VARIANT="(none — repo-only)"
  else
    SHAPE="served-from-source"
    SHAPE_REASON="no build step detected (assuming served-from-source — verify)"
  fi
fi
# ─────────────────────────────────────────────────────────────────
# 3. Show the plan
# ─────────────────────────────────────────────────────────────────
echo "${c_bold}Detected project shape:${c_rst}"
echo "  package.json:     ${PKG:-none found}"
echo "  working dir:      $WORKING_DIR"
if [ "$SHAPE" = "console" ] || [ "$SHAPE" = "desktop" ] || [ "$SHAPE" = "maui" ]; then
  echo "  language:         C# / .NET"
  echo "  manifest variant: gen-src-manifest.js (csharp mode — published to Pages)"
elif [ "$SHAPE" = "ios" ]; then
  ios_disp="none found yet"; [ -n "$IOS_PROJ" ] && ios_disp="${IOS_PROJ#$TARGET/}"
  echo "  language:         Swift (Xcode project: $ios_disp)"
  echo "  manifest variant: none (ios — no manifest publishing)"
elif [ "$SHAPE" = "sql" ]; then
  echo "  type:             SQL (schema/migrations repo — no build, test, or deploy)"
  echo "  manifest variant: gen-src-manifest.js (sql mode — published to Pages)"
elif [ "$SHAPE" = "repo-only" ]; then
  echo "  type:             backlog/storage repo (no build, test, or deploy)"
  echo "  manifest variant: none (repo-only — no manifest publishing)"
else
  echo "  module type:      $([ "$IS_ESM" = "true" ] && echo "ESM (\"type\":\"module\")" || echo "CommonJS")"
  echo "  manifest variant: $MANIFEST_VARIANT  (the other will be removed)"
fi
echo "  source dir:       $SRC_PREFIX"
echo "  test command:     $TEST_CMD"
echo "  build command:    $BUILD_CMD"
echo "  ${c_bold}deploy shape:     $SHAPE${c_rst}  ($SHAPE_REASON)"
echo
echo "  ${c_dim}build-pipeline   -> deploy.yml (build, manifest to dist/, publish to gh-pages)${c_rst}"
echo "  ${c_dim}served-from-source -> manifest.yml (regenerate + commit manifest to repo root)${c_rst}"
echo "  ${c_dim}console          -> dotnet test (ubuntu) + publish src-manifest.json to Pages${c_rst}"
echo "  ${c_dim}desktop          -> dotnet test (windows-latest, WinForms/WPF) + manifest to Pages${c_rst}"
echo "  ${c_dim}maui             -> dotnet MAUI Android build (ubuntu) + manifest to Pages${c_rst}"
echo "  ${c_dim}ios              -> Xcode build + test (macOS runner) + TestFlight upload, no manifest${c_rst}"
echo "  ${c_dim}sql              -> .sql schema/migrations: publish table-outline manifest to Pages${c_rst}"
echo "  ${c_dim}repo-only        -> backlog/storage repo: routine + TODO only, no test/deploy/manifest${c_rst}"
echo
if [ "$SHAPE" = "console" ] || [ "$SHAPE" = "desktop" ] || [ "$SHAPE" = "maui" ]; then
  ni_read shape_confirm "Detected a C#/.NET $SHAPE project. Correct? [Y/n, or 'build'/'served'/'console'/'desktop'/'maui'/'ios'/'sql'/'repo' to override] " "${ONBOARD_SHAPE:-y}"
else
  ni_read shape_confirm "Is the deploy shape correct? [Y/n, or type 'build'/'served'/'console'/'desktop'/'maui'/'ios'/'sql'/'repo' to override] " "${ONBOARD_SHAPE:-y}"
fi
case "$shape_confirm" in
  ""|[yY]|[yY][eE][sS]) ;;
  build*) SHAPE="build-pipeline"; echo "  -> overridden to build-pipeline" ;;
  served*) SHAPE="served-from-source"; echo "  -> overridden to served-from-source" ;;
  console*|[cC]) SHAPE="console"; echo "  -> overridden to console" ;;
  desktop*|[dD]) SHAPE="desktop"; echo "  -> overridden to desktop" ;;
  maui*|[mM]) SHAPE="maui"; echo "  -> overridden to maui" ;;
  ios*|[iI]) SHAPE="ios"; echo "  -> overridden to ios" ;;
  [sS][qQ][lL]*) SHAPE="sql"; echo "  -> overridden to sql" ;;
  repo*|none*|[rR]) SHAPE="repo-only"; echo "  -> overridden to repo-only" ;;
  [nN]|[nN][oO])
    echo "Which shape? Type 'build', 'served', 'console', 'desktop', 'maui', 'ios', 'sql', or 'repo':"
    ni_read shape_pick "" "${ONBOARD_SHAPE:-repo}"
    case "$shape_pick" in
      build*) SHAPE="build-pipeline" ;;
      served*) SHAPE="served-from-source" ;;
      console*|[cC]) SHAPE="console" ;;
      desktop*|[dD]) SHAPE="desktop" ;;
      maui*|[mM]) SHAPE="maui" ;;
      ios*|[iI]) SHAPE="ios" ;;
      [sS][qQ][lL]*) SHAPE="sql" ;;
      repo*|none*|[rR]) SHAPE="repo-only" ;;
      *) echo "Unrecognized. Aborting — re-run and pick build, served, console, desktop, maui, ios, sql, or repo."; exit 1 ;;
    esac
    echo "  -> set to $SHAPE"
    ;;
  *) echo "Unrecognized response. Aborting."; exit 1 ;;
esac
# ios picked by hand (or confirmed): report the ios command set even when no
# Xcode project was there to detect, so nothing below reads another shape's
# leftovers. Idempotent on a detected ios repo.
if [ "$SHAPE" = "ios" ]; then
  ios_values
  [ "$IS_IOS" != "true" ] && SHAPE_REASON="ios picked by hand — no Xcode project detected in this repo"
fi
echo
# ─────────────────────────────────────────────────────────────────
# 2b. Project purpose — personal vs assignment
# This drives CLAUDE.md customization. The template ships with an
# ASSIGNMENT CONTEXT block (sections for spec, constraints, submission
# details). For personal projects, that block gets stripped after the
# CLAUDE.md is written. For coursework, it stays for the user to fill in.
# Defaults to "personal" — the cautious choice, since stripping an unused
# block is reversible (user can paste it back) but cluttering every
# personal repo with unused coursework sections is friction.
# ─────────────────────────────────────────────────────────────────
echo "${c_bold}What's this project for?${c_rst}"
echo "  ${c_dim}Personal: a project you're building for yourself, work, or open source.${c_rst}"
echo "  ${c_dim}Assignment: coursework or a graded assignment with a spec, constraints, due date.${c_rst}"
ni_read purpose_pick "  [P]ersonal (default) / [A]ssignment: " "${ONBOARD_PURPOSE:-P}"
case "$purpose_pick" in
  ""|[pP]|[pP][eE][rR]*) PURPOSE="personal" ;;
  [aA]|[aA][sS][sS]*) PURPOSE="assignment" ;;
  *) PURPOSE="personal"; echo "  ${c_yel}note${c_rst}  unrecognized response, defaulting to personal" ;;
esac
echo "  -> $PURPOSE"
echo
# ─────────────────────────────────────────────────────────────────
# 2c. Optional gh CLI integration
# Detects the GitHub CLI and (if installed and authenticated) offers to
# auto-configure repo settings during onboarding: workflow permissions,
# Pages source, and optionally the CLAUDE_CODE_OAUTH_TOKEN secret. Each of
# these is otherwise a manual step in the post-onboarding checklist.
# Silent when gh is not installed (no nag). When installed-but-not-authed,
# surfaces a one-time hint about gh auth login.
# ─────────────────────────────────────────────────────────────────
USE_GH=false
GH_INSTALLED=false
if [ -z "$PREFLIGHT" ] && command -v gh >/dev/null 2>&1; then
  GH_INSTALLED=true
  if gh auth status >/dev/null 2>&1; then
    echo "${c_bold}gh CLI detected and authenticated${c_rst}"
    echo "  ${c_dim}Can auto-configure: workflow permissions, Pages source, and the OAuth token secret.${c_rst}"
    echo "  ${c_dim}Saying no falls back to manual instructions (current behavior).${c_rst}"
    ni_read gh_confirm "  Auto-configure these via gh CLI? [Y/n] " "y"
    case "$gh_confirm" in
      ""|[yY]|[yY][eE][sS]) USE_GH=true; echo "  -> will auto-configure after file creation" ;;
      *) USE_GH=false; echo "  -> skipping gh auto-config, will print manual steps as usual" ;;
    esac
    echo
  else
    echo "${c_yel}note${c_rst}  gh CLI is installed but not authenticated."
    echo "        Run ${c_bold}gh auth login${c_rst} once to enable auto-configuration of repo"
    echo "        settings on future onboardings. Falling back to manual instructions this run."
    echo
  fi
fi
# Assemble the active file list. Universal files for every shape; Node shapes
# also get the npm test workflow + manifest generators; then the shape-specific
# workflow. The .NET shapes (console/desktop) skip NODE_FILES entirely (no npm
# test, no manifest generators) and bring their own dotnet test workflow.
TEMPLATE_FILES=( "${UNIVERSAL_FILES[@]}" )
case "$SHAPE" in
  build-pipeline)
    TEMPLATE_FILES+=( "${NODE_FILES[@]}" "${BUILD_PIPELINE_FILES[@]}" )
    ;;
  served-from-source)
    TEMPLATE_FILES+=( "${NODE_FILES[@]}" "${SERVED_FROM_SOURCE_FILES[@]}" )
    ;;
  console)
    TEMPLATE_FILES+=( "${CONSOLE_FILES[@]}" "${DOTNET_MANIFEST_FILES[@]}" "${CAPTURE_FILES[@]}" )
    ;;
  desktop)
    TEMPLATE_FILES+=( "${DESKTOP_FILES[@]}" "${DOTNET_MANIFEST_FILES[@]}" )
    ;;
  maui)
    TEMPLATE_FILES+=( "${MAUI_FILES[@]}" "${DOTNET_MANIFEST_FILES[@]}" )
    ;;
  ios)
    TEMPLATE_FILES+=( "${IOS_FILES[@]}" )   # no manifest generator reads Swift
    ;;
  sql)
    TEMPLATE_FILES+=( "${SQL_MANIFEST_FILES[@]}" )   # manifest only — nothing to test
    ;;
  repo-only)
    : # universal files only — no test/deploy/manifest workflow
    ;;
esac
# Coursework repos also get a stub assignment.md at the repo root. It carries
# the assignment spec / rubric / constraints (read by the agent and the PWA's
# assignment card), keeping CLAUDE.md a pure conventions file. Purpose is
# orthogonal to shape, so it's appended after the shape case — every assignment
# shape gets it, personal repos get none. Flows through the normal fetch +
# skip-existing + commit machinery below; no {{placeholders}} to fill.
#
# The two STYLE DOCS land under .claude/ rather than the repo root, via the
# SRC>DEST rename (same mechanism as test-dotnet.yml): routine-base.md's
# <implementation> step 3 looks in .claude/ for style documentation, so one
# directory is the single place both the routine and this script agree on.
#   style.md            — naming, structure, and the shape of a class or module,
#                         plus the Style: naive / optimise modes.
#   commenting-style.md — how comments are written.
# Assignment-only on purpose: a personal repo's style is whatever its existing
# code already does, and step 3 skips these silently when they're absent, which
# is what keeps routine-base.md byte-identical across the whole fleet.
#
# docs/mockups/ is scaffolded for BOTH purposes. A coursework PA with a UI needs
# somewhere to put an approved design as much as a personal project does, and
# derive parks a visual requirement until one exists — so a repo with no folder
# and no README is a repo where that park has no obvious resolution.
#
# Unless the repo already keeps its designs somewhere. A PA that produced graded
# wireframes in an earlier task usually committed them under whatever path it
# named — docs/layouts/ is the common one — and adding a second empty folder
# beside it would leave one repo carrying two conventions, which is worse than
# carrying the non-standard one. derive.md searches for the design folder rather
# than assuming the path, so the existing one keeps working untouched.
DESIGN_DIR_FOUND=""
for _d in docs/mockups docs/layouts docs/wireframes docs/design; do
  if [ -d "$TARGET/$_d" ]; then DESIGN_DIR_FOUND="$_d"; break; fi
done
if [ -n "$DESIGN_DIR_FOUND" ]; then
  MOCKUPS_README=()
  echo "${c_yel}note${c_rst}   design folder already present at $DESIGN_DIR_FOUND — not scaffolding docs/mockups/"
else
  MOCKUPS_README=( "mockups-README.md>docs/mockups/README.md" )
fi
if [ "$PURPOSE" = "assignment" ]; then
  TEMPLATE_FILES+=(
    "assignment.md"
    "${MOCKUPS_README[@]+"${MOCKUPS_README[@]}"}"
    ".claude/derive.md"
    ".github/workflows/claude-derive.yml"
    "commenting-style.md>.claude/commenting-style.md"
    "style.md>.claude/style.md"
  )
else
  # A personal repo's brief is project.md — the same role assignment.md plays on
  # coursework, minus the rubric: the app's Coverage tab reads it and the derive
  # pass proposes backlog entries from it. Its `## Goals` section is the gate the
  # tab classifies on, exactly as `## Requirements` gates assignment.md.
  #
  # docs/mockups/ is scaffolded with a README rather than left to appear on first
  # use, because git cannot track an empty directory and the convention is only
  # useful if the path is the same across every repo. The README is the folder
  # marker AND the explanation — what belongs there (HTML/SVG, not screenshots,
  # since a run can read markup but not a PNG) and the rule that keeps it honest:
  # delete a mockup once its surface ships, because a stale one is worse than
  # none. project.md's Surfaces section references these files by path;
  # assignment.md's Mockups section does the same on a coursework repo.
  TEMPLATE_FILES+=(
    "project.md"
    "${MOCKUPS_README[@]+"${MOCKUPS_README[@]}"}"
    ".claude/project-derive.md"
    ".github/workflows/claude-derive.yml"
  )
fi
# The workflow-placeholder values, derived from EARLY primitives only (shape +
# detection), for the preflight stale compare and the backfill render — both
# run before the interview-laced VALUE block in section 4b can. Same duty as
# the pf_install mirror above the preflight JSON: if 4b's rules change, or a
# template workflow gains a {{TOKEN}}, change this too or the compare lies.
# DOTNET_VERSION uses the env/default here; an interview-picked custom version
# makes a rendered mismatch and the file is held back — conservative, correct.
wf_backfill_pairs() {
  local sp="${SRC_PREFIX:-}"
  printf 'WORKING_DIR=%s\n'       "${WORKING_DIR:-.}"
  printf 'MANIFEST_VARIANT=%s\n'  "${MANIFEST_VARIANT:-}"
  printf 'MANIFEST_SRC_ROOT=%s\n' "${sp%/}"
  printf 'DOTNET_VERSION=%s\n'    "${ONBOARD_DOTNET:-10.0.x}"
  # Mirrors MANIFEST_LANG_VAL in section 4b: without it the preflight rendered
  # claude-book.yml with {{MANIFEST_LANG}} unfilled and reported a freshly
  # created, correct file as "has local edits — hand merge".
  case "$SHAPE" in
    console|desktop|maui) printf 'MANIFEST_LANG=csharp\n' ;;
    sql)                  printf 'MANIFEST_LANG=sql\n' ;;
    *)                    printf 'MANIFEST_LANG=\n' ;;
  esac
  case "$SHAPE" in
    console|desktop|maui)
      printf 'INSTALL_COMMAND=dotnet restore\nTEST_COMMAND=dotnet test\nBUILD_COMMAND=dotnet build\n' ;;
    sql|repo-only)
      printf 'INSTALL_COMMAND=none\nTEST_COMMAND=none\nBUILD_COMMAND=none\n' ;;
    ios)
      printf 'INSTALL_COMMAND=none\nTEST_COMMAND=bash ./scripts/xcode-test.sh\nBUILD_COMMAND=bash ./scripts/xcode-test.sh build\n' ;;
    *)
      local t="${TEST_CMD:-npm test}";       [ "${t#\(}" != "$t" ] && t="npm test"
      local b="${BUILD_CMD:-npm run build}"; [ "${b#\(}" != "$b" ] && b="npm run build"
      printf 'INSTALL_COMMAND=npm install\nTEST_COMMAND=%s\nBUILD_COMMAND=%s\n' "$t" "$b" ;;
  esac
  return 0
}
mapfile -t WF_PAIRS < <(wf_backfill_pairs)
echo "${c_bold}Files to create${c_rst} (existing files will be SKIPPED, never overwritten):"
for f in "${TEMPLATE_FILES[@]}"; do
  # Entries may be "SRC>DEST" (fetch SRC from template, write as DEST in target).
  dest_rel="${f##*>}"   # everything after the last '>' (or the whole string if none)
  # skip the non-chosen manifest variant entirely
  if [ "$dest_rel" = "scripts/gen-src-manifest.js" ] && [ "$IS_ESM" = "true" ]; then continue; fi
  if [ "$dest_rel" = "scripts/gen-src-manifest.cjs" ] && [ "$IS_ESM" != "true" ]; then continue; fi
  dest_rel="$(dest_path_for "$dest_rel")"
  if [ -e "$TARGET/$dest_rel" ]; then
    echo "  ${c_yel}skip${c_rst}   $dest_rel  (already exists)"
    PF_SKIP+=("$dest_rel")
    # Preflight only: an existing routine file is not necessarily a CURRENT
    # one. Compare the four checked .claude/ files AND the managed workflow
    # YAMLs against the template's copy (see scripts/lib/routine-compare.sh
    # for the tiers). Anything else that already exists is left as a plain
    # skip, as before.
    if [ -n "$PREFLIGHT" ] && [ -n "$RC_LIB" ]; then
      case "$dest_rel" in
        .claude/book.md|.github/workflows/*.yml)
          # book.md carries the same {{WORKING_DIR}} / {{MANIFEST_*}}
          # placeholders the workflows do, so it is compared on the workflow
          # tier (rendered with WF_PAIRS), not the prose tier — which never
          # listed it, so refresh silently skipped it on every repo.
          wf_src="${f%%>*}"
          rc_tmp="$(mktemp)"; wf_rt="$(mktemp)"
          wf_canon="$(rc_canon_path_any "$SCRIPT_DIR" "$RAW_BASE" "$wf_src" "$rc_tmp")" || wf_canon=""
          if [ -n "$wf_canon" ]; then
            rc_render_pairs "$wf_canon" "$wf_rt" "${WF_PAIRS[@]}"
            case "$dest_rel" in
              .claude/book.md) wf_n="$(diff "$wf_rt" "$TARGET/$dest_rel" 2>/dev/null | grep -c '^[<>]' || true)" ;;
              *)               wf_n="$(rc_stripped_diff "$wf_rt" "$TARGET/$dest_rel")" ;;
            esac
            if [ "$wf_n" != "0" ]; then
              wf_le="$(pf_le "$(rc_local_edits_path "$wf_src" "$TARGET/$dest_rel" "$SCRIPT_DIR" "${WF_PAIRS[@]}")")"
              echo "         ${c_yel}stale${c_rst}  $dest_rel  (${wf_n} lines differ from the template; local edits: ${wf_le})"
              PF_STALE+=("$(pf_stale_obj "$dest_rel" "$wf_n" "$wf_src" "workflow" "" "$wf_le")")
            fi
          fi
          rm -f "$rc_tmp" "$wf_rt" ;;
        .claude/*.md)
          rc_name="${dest_rel#.claude/}"
          if rc_is_checked "$rc_name"; then
            rc_tmp="$(mktemp)"
            rc_canon="$(rc_canon_path "$SCRIPT_DIR/.claude" "$RAW_BASE" "$rc_name" "$rc_tmp")" || rc_canon=""
            if [ -n "$rc_canon" ]; then
              rc_res="$(rc_compare_file "$rc_name" "$rc_canon" "$TARGET/$dest_rel")"
              case "$rc_res" in
                stale:anchor)
                  echo "         ${c_yel}stale${c_rst}  $dest_rel  (anchor line missing — predates the current template)"
                  PF_STALE+=("$(pf_stale_obj "$dest_rel" "" "" "" "anchor line missing — predates the current template" "unknown")") ;;
                stale:*)
                  IFS=: read -r _ rc_n rc_src rc_test <<< "$rc_res"
                  # Same history walk the backfill uses, so the report says
                  # which stale files a refresh=stale run would actually touch.
                  rc_le="$(pf_le "$(rc_local_edits "$rc_name" "$TARGET/$dest_rel" "$SCRIPT_DIR" "$rc_src" "$rc_test")")"
                  echo "         ${c_yel}stale${c_rst}  $dest_rel  (${rc_n} lines differ from the template; local edits: ${rc_le})"
                  PF_STALE+=("$(pf_stale_obj "$dest_rel" "$rc_n" "$rc_src" "$rc_test" "" "$rc_le")") ;;
              esac
            fi
            rm -f "$rc_tmp"
          fi ;;
        */scripts/gen-src-manifest.*|scripts/gen-src-manifest.*|*/scripts/render-check.mjs|scripts/render-check.mjs|scripts/xcode-test.sh|scripts/testflight-upload.sh|.github/scripts/*.cjs)
          gm_src="${f%%>*}"
          rc_tmp="$(mktemp)"
          gm_canon="$(rc_canon_path_any "$SCRIPT_DIR" "$RAW_BASE" "$gm_src" "$rc_tmp")" || gm_canon=""
          if [ -n "$gm_canon" ]; then
            gm_n="$(rc_stripped_diff "$gm_canon" "$TARGET/$dest_rel")"
            if [ "$gm_n" != "0" ]; then
              gm_le="$(pf_le "$(rc_local_edits_path "$gm_src" "$TARGET/$dest_rel" "$SCRIPT_DIR")")"
              echo "         ${c_yel}stale${c_rst}  $dest_rel  (${gm_n} lines differ from the template; local edits: ${gm_le})"
              PF_STALE+=("$(pf_stale_obj "$dest_rel" "$gm_n" "$gm_src" "generator" "" "$gm_le")")
            fi
          fi
          rm -f "$rc_tmp" ;;
        .github/workflows/*.yml)
          # Compare at the SRC path (handles SRC>DEST renames: the canonical
          # for a repo's test.yml is the template's test-dotnet.yml or
          # whichever variant this shape installs), RENDERED with the repo's
          # placeholder values first — a current test.yml differs from the raw
          # template on every substituted line, and comparing raw would flag
          # it stale forever.
          wf_src="${f%%>*}"
          rc_tmp="$(mktemp)"; wf_rt="$(mktemp)"
          wf_canon="$(rc_canon_path_any "$SCRIPT_DIR" "$RAW_BASE" "$wf_src" "$rc_tmp")" || wf_canon=""
          if [ -n "$wf_canon" ]; then
            rc_render_pairs "$wf_canon" "$wf_rt" "${WF_PAIRS[@]}"
            # Inert-blind count (see rc_strip_inert): comments and blank
            # lines are for humans; the pipeline runs the rest. Without this
            # the template's origin repo read ~90 stale lines over 2 real
            # spelling differences.
            wf_n="$(rc_stripped_diff "$wf_rt" "$TARGET/$dest_rel")"
            if [ "$wf_n" != "0" ]; then
              wf_le="$(pf_le "$(rc_local_edits_path "$wf_src" "$TARGET/$dest_rel" "$SCRIPT_DIR" "${WF_PAIRS[@]}")")"
              echo "         ${c_yel}stale${c_rst}  $dest_rel  (${wf_n} lines differ from the template; local edits: ${wf_le})"
              PF_STALE+=("$(pf_stale_obj "$dest_rel" "$wf_n" "$wf_src" "workflow" "" "$wf_le")")
            fi
          fi
          rm -f "$rc_tmp" "$wf_rt" ;;
      esac
    fi
  else
    echo "  ${c_grn}create${c_rst} $dest_rel"
    PF_CREATE+=("$dest_rel")
  fi
done
echo
# ─────────────────────────────────────────────────────────────────
# Preflight exit. Everything the report needs is resolved by this point:
# shape, working dir, src prefix, derived commands, manifest variant, and the
# create/skip listing above. The interview (name/description/stack) comes
# later and is irrelevant to a preflight. Nothing has been written yet.
# ─────────────────────────────────────────────────────────────────
if [ -n "$PREFLIGHT" ]; then
  PF_WARN=()
  # The silent failures — things detection notices but never says out loud.
  if [ "$SHAPE" = "build-pipeline" ] || [ "$SHAPE" = "served-from-source" ]; then
    if [ ! -f "$WD_ABS/package-lock.json" ]; then
      PF_WARN+=("no package-lock.json in ${WORKING_DIR} — test.yml sets cache: npm with cache-dependency-path, so setup-node fails the job before any test runs")
    fi
    # Angular: check the three conditions rather than warning on the file's mere
    # existence. The old presence-based warning fired on every Angular repo
    # including correctly-configured ones, so it read identically on a working
    # repo and a broken one and taught nothing. Each condition now warns only
    # when it actually fails, and a correct Angular repo warns not at all.
    #
    # Grep rather than jq: jq is not guaranteed on a dev machine, and these are
    # narrow, high-signal patterns. A missed edge case costs a false clean on one
    # condition, which is the same cost the old warning had on all three.
    if [ -f "$WD_ABS/angular.json" ]; then
      # deploy.yml hardcodes publish_dir <wd>/dist and the manifest step writes
      # there too. Angular 17+ emits dist/<project>/browser unless outputPath is
      # flattened, so Pages publishes a directory holding only a subfolder.
      if ! grep -qE '"browser"[[:space:]]*:[[:space:]]*""' "$WD_ABS/angular.json" 2>/dev/null; then
        PF_WARN+=("angular.json outputPath is not flattened — set \"outputPath\": { \"base\": \"dist\", \"browser\": \"\" } in projects.<name>.architect.build.options, or deploy.yml publishes an empty dist/")
      fi
      if [ -n "$PKG" ]; then
        # Project Pages serve from /<repo>/ and Angular hardcodes /, so every
        # asset request goes to the domain root and 404s without --base-href.
        if ! grep -q -- '--base-href' "$PKG" 2>/dev/null; then
          PF_WARN+=("package.json build script has no --base-href — Pages serves this repo from /<repo>/ and Angular hardcodes /, so assets 404")
        fi
        # ng test watches by default and would hang CI until the job times out.
        # Angular 21 uses the Vitest-based @angular/build:unit-test builder, so
        # --no-watch is the flag; --browsers=ChromeHeadless is Karma-only and is
        # rejected by this builder.
        if ! grep -qE '"test:run"[[:space:]]*:' "$PKG" 2>/dev/null; then
          PF_WARN+=("no test:run script — add \"test:run\": \"ng test --no-watch\", or detection falls back to ng test which watches and hangs CI")
        fi
      fi
    fi
  fi
  # CLAUDE.md is read at the start of every run as the repo's architectural
  # reference. A copy still carrying the template's onboarding-checklist section
  # is a stub, not a reference — the "Key files" and conventions sections are
  # unfilled, so every run greps blindly. Detect the checklist HEADER, not
  # `- [ ]` lines: the entry-format example further down legitimately contains
  # one, and a filled CLAUDE.md that kept that example must not warn forever.
  # Leftover `{{…}}` is a separate, sharper failure: subst missed a placeholder.
  if [ -f "$TARGET/CLAUDE.md" ]; then
    if grep -q '^## Onboarding checklist' "$TARGET/CLAUDE.md" 2>/dev/null; then
      PF_WARN+=("CLAUDE.md still carries the onboarding checklist — Key files and conventions are unfilled, so every run reads a stub; fill them and delete that section")
    fi
    if grep -qE '\{\{[A-Z_]+\}\}' "$TARGET/CLAUDE.md" 2>/dev/null; then
      PF_WARN+=("CLAUDE.md has unfilled {{…}} placeholders — onboard.sh's subst missed them; fill by hand")
    fi
  fi
  # repo-only legitimately has no source tree — the shape IS "no code". Warning
  # about it there fires on every single repo-only preflight and means nothing.
  case "$SHAPE:$SRC_PREFIX" in
    repo-only:*) ;;
    *:"("*) PF_WARN+=("SRC_DIR not detected — the inject_targets srcPrefix will be wrong and the file picker will not resolve files") ;;
  esac
  case "$TEST_CMD" in
    "("*) PF_WARN+=("no test script found — TEST_COMMAND falls back to npm test, which fails if no test script exists") ;;
  esac
  case "$SHAPE_REASON" in
    *verify*) PF_WARN+=("shape inferred without a recognized bundler config — verify before proceeding") ;;
  esac
  if [ "$SHAPE" = "console" ]; then
    pf_exe=0
    while IFS= read -r p; do
      if grep -qi 'Microsoft.NET.Test.Sdk' "$p" 2>/dev/null; then continue; fi
      if grep -qiE '<OutputType>[[:space:]]*Exe' "$p" 2>/dev/null; then pf_exe=$((pf_exe+1)); fi
    done < <(find "$TARGET" -name '*.csproj' -not -path '*/bin/*' -not -path '*/obj/*' 2>/dev/null)
    if [ "$pf_exe" -ne 1 ]; then
      PF_WARN+=("found ${pf_exe} runnable non-test Exe project(s) — run-capture.yml auto-discovery needs exactly one or the Capture card returns nothing")
    fi
  fi
  if [ "$SHAPE" = "ios" ]; then
    if [ -z "$IOS_PROJ" ]; then
      PF_WARN+=("no Xcode project found — create the app in Xcode and commit its .xcodeproj, or test.yml and testflight.yml have nothing to build")
    elif ! find "$IOS_PROJ/xcshareddata/xcschemes" -name '*.xcscheme' 2>/dev/null | grep -q .; then
      PF_WARN+=("$(basename "$IOS_PROJ") has no shared scheme — in Xcode tick Shared under Product > Scheme > Manage Schemes and commit it, or CI cannot see the scheme")
    fi
    if [ -n "$IOS_PROJ" ] && [ -z "$IOS_TEST_DIR" ]; then
      PF_WARN+=("no unit test folder found beside the Xcode project — xcodebuild test fails on a scheme with no tests; add a test target, or set IOS_SKIP_TESTS=1 in scripts/ios-config.sh until there is one")
    fi
  fi
  # The per-shape VALUE block runs later in the script, so MANIFEST_VARIANT and
  # the install command still hold pre-override detection values at this point.
  # Mirror the final values here rather than reporting stale ones.
  case "$SHAPE" in
    console|desktop|maui) pf_install="dotnet restore"; pf_manifest="gen-src-manifest.js" ;;
    sql)                  pf_install="none";           pf_manifest="gen-src-manifest.js" ;;
    ios)                  pf_install="none";           pf_manifest="(none)" ;;
    repo-only)            pf_install="none";           pf_manifest="(none)" ;;
    *)                    pf_install="npm install";    pf_manifest="$MANIFEST_VARIANT" ;;
  esac
  # Repo slug straight from the clone, so this block is self-contained.
  # `|| true` is load-bearing: line 40 sets `set -euo pipefail`, so a repo with
  # no `origin` remote makes git exit 2, pipefail propagates it, and set -e
  # kills the script mid-report. CI always clones so origin exists there, but a
  # local preflight on a remote-less repo would abort with no output at all.
  pf_slug="$(git -C "$TARGET" remote get-url origin 2>/dev/null \
    | sed -e 's#^.*github\.com[:/]##' -e 's#\.git$##' || true)"
  PF_JSON="$(printf '{"repo":"%s","shape":"%s","shape_reason":"%s","purpose":"%s","working_dir":"%s","src_prefix":"%s","install_command":"%s","test_command":"%s","build_command":"%s","manifest_variant":"%s","is_esm":%s,"create":%s,"skip":%s,"warnings":%s,"stale":%s}' \
    "$(pf_esc "$pf_slug")" \
    "$(pf_esc "$SHAPE")" \
    "$(pf_esc "$SHAPE_REASON")" \
    "$(pf_esc "$PURPOSE")" \
    "$(pf_esc "$WORKING_DIR")" \
    "$(pf_esc "$SRC_PREFIX")" \
    "$(pf_esc "$pf_install")" \
    "$(pf_esc "$TEST_CMD")" \
    "$(pf_esc "$BUILD_CMD")" \
    "$(pf_esc "$pf_manifest")" \
    "$IS_ESM" \
    "$(pf_arr "${PF_CREATE[@]}")" \
    "$(pf_arr "${PF_SKIP[@]}")" \
    "$(pf_arr "${PF_WARN[@]}")" \
    "$(pf_objarr "${PF_STALE[@]+"${PF_STALE[@]}"}")")"
  echo
  echo "${c_bold}Preflight — no files written, no repo settings changed.${c_rst}"
  if [ "${#PF_WARN[@]}" -gt 0 ]; then
    echo
    for w in "${PF_WARN[@]}"; do echo "  ${c_yel}warn${c_rst}  $w"; done
  fi
  if [ "${#PF_STALE[@]}" -gt 0 ]; then
    echo
    echo "  ${c_yel}stale${c_rst} ${#PF_STALE[@]} routine file(s) exist but differ from the template — see the file list above."
    echo "        A deliberate local edit reads as stale too; check before overwriting."
  elif [ -z "$RC_LIB" ]; then
    echo
    echo "  ${c_yel}note${c_rst}  routine-compare.sh unavailable — stale check skipped."
  fi
  echo
  echo "<<<PREFLIGHT_JSON"
  echo "$PF_JSON"
  echo "PREFLIGHT_JSON>>>"
  if [ -n "$PREFLIGHT_OUT" ]; then
    printf '%s\n' "$PF_JSON" > "$PREFLIGHT_OUT"
  fi
  exit 0
fi
ni_read confirm "Proceed with creating the missing files above? [y/N] " "y"
case "$confirm" in
  [yY]|[yY][eE][sS]) WRITE_FILES=true ;;
  *) WRITE_FILES=false
     echo "  No new files will be written. Repo settings below (Pages, workflow"
     echo "  permissions) still apply — they're idempotent and safe to re-run." ;;
esac
echo
# ─────────────────────────────────────────────────────────────────
# 4. Fetch + write (skip-existing)
# ─────────────────────────────────────────────────────────────────
created=0; skipped=0; failed=0
if [ "$WRITE_FILES" = "true" ]; then
for f in "${TEMPLATE_FILES[@]}"; do
  # Entries may be "SRC>DEST": fetch SRC from the template, write as DEST.
  if [ "$f" != "${f%>*}" ]; then
    src_rel="${f%%>*}"   # before the first '>'
    dest_rel="${f##*>}"  # after the last '>'
  else
    src_rel="$f"; dest_rel="$f"
  fi
  # skip the non-chosen manifest variant
  if [ "$dest_rel" = "scripts/gen-src-manifest.js" ] && [ "$IS_ESM" = "true" ]; then continue; fi
  if [ "$dest_rel" = "scripts/gen-src-manifest.cjs" ] && [ "$IS_ESM" != "true" ]; then continue; fi
  dest_rel="$(dest_path_for "$dest_rel")"
  dest="$TARGET/$dest_rel"
  if [ -e "$dest" ]; then
    # ONBOARD_BACKFILL_STALE: the write half of preflight's stale listing.
    # The proof machinery lives in scripts/lib/routine-compare.sh ("Local-edit
    # detection and backfill"): a file is overwritten ONLY when its bytes
    # match SOME revision of its template source — provably an older template
    # copy, nothing lost. Everything else is held back and reported. Scope is
    # the checked .claude/ routine files, the managed workflow YAMLs, and the
    # manifest generators (verbatim template copies — a stale one silently
    # publishes a manifest without lens/types and the Structure tab's second
    # lens never lights up). CLAUDE.md and routine.md are never candidates:
    # customized per repo by design, no canonical form to refresh toward.
    bf_res=""
    # The canonical copy outlives the per-arm temp cleanup only when FORCE
    # may need to write it; freed on every exit from the case below.
    bf_force_src=""
    bf_keep() { if [ -n "${ONBOARD_BACKFILL_FORCE:-}" ] && [ -n "$1" ]; then bf_force_src="$(mktemp)"; cp "$1" "$bf_force_src"; fi; }
    if [ -n "${ONBOARD_BACKFILL_STALE:-}" ] && [ -n "$RC_LIB" ]; then
      case "$dest_rel" in
        .claude/book.md)
          # Same reason as the preflight: book.md is placeholder-filled, so it
          # backfills on the workflow tier with WF_PAIRS rendered.
          bf_tmp="$(mktemp)"
          bf_canon="$(rc_canon_path_any "$SCRIPT_DIR" "$RAW_BASE" "$src_rel" "$bf_tmp")" || bf_canon=""
          if [ -n "$bf_canon" ]; then
            bf_res="$(rc_backfill_path "$src_rel" "$bf_canon" "$dest" "$SCRIPT_DIR" "${WF_PAIRS[@]}")"
          fi
          bf_keep "$bf_canon"; rm -f "$bf_tmp" ;;
        .claude/*.md)
          bf_name="${dest_rel#.claude/}"
          if rc_is_checked "$bf_name"; then
            bf_tmp="$(mktemp)"
            bf_canon="$(rc_canon_path "$SCRIPT_DIR/.claude" "$RAW_BASE" "$bf_name" "$bf_tmp")" || bf_canon=""
            if [ -n "$bf_canon" ]; then
              bf_res="$(rc_backfill_file "$bf_name" "$bf_canon" "$dest" "$SCRIPT_DIR")"
            fi
            bf_keep "$bf_canon"; rm -f "$bf_tmp"
          fi ;;
        */scripts/gen-src-manifest.*|scripts/gen-src-manifest.*|*/scripts/render-check.mjs|scripts/render-check.mjs|scripts/xcode-test.sh|scripts/testflight-upload.sh|.github/scripts/*.cjs)
          # Verbatim, no placeholders; dest may be WORKING_DIR-prefixed (see
          # dest_path_for) while history is walked at the plain SRC path.
          bf_tmp="$(mktemp)"
          bf_canon="$(rc_canon_path_any "$SCRIPT_DIR" "$RAW_BASE" "$src_rel" "$bf_tmp")" || bf_canon=""
          if [ -n "$bf_canon" ]; then
            bf_res="$(rc_backfill_path "$src_rel" "$bf_canon" "$dest" "$SCRIPT_DIR")"
          fi
          bf_keep "$bf_canon"; rm -f "$bf_tmp" ;;
        .github/workflows/*.yml)
          bf_tmp="$(mktemp)"
          bf_canon="$(rc_canon_path_any "$SCRIPT_DIR" "$RAW_BASE" "$src_rel" "$bf_tmp")" || bf_canon=""
          if [ -n "$bf_canon" ]; then
            # WF_PAIRS renders the templated workflows (test.yml, deploy.yml,
            # …) the way 4b would; placeholder-free ones render as identity.
            bf_res="$(rc_backfill_path "$src_rel" "$bf_canon" "$dest" "$SCRIPT_DIR" "${WF_PAIRS[@]}")"
          fi
          bf_keep "$bf_canon"; rm -f "$bf_tmp" ;;
      esac
    fi
    # FORCE: a held file is overwritten with the RAW canonical (placeholders
    # and all), exactly as a freshly created file would be — section 4b's
    # substitution pass runs over every PLACEHOLDER_FILES path that exists,
    # created or not, so the render lands the same way. Verbatim files
    # (routine-base.md, the generators) have nothing to render.
    case "$bf_res" in
      skip:local:*|skip:unknown:*|skip:anchor)
        if [ -n "${ONBOARD_BACKFILL_FORCE:-}" ] && [ -n "$bf_force_src" ]; then
          bf_why="${bf_res#skip:}"; bf_why="${bf_why%%:*}"
          cp "$bf_force_src" "$dest"; rm -f "$bf_force_src"
          echo "  ${c_yel}forced${c_rst}  $dest_rel  (stale, ${bf_why} edits — overwritten with the current template)"
          files_refreshed+=("$dest_rel"); files_forced+=("$dest_rel")
          continue
        fi ;;
    esac
    rm -f "$bf_force_src"
    case "$bf_res" in
      refreshed:*)
        bf_n="${bf_res#refreshed:}"; bf_n="${bf_n%%:*}"
        echo "  ${c_grn}refreshed${c_rst} $dest_rel  (${bf_n} stale lines, provably unedited — now current)"
        files_refreshed+=("$dest_rel")
        continue ;;
      skip:local:*)
        echo "  ${c_yel}held${c_rst}    $dest_rel  (stale but carries local edits — left alone)"
        files_heldback+=("$dest_rel")
        skipped=$((skipped+1)); continue ;;
      skip:unknown:*)
        echo "  ${c_yel}held${c_rst}    $dest_rel  (stale; no template history to prove it unedited — left alone)"
        files_heldback+=("$dest_rel")
        skipped=$((skipped+1)); continue ;;
      skip:anchor)
        echo "  ${c_yel}held${c_rst}    $dest_rel  (anchor line missing — dirs can't be inferred; left alone)"
        files_heldback+=("$dest_rel")
        skipped=$((skipped+1)); continue ;;
    esac
    skipped=$((skipped+1))
    continue
  fi
  mkdir -p "$(dirname "$dest")"
  # Local first, the way rc_canon_path_any resolves a canonical copy: from the
  # template checkout when this script runs inside one, otherwise downloaded.
  # `cat >` rather than `cp` so the new file gets the same default mode a
  # download would give it. A failed write must not leave a partial file behind:
  # the next run would see it, skip it as already existing, and never repair it.
  got=false
  if [ -n "$TEMPLATE_CHECKOUT" ] && [ -f "$TEMPLATE_CHECKOUT/$src_rel" ]; then
    if cat "$TEMPLATE_CHECKOUT/$src_rel" > "$dest"; then got=true; fi
  elif curl -fsSL "${CURL_RETRY[@]}" "${RAW_BASE}/${src_rel}" -o "$dest"; then
    got=true
  fi
  if [ "$got" = "true" ]; then
    echo "  ${c_grn}created${c_rst} $dest_rel"
    created=$((created+1))
    files_created+=("$dest_rel")
  else
    rm -f "$dest"
    echo "  ${c_red}FAILED${c_rst}  $dest_rel  (could not fetch from template — check network / template repo)"
    failed=$((failed+1))
    files_failed+=("$dest_rel")
  fi
done
echo
echo "${c_bold}Summary:${c_rst} $created created, ${#files_refreshed[@]} refreshed (${#files_forced[@]} forced), $skipped skipped (existed; ${#files_heldback[@]} held back), $failed failed."
echo
fi   # end "$WRITE_FILES" guard around the fetch/write loop
# ─────────────────────────────────────────────────────────────────
# 4a. CLAUDE.md customization — resolve the ASSIGNMENT CONTEXT block per purpose.
# The template's CLAUDE.md ships with an ASSIGNMENT CONTEXT block (start marker
# through END marker). We never keep it as-is now: the assignment spec lives in
# its own assignment.md, so CLAUDE.md stays a conventions file. Per purpose:
#   personal   — strip the block entirely (clutter for a non-coursework repo).
#   assignment — replace the block with a one-line pointer at assignment.md,
#                where the spec / rubric / constraints actually live.
# The grep for the template marker is the gate — it only matches the freshly
# fetched template CLAUDE.md, so a user's pre-existing CLAUDE.md (skipped as
# already-existing, marker absent) is never touched. Idempotent on re-onboard:
# once transformed, the marker is gone and this is a no-op.
# ─────────────────────────────────────────────────────────────────
CLAUDE_MD_TARGET="$TARGET/CLAUDE.md"
if [ -f "$CLAUDE_MD_TARGET" ] && grep -q "ASSIGNMENT CONTEXT — fill in if this is coursework" "$CLAUDE_MD_TARGET"; then
  if [ "$PURPOSE" = "personal" ]; then
    # Delete the block (start marker through END marker, inclusive).
    # Temp-file pattern is portable across GNU and BSD sed.
    sed '/ASSIGNMENT CONTEXT — fill in if this is coursework/,/END ASSIGNMENT CONTEXT/d' \
        "$CLAUDE_MD_TARGET" > "$CLAUDE_MD_TARGET.tmp" \
        && mv "$CLAUDE_MD_TARGET.tmp" "$CLAUDE_MD_TARGET"
    # Cleanup: deletion may have left two consecutive '---' separators where
    # the block was bordered by them. Collapse to one.
    awk 'BEGIN{prev_sep=0}
         /^---$/ { if (prev_sep) next; prev_sep=1; print; next }
         /^$/ { print; next }
         { prev_sep=0; print }' \
        "$CLAUDE_MD_TARGET" > "$CLAUDE_MD_TARGET.tmp" \
        && mv "$CLAUDE_MD_TARGET.tmp" "$CLAUDE_MD_TARGET"
    echo "  ${c_dim}stripped ASSIGNMENT CONTEXT block from CLAUDE.md (personal project)${c_rst}"
    echo
  else
    # Assignment: replace the block (start marker through END marker, inclusive)
    # with a short pointer at assignment.md. The '---' separators bordering the
    # block stay, so the pointer reads as its own clean section. The style-doc
    # line names .claude/ because that's where onboard writes both docs and
    # where routine-base.md's step 3 looks for them.
    awk '
      /ASSIGNMENT CONTEXT — fill in if this is coursework/ {
        print "## Assignment context";
        print "";
        print "This repo is coursework. The assignment spec, rubric, and constraints live in `assignment.md` at the repo root — read it when working here. Keep this file (CLAUDE.md) for build and code conventions.";
        print "";
        print "Code you write for this assignment MUST follow the style docs in `.claude/` — `style.md` (naming, structure, class and module shape) and `commenting-style.md` (how comments are written). Read both before writing or editing any source file.";
        inblock = 1;
        next
      }
      /END ASSIGNMENT CONTEXT/ { inblock = 0; next }
      inblock { next }
      { print }
    ' "$CLAUDE_MD_TARGET" > "$CLAUDE_MD_TARGET.tmp" \
        && mv "$CLAUDE_MD_TARGET.tmp" "$CLAUDE_MD_TARGET"
    echo "  ${c_dim}pointed CLAUDE.md at assignment.md + .claude/ style docs (assignment project)${c_rst}"
    echo
  fi
fi
REPO_GUESS="$(cd "$TARGET" && git remote get-url origin 2>/dev/null | sed -E 's#.*[:/]([^/]+/[^/]+?)(\.git)?$#\1#' || echo "<owner>/<repo>")"
# ─────────────────────────────────────────────────────────────────
# 4b. Fill placeholders — substitute detected + prompted values into the
#     files that contain {{...}} markers. routine-base.md and the manifest
#     scripts have no placeholders and are left alone. The "Key files" section
#     of CLAUDE.md and the comment-guided sections of routine.md are freeform
#     and can't be auto-filled — you complete those by hand (reminded below).
# ─────────────────────────────────────────────────────────────────
echo "${c_bold}Fill placeholders${c_rst} — press Enter to accept the [detected default], or type a value."
echo
# Default project name = repo basename (from the remote guess, or dir name).
NAME_DEFAULT="$(basename "$REPO_GUESS")"
[ "$NAME_DEFAULT" = "<repo>" ] && NAME_DEFAULT="$(basename "$TARGET")"
ni_read IN_NAME "  Project name [${NAME_DEFAULT}]: " "${ONBOARD_NAME:-}"
PROJECT_NAME="${IN_NAME:-$NAME_DEFAULT}"
ni_read IN_DESC "  One-line description: " "${ONBOARD_DESC:-}"
PROJECT_DESCRIPTION="${IN_DESC:-(fill in a one-line description)}"
# The module-type default only means something for Node repos; every other
# shape used to fall through to "CommonJS", which a .NET or SQL run then read
# as the repo's stack.
case "$SHAPE" in
  maui)      STACK_DEFAULT="C# / .NET MAUI (Android head)" ;;
  ios)       STACK_DEFAULT="Swift, built with Xcode for iPhone" ;;
  desktop)   STACK_DEFAULT="C# / .NET desktop (WinForms/WPF)" ;;
  console)   STACK_DEFAULT="C# / .NET console" ;;
  sql)       STACK_DEFAULT="SQL" ;;
  repo-only) STACK_DEFAULT="none (no build)" ;;
  *)         STACK_DEFAULT="$([ "$IS_ESM" = "true" ] && echo "ESM (type: module)" || echo "CommonJS")" ;;
esac
ni_read IN_STACK "  Stack [${STACK_DEFAULT}]: " "${ONBOARD_STACK:-}"
STACK="${IN_STACK:-$STACK_DEFAULT}"
# Derived defaults for the remaining slots, falling back to readable hints when
# detection failed (so a non-filled placeholder reads as an obvious TODO, not a
# literal {{...}} that could slip into a committed workflow file).
SRC_DIR_VAL="$SRC_PREFIX"; [ "${SRC_DIR_VAL#\(}" != "$SRC_DIR_VAL" ] && SRC_DIR_VAL="src/"
TEST_DIR_VAL="tests/"
DOTNET_VERSION_VAL=""
MANIFEST_SRC_ROOT_VAL=""
# The generator's language mode for workflows that run it outside manifest.yml
# (claude-book.yml): empty = web (the generator's default), 'csharp' on the
# .NET shapes, 'sql' on sql. manifest-dotnet.yml / manifest-sql.yml hardcode
# theirs and are unaffected.
MANIFEST_LANG_VAL=""
case "$SHAPE" in
  console|desktop|maui) MANIFEST_LANG_VAL="csharp" ;;
  sql)                  MANIFEST_LANG_VAL="sql" ;;
esac
if [ "$SHAPE" = "console" ] || [ "$SHAPE" = "desktop" ] || [ "$SHAPE" = "maui" ]; then
  # .NET defaults (console + desktop + maui share the dotnet command set).
  TEST_CMD_VAL="dotnet test"
  BUILD_CMD_VAL="dotnet build"
  INSTALL_CMD_VAL="dotnet restore"
  BUILD_DIR_VAL="bin/"
  DEPLOY_TARGET_VAL="GitHub Pages (source manifest only — no app deploy)"
  # Scope the csharp manifest walk to this project's folder. Equals the repo's
  # srcPrefix sans trailing slash, so emitted paths start with that prefix —
  # which is what makes the worker resolve them for chat attachment.
  MANIFEST_SRC_ROOT_VAL="${SRC_PREFIX%/}"
  # .NET 8 and 9 both reach end of support on 2026-11-10; .NET 10 is the current
  # LTS (through Nov 2028) and is what the runner images and Codespaces ship, so
  # it is also what `dotnet new` produces. Defaulting to 8.0.x pinned coursework
  # to a runtime going unsupported mid-degree.
  ni_read IN_DOTNET "  .NET SDK version [10.0.x]: " "${ONBOARD_DOTNET:-}"
  DOTNET_VERSION_VAL="${IN_DOTNET:-10.0.x}"
elif [ "$SHAPE" = "sql" ]; then
  # SQL schema/migrations repo — no build pipeline, but it publishes a manifest
  # (sql mode). MANIFEST_SRC_ROOT scopes the .sql walk; blank for a repo whose
  # .sql sit at the root (the common case), which equals the "" srcPrefix in the
  # worker's ALLOWED_TARGETS so emitted paths resolve for chat attachment.
  TEST_CMD_VAL="none"
  BUILD_CMD_VAL="none"
  INSTALL_CMD_VAL="none"
  BUILD_DIR_VAL="n/a"
  DEPLOY_TARGET_VAL="GitHub Pages (source manifest only — no app deploy)"
  SRC_DIR_VAL=""
  MANIFEST_SRC_ROOT_VAL="${SRC_PREFIX%/}"
elif [ "$SHAPE" = "ios" ]; then
  # Native iPhone app. One script builds and tests (it needs a Mac with Xcode,
  # which is why claude-run.yml takes its runner from the CI_RUNNER variable),
  # and testflight.yml is the deploy. No manifest: the generator reads no Swift.
  TEST_CMD_VAL="bash ./scripts/xcode-test.sh"
  BUILD_CMD_VAL="bash ./scripts/xcode-test.sh build"
  INSTALL_CMD_VAL="none"
  BUILD_DIR_VAL="n/a"
  DEPLOY_TARGET_VAL="TestFlight (testflight.yml uploads a build after the Test workflow passes on main)"
  SRC_DIR_VAL="$SRC_PREFIX"
  [ -n "${IOS_TEST_DIR:-}" ] && TEST_DIR_VAL="$IOS_TEST_DIR"
elif [ "$SHAPE" = "repo-only" ]; then
  # Backlog/storage repo — no build pipeline. These read as "none" in the filled
  # CLAUDE.md/routine.md, which use the values descriptively (not as forced runs).
  TEST_CMD_VAL="none"
  BUILD_CMD_VAL="none"
  INSTALL_CMD_VAL="none"
  BUILD_DIR_VAL="n/a"
  DEPLOY_TARGET_VAL="none (backlog/storage repo)"
  SRC_DIR_VAL=""
else
  TEST_CMD_VAL="$TEST_CMD"; [ "${TEST_CMD_VAL#\(}" != "$TEST_CMD_VAL" ] && TEST_CMD_VAL="npm test"
  BUILD_CMD_VAL="$BUILD_CMD"; [ "${BUILD_CMD_VAL#\(}" != "$BUILD_CMD_VAL" ] && BUILD_CMD_VAL="npm run build"
  BUILD_DIR_VAL="dist/"
  INSTALL_CMD_VAL="npm install"
  DEPLOY_TARGET_VAL="GitHub Pages"
fi
# sed-escape a replacement string: backslash, the chosen delimiter (|), and &.
sed_escape() { printf '%s' "$1" | sed -e 's/[\\|&]/\\&/g'; }
# Apply one {{KEY}} -> value substitution across a file, in place.
subst() { # $1=file  $2=key  $3=value
  local esc; esc="$(sed_escape "$3")"
  sed -i.bak "s|{{$2}}|$esc|g" "$1" && rm -f "$1.bak"
}
# Files that carry placeholders (relative to target). Skip any that were skipped
# during creation (already existed — don't rewrite the user's own file) and any
# that don't exist.
# Preview — how the routine's <visual_verification> step serves the project
# so it can screenshot a change before opening the PR. Port 4173 everywhere.
#   build-pipeline with a Vite config → `vite preview`, which honours the
#     app's `base:` (a GitHub Pages project site is served under /<repo>/ and
#     its asset URLs are absolute to that base, so a plain static server at /
#     404s every asset). The URL carries that base too.
#   any other build-pipeline → python's static server on the build dir (the
#     runner always has python3; nothing to install).
#   served-from-source → the same server on the working dir.
#   .NET / sql / repo-only → none; the routine skips the step.
PREVIEW_URL_VAL="http://localhost:4173/"
case "$SHAPE" in
  build-pipeline)
    _vite_cfg=""
    for _c in vite.config.js vite.config.ts vite.config.mjs; do
      [ -f "$WD_ABS/$_c" ] && _vite_cfg="$WD_ABS/$_c" && break
    done
    if [ -n "$_vite_cfg" ]; then
      PREVIEW_CMD_VAL="npx vite preview --port 4173 --strictPort"
      _base="$(sed -nE "s/^[[:space:]]*base:[[:space:]]*['\"]([^'\"]*)['\"].*/\1/p" "$_vite_cfg" | head -1)"
      if [ -n "$_base" ] && [ "$_base" != "/" ]; then
        _base="/${_base#/}"; _base="${_base%/}/"
        PREVIEW_URL_VAL="http://localhost:4173${_base}"
      fi
    else
      PREVIEW_CMD_VAL="python3 -m http.server 4173 --directory ${BUILD_DIR_VAL%/}"
    fi ;;
  served-from-source)
    PREVIEW_CMD_VAL="python3 -m http.server 4173 --directory ." ;;
  *)
    PREVIEW_CMD_VAL="none"; PREVIEW_URL_VAL="none" ;;
esac
PLACEHOLDER_FILES=(
  "CLAUDE.md"
  ".claude/routine.md"
  ".claude/triage.md"
  ".claude/derive.md"
  ".claude/project-derive.md"
  ".claude/book.md"
  ".github/workflows/test.yml"
  ".github/workflows/claude-book.yml"
)
# Add the shape-specific workflow so its placeholders ({{WORKING_DIR}},
# {{BUILD_COMMAND}}, {{MANIFEST_VARIANT}}, {{DOTNET_VERSION}}, etc.) get filled.
case "$SHAPE" in
  build-pipeline)     PLACEHOLDER_FILES+=( ".github/workflows/deploy.yml" ) ;;
  served-from-source) PLACEHOLDER_FILES+=( ".github/workflows/manifest.yml" ) ;;
  console)            PLACEHOLDER_FILES+=( ".github/workflows/manifest.yml" ".github/workflows/run-capture.yml" ) ;;
  desktop)            PLACEHOLDER_FILES+=( ".github/workflows/manifest.yml" ) ;;
  maui)               PLACEHOLDER_FILES+=( ".github/workflows/manifest.yml" ) ;;
  sql)                PLACEHOLDER_FILES+=( ".github/workflows/manifest.yml" ) ;;
  ios)                : ;;  # testflight.yml and the scripts carry no placeholders
  repo-only)          : ;;  # repo-only has no shape-specific workflow
esac
for pf in "${PLACEHOLDER_FILES[@]}"; do
  fpath="$TARGET/$pf"
  [ -f "$fpath" ] || continue
  subst "$fpath" "PROJECT_NAME" "$PROJECT_NAME"
  subst "$fpath" "PROJECT_DESCRIPTION" "$PROJECT_DESCRIPTION"
  subst "$fpath" "STACK" "$STACK"
  subst "$fpath" "WORKING_DIR" "$WORKING_DIR"
  subst "$fpath" "SRC_DIR" "$SRC_DIR_VAL"
  subst "$fpath" "TEST_DIR" "$TEST_DIR_VAL"
  subst "$fpath" "BUILD_DIR" "$BUILD_DIR_VAL"
  subst "$fpath" "INSTALL_COMMAND" "$INSTALL_CMD_VAL"
  subst "$fpath" "TEST_COMMAND" "$TEST_CMD_VAL"
  subst "$fpath" "BUILD_COMMAND" "$BUILD_CMD_VAL"
  subst "$fpath" "DEPLOY_TARGET" "$DEPLOY_TARGET_VAL"
  subst "$fpath" "PREVIEW_COMMAND" "$PREVIEW_CMD_VAL"
  subst "$fpath" "PREVIEW_URL" "$PREVIEW_URL_VAL"
  subst "$fpath" "MANIFEST_VARIANT" "$MANIFEST_VARIANT"
  [ -n "$DOTNET_VERSION_VAL" ] && subst "$fpath" "DOTNET_VERSION" "$DOTNET_VERSION_VAL"
  subst "$fpath" "MANIFEST_SRC_ROOT" "$MANIFEST_SRC_ROOT_VAL"
  subst "$fpath" "MANIFEST_LANG" "$MANIFEST_LANG_VAL"
done
echo "  ${c_grn}filled${c_rst} placeholders in $(printf '%s, ' "${PLACEHOLDER_FILES[@]}" | sed 's/, $//')"
echo "  ${c_yel}note${c_rst}  the \"Key files\" section of CLAUDE.md and the freeform sections of"
echo "        routine.md are not auto-filled — complete those by hand."
echo
# ─────────────────────────────────────────────────────────────────
# 4c. gh CLI auto-configuration (if consented earlier)
# Runs only when USE_GH=true. Each sub-step is independent — a failure in
# one doesn't block the others, and each prints a clear status line. The
# *_DONE flags drive conditional suppression in the manual-steps output
# below, so the user sees the manual instructions ONLY for steps that
# weren't automated.
# ─────────────────────────────────────────────────────────────────
GH_WORKFLOW_DONE=false
GH_PAGES_DONE=false
GH_PAGES_DEFERRED=false   # build-pipeline: Pages enabling fails until gh-pages exists
GH_SECRET_DONE=false
GH_SUPABASE_DONE=false
GH_INJECTOR_DONE=false
GH_APPETIZE_DONE=false
GH_ASC_DONE=false
GH_RUNNER_DONE=false
# The macOS runner an ios repo builds on. One value, read here and nowhere
# else; the workflows take it from the CI_RUNNER repository variable.
IOS_RUNNER_VAL="${ONBOARD_IOS_RUNNER:-xcode-27}"
if [ "$USE_GH" = "true" ]; then
  REPO_FOR_GH="$(cd "$TARGET" && git remote get-url origin 2>/dev/null | sed -E 's#.*[:/]([^/]+/[^/]+?)(\.git)?$#\1#' || echo "")"
  if [ -z "$REPO_FOR_GH" ] || [ "$REPO_FOR_GH" = "<owner>/<repo>" ]; then
    echo "${c_yel}note${c_rst}  couldn't determine repo from git remote — skipping gh auto-config."
    echo "        Configure GitHub settings manually using the steps below."
    echo
  else
    echo "${c_bold}Configuring GitHub repo settings via gh CLI${c_rst} (${c_dim}$REPO_FOR_GH${c_rst})"
    # 1. Workflow permissions — universal, applies to all shapes.
    # Sets read-write permissions and enables can-approve-pull-request-reviews
    # (needed for claude-run.yml's auto-merge step).
    if gh api -X PUT "/repos/$REPO_FOR_GH/actions/permissions/workflow" \
         -F "default_workflow_permissions=write" \
         -F "can_approve_pull_request_reviews=true" >/dev/null 2>&1; then
      echo "  ${c_grn}set${c_rst}    workflow permissions: read-write + can-approve-PRs"
      GH_WORKFLOW_DONE=true
    else
      echo "  ${c_red}FAILED${c_rst} workflow permissions (set manually in Settings -> Actions -> General -> Workflow permissions)"
    fi
    # 2. Pages source — web shapes only. console/desktop skip entirely.
    case "$SHAPE" in
      build-pipeline)
        # Try-and-catch: if gh-pages branch doesn't exist yet (first onboarding,
        # pre-deploy), the API call fails. That's normal — surface a clear
        # message about re-running after first deploy creates the branch.
        if gh api -X PUT "/repos/$REPO_FOR_GH/pages" \
             -f "source[branch]=gh-pages" -f "source[path]=/" >/dev/null 2>&1; then
          echo "  ${c_grn}set${c_rst}    Pages source: gh-pages branch, root"
          GH_PAGES_DONE=true
        else
          echo "  ${c_yel}skip${c_rst}   Pages enabling (gh-pages branch doesn't exist yet — normal for first onboarding)"
          echo "         After your first deploy creates gh-pages, run:"
          echo "         ${c_dim}gh api -X PUT /repos/$REPO_FOR_GH/pages -f 'source[branch]=gh-pages' -f 'source[path]=/'${c_rst}"
          GH_PAGES_DEFERRED=true
        fi
        ;;
      served-from-source)
        enable_pages_main_root ""
        ;;
      console|desktop|maui)
        # .NET shapes publish the generated manifest files to gh-pages and
        # serve Pages from there, so the Structure and Understanding tabs can
        # fetch them while nothing else on main is served. A repo onboarded
        # before this is moved off main/root here.
        enable_pages_gh_pages " (serves the manifest files only)"
        ;;
      sql)
        # The SQL shape publishes src-manifest.json to Pages (served from main
        # root, like served-from-source) so the Structure tab can fetch it.
        enable_pages_main_root " (serves src-manifest.json)"
        ;;
      ios|repo-only)
        # No Pages for ios or repo-only — no manifest to serve.
        ;;
    esac
    # 3. OAuth secret — optional, prompted separately because it requires the
    # user to provide the token value. Uses read -s to suppress echo (the token
    # never appears on-screen or in shell history).
    ni_read secret_confirm "  Add CLAUDE_CODE_OAUTH_TOKEN secret now? [y/N] " "$([ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] && echo y || echo n)"
    case "$secret_confirm" in
      [yY]|[yY][eE][sS])
        echo -n "    Paste your OAuth token (input hidden, press Enter when done): "
        ni_read_secret oauth_token "" "${CLAUDE_CODE_OAUTH_TOKEN:-}"
        echo
        if [ -n "$oauth_token" ]; then
          if printf '%s' "$oauth_token" | gh secret set CLAUDE_CODE_OAUTH_TOKEN --repo "$REPO_FOR_GH" >/dev/null 2>&1; then
            echo "  ${c_grn}set${c_rst}    CLAUDE_CODE_OAUTH_TOKEN secret"
            GH_SECRET_DONE=true
          else
            echo "  ${c_red}FAILED${c_rst} couldn't set secret (add manually in Settings -> Secrets and variables -> Actions)"
          fi
          unset oauth_token
        else
          echo "  ${c_yel}skip${c_rst}   empty token, skipped"
        fi
        ;;
      *)
        echo "  ${c_dim}-> will need to add the secret manually (see step below)${c_rst}"
        ;;
    esac
    # 4. Supabase secrets — required by claude-triage.yml (reading flagged rows +
    # writing verdicts back). Same two values across ALL your repos (one Supabase
    # project), so this is a paste of the same URL + service_role key each time.
    # claude-run.yml doesn't use them, so they're new here. The service_role key
    # is sensitive (read -s hides it); SUPABASE_URL is the bare public project URL
    # and isn't. Use the LEGACY service_role JWT (the routine's curls send it on
    # the Authorization: Bearer header, which the new sb_secret_... keys reject).
    echo
    ni_read supa_confirm "  Add SUPABASE_URL + SUPABASE_SERVICE_ROLE_KEY secrets now? [y/N] " "$([ -n "${SUPABASE_URL:-}" ] && [ -n "${SUPABASE_SERVICE_ROLE_KEY:-}" ] && echo y || echo n)"
    case "$supa_confirm" in
      [yY]|[yY][eE][sS])
        ni_read supa_url "    SUPABASE_URL (https://<ref>.supabase.co, no /rest/v1): " "${SUPABASE_URL:-}"
        echo -n "    SUPABASE_SERVICE_ROLE_KEY (input hidden, press Enter when done): "
        ni_read_secret supa_key "" "${SUPABASE_SERVICE_ROLE_KEY:-}"
        echo
        if [ -n "$supa_url" ] && [ -n "$supa_key" ]; then
          supa_ok=true
          printf '%s' "$supa_url" | gh secret set SUPABASE_URL --repo "$REPO_FOR_GH" >/dev/null 2>&1 || supa_ok=false
          printf '%s' "$supa_key" | gh secret set SUPABASE_SERVICE_ROLE_KEY --repo "$REPO_FOR_GH" >/dev/null 2>&1 || supa_ok=false
          if [ "$supa_ok" = "true" ]; then
            echo "  ${c_grn}set${c_rst}    SUPABASE_URL + SUPABASE_SERVICE_ROLE_KEY secrets"
            GH_SUPABASE_DONE=true
          else
            echo "  ${c_red}FAILED${c_rst} couldn't set Supabase secrets (add manually in Settings -> Secrets and variables -> Actions)"
          fi
          unset supa_key
        else
          echo "  ${c_yel}skip${c_rst}   empty value, skipped"
        fi
        ;;
      *)
        echo "  ${c_dim}-> will need to add the Supabase secrets manually (see step below)${c_rst}"
        ;;
    esac
    # 5. Injector secrets — required by claude-run.yml's post-merge refactor
    # scan step. Same two values across ALL your repos (one Worker), so this is
    # a paste of the same URL + secret each time. Optional: the run step guards
    # on both being present and skips cleanly when they're absent, so a repo
    # opts in by having them. Only a repo whose registry src_prefix points at a
    # JS source tree can actually produce a scan — the Worker's analysis is
    # JS-shaped. TODO_INJECTOR_URL isn't a credential, but it shouldn't be
    # published from a public repo, so it's a secret rather than a literal in
    # the workflow.
    echo
    ni_read inj_confirm "  Add TODO_INJECTOR_URL + TODO_INJECTOR_SECRET secrets now? [y/N] " "$([ -n "${TODO_INJECTOR_URL:-}" ] && [ -n "${TODO_INJECTOR_SECRET:-}" ] && echo y || echo n)"
    case "$inj_confirm" in
      [yY]|[yY][eE][sS])
        ni_read inj_url "    TODO_INJECTOR_URL (https://<worker>.workers.dev): " "${TODO_INJECTOR_URL:-}"
        echo -n "    TODO_INJECTOR_SECRET (input hidden, press Enter when done): "
        ni_read_secret inj_secret "" "${TODO_INJECTOR_SECRET:-}"
        echo
        if [ -n "$inj_url" ] && [ -n "$inj_secret" ]; then
          inj_ok=true
          printf '%s' "$inj_url" | gh secret set TODO_INJECTOR_URL --repo "$REPO_FOR_GH" >/dev/null 2>&1 || inj_ok=false
          printf '%s' "$inj_secret" | gh secret set TODO_INJECTOR_SECRET --repo "$REPO_FOR_GH" >/dev/null 2>&1 || inj_ok=false
          if [ "$inj_ok" = "true" ]; then
            echo "  ${c_grn}set${c_rst}    TODO_INJECTOR_URL + TODO_INJECTOR_SECRET secrets"
            GH_INJECTOR_DONE=true
          else
            echo "  ${c_red}FAILED${c_rst} couldn't set injector secrets (add manually in Settings -> Secrets and variables -> Actions)"
          fi
          unset inj_secret
        else
          echo "  ${c_yel}skip${c_rst}   empty value, skipped"
        fi
        ;;
      *)
        echo "  ${c_dim}-> refactor scan will skip on this repo (see step below)${c_rst}"
        ;;
    esac
    # 6. Appetize token — maui only. test.yml's `appetize` job uploads each
    # merged Android build to Appetize for a live in-browser preview. One token
    # covers every repo on the account, so it's the same paste each time (or
    # carried from the template's secret on a CI run). Optional: the job skips
    # cleanly without it. Not offered to other shapes — nothing else reads it,
    # and a token a repo doesn't use is one more place it can leak from.
    if [ "$SHAPE" = "maui" ]; then
      echo
      ni_read appetize_confirm "  Add APPETIZE_API_TOKEN secret now? [y/N] " "$([ -n "${APPETIZE_API_TOKEN:-}" ] && echo y || echo n)"
      case "$appetize_confirm" in
        [yY]|[yY][eE][sS])
          echo -n "    APPETIZE_API_TOKEN (input hidden, press Enter when done): "
          ni_read_secret appetize_token "" "${APPETIZE_API_TOKEN:-}"
          echo
          if [ -n "$appetize_token" ]; then
            if printf '%s' "$appetize_token" | gh secret set APPETIZE_API_TOKEN --repo "$REPO_FOR_GH" >/dev/null 2>&1; then
              echo "  ${c_grn}set${c_rst}    APPETIZE_API_TOKEN secret"
              GH_APPETIZE_DONE=true
            else
              echo "  ${c_red}FAILED${c_rst} couldn't set APPETIZE_API_TOKEN (add manually in Settings -> Secrets and variables -> Actions)"
            fi
            unset appetize_token
          else
            echo "  ${c_yel}skip${c_rst}   empty token, skipped"
          fi
          ;;
        *)
          echo "  ${c_dim}-> live preview upload will skip on this repo (see step below)${c_rst}"
          ;;
      esac
    fi
    # 7. ios only: the runner variable and the App Store Connect key.
    if [ "$SHAPE" = "ios" ]; then
      echo
      # claude-run.yml, test.yml and testflight.yml all read CI_RUNNER. Without
      # it claude-run.yml falls back to ubuntu-latest, where xcodebuild does not
      # exist, so every run would fail at its test step.
      # gh's own message is kept and printed. A token without "Variables: read
      # and write" is the usual cause, but that is a guess from here, and a
      # wrong guess sends the reader to fix the wrong thing.
      if runner_err="$(gh variable set CI_RUNNER --repo "$REPO_FOR_GH" --body "$IOS_RUNNER_VAL" 2>&1 >/dev/null)"; then
        echo "  ${c_grn}set${c_rst}    CI_RUNNER variable: $IOS_RUNNER_VAL (the macOS runner the workflows use)"
        GH_RUNNER_DONE=true
      else
        echo "  ${c_red}FAILED${c_rst} couldn't set the CI_RUNNER variable (the token most likely lacks Variables: read and write; or add it manually — see the step below)"
        echo "         gh said: $(printf '%s' "$runner_err" | head -n 1)"
        # The run stays green, because everything else is done and the variable
        # may already be there (this token cannot read it either). An annotation
        # puts the one open step on the run's own page instead of deep in its log.
        if [ -n "${GITHUB_ACTIONS:-}" ]; then
          echo "::warning title=CI_RUNNER not set by onboarding::Could not set the repository variable CI_RUNNER on $REPO_FOR_GH. Unless it is already there, Claude runs build on ubuntu-latest and fail at their test step. Add Variables: read and write to ONBOARD_PAT, or add CI_RUNNER = $IOS_RUNNER_VAL by hand."
        fi
      fi
      # One App Store Connect API key signs and uploads every app on the
      # account, so it is the same three values each time (or carried from the
      # template's secrets on a CI run). Optional: testflight.yml passes without
      # uploading until all three are set. The .p8 is several lines, so an
      # interactive run takes a path to the file rather than a paste.
      asc_have=n
      if [ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ] && [ -n "${ASC_KEY_P8:-}" ]; then asc_have=y; fi
      ni_read asc_confirm "  Add the App Store Connect key secrets (TestFlight uploads) now? [y/N] " "$asc_have"
      case "$asc_confirm" in
        [yY]|[yY][eE][sS])
          ni_read asc_key_id "    ASC_KEY_ID (the key's id): " "${ASC_KEY_ID:-}"
          ni_read asc_issuer_id "    ASC_ISSUER_ID (the issuer id): " "${ASC_ISSUER_ID:-}"
          asc_p8="${ASC_KEY_P8:-}"
          if [ -z "$NONINTERACTIVE" ]; then
            ni_read asc_p8_path "    Path to the key's AuthKey_....p8 file: " ""
            asc_p8_path="${asc_p8_path/#\~/$HOME}"
            asc_p8=""
            if [ -n "$asc_p8_path" ] && [ -f "$asc_p8_path" ]; then asc_p8="$(cat "$asc_p8_path")"; fi
          fi
          if [ -n "$asc_key_id" ] && [ -n "$asc_issuer_id" ] && [ -n "$asc_p8" ]; then
            asc_ok=true
            printf '%s' "$asc_key_id" | gh secret set ASC_KEY_ID --repo "$REPO_FOR_GH" >/dev/null 2>&1 || asc_ok=false
            printf '%s' "$asc_issuer_id" | gh secret set ASC_ISSUER_ID --repo "$REPO_FOR_GH" >/dev/null 2>&1 || asc_ok=false
            printf '%s\n' "$asc_p8" | gh secret set ASC_KEY_P8 --repo "$REPO_FOR_GH" >/dev/null 2>&1 || asc_ok=false
            # The team id is not secret, but it rides the same way so a project
            # with no team picked in Xcode can still be signed. Optional.
            if [ -n "${ASC_TEAM_ID:-}" ]; then
              printf '%s' "$ASC_TEAM_ID" | gh secret set ASC_TEAM_ID --repo "$REPO_FOR_GH" >/dev/null 2>&1 || asc_ok=false
            fi
            if [ "$asc_ok" = "true" ]; then
              echo "  ${c_grn}set${c_rst}    ASC_KEY_ID + ASC_ISSUER_ID + ASC_KEY_P8 secrets"
              GH_ASC_DONE=true
            else
              echo "  ${c_red}FAILED${c_rst} couldn't set the App Store Connect secrets (add manually in Settings -> Secrets and variables -> Actions)"
            fi
          else
            echo "  ${c_yel}skip${c_rst}   a value was empty or the .p8 file was not found, skipped"
          fi
          unset asc_p8
          ;;
        *)
          echo "  ${c_dim}-> testflight.yml will pass without uploading on this repo (see step below)${c_rst}"
          ;;
      esac
    fi
    echo
  fi
fi
# ─────────────────────────────────────────────────────────────────
# 4d. Codespace auth auto-fix
# Fresh Codespaces have a pinned $GITHUB_TOKEN env var that's scoped to the
# repo the Codespace was launched from. When onboarding a DIFFERENT target
# repo (the common case for the routine-template Codespace), git push 403s
# because the scoped token doesn't have write access to the target. The fix
# is a small sequence (unset GITHUB_TOKEN -> gh auth login if needed ->
# gh auth setup-git to swap the credential helper), which used to be a
# diagnostic dance the user had to run by hand.
#
# Detection: $CODESPACES=true AND `git ls-remote --heads origin` against the
# target fails. Both signals must fire — non-Codespace environments skip the
# whole block, and Codespaces where push already works (target == launching
# repo, or auth has been previously swapped) also skip.
#
# Fix sequence is gated behind a Y/n prompt so the user can opt out and
# handle auth themselves if their setup is unusual. On Y, the script runs
# the sequence and re-verifies that push works before continuing to the
# commit-and-push step. On failure, prints a diagnostic and falls through
# to the commit-and-push step anyway (which will print the actual git error
# if push still fails — at that point the user has full context to recover).
# ─────────────────────────────────────────────────────────────────
AUTH_FIXED=false
if [ "${CODESPACES:-}" = "true" ]; then
  # Quick capability probe — does ls-remote work against the target's origin?
  # Wrap in `|| true` so set -e doesn't kill the script on the expected
  # failure case (broken auth).
  ls_remote_ok=true
  git -C "$TARGET" ls-remote --heads origin >/dev/null 2>&1 || ls_remote_ok=false
  if [ "$ls_remote_ok" = "false" ]; then
    echo "${c_yel}Codespace auth note:${c_rst} this Codespace's pinned GITHUB_TOKEN doesn't have"
    echo "  write access to the target repo. ${c_bold}git push will fail${c_rst} until git's credentials"
    echo "  are swapped to your full user credentials via gh."
    echo "  ${c_dim}Standard fix: unset GITHUB_TOKEN, gh auth login (if needed), gh auth setup-git.${c_rst}"
    ni_read auth_confirm "  Fix Codespace auth now? [Y/n] " "n"
    case "$auth_confirm" in
      ""|[yY]|[yY][eE][sS])
        echo "  ${c_dim}-> clearing GITHUB_TOKEN for this script's subprocess...${c_rst}"
        unset GITHUB_TOKEN
        # Check whether gh is already authenticated. If yes, we just need to
        # swap the credential helper. If no, launch the interactive login.
        if gh auth status >/dev/null 2>&1; then
          echo "  ${c_dim}-> gh is already authenticated as $(gh api user --jq .login 2>/dev/null || echo 'user'); skipping login${c_rst}"
        else
          echo "  ${c_dim}-> gh not authenticated — launching gh auth login (follow the prompts)${c_rst}"
          echo
          if ! gh auth login; then
            echo
            echo "  ${c_red}gh auth login failed.${c_rst} Falling through to commit/push step — if the push"
            echo "  fails, run gh auth login manually and re-run this script (already-onboarded detection"
            echo "  will let you skip past file creation)."
            echo
          fi
        fi
        # Swap git's credential helper to gh's full-user credentials. This is
        # the step that actually unblocks push — gh auth login alone doesn't
        # touch git's config.
        if gh auth setup-git 2>/dev/null; then
          echo "  ${c_grn}swapped${c_rst} git credential helper to gh (writes persist for this Codespace)"
          # Re-verify
          if git -C "$TARGET" ls-remote --heads origin >/dev/null 2>&1; then
            echo "  ${c_grn}verified${c_rst} target repo is now reachable for git push"
            AUTH_FIXED=true
          else
            echo "  ${c_yel}note${c_rst}    credential helper swapped but ls-remote still fails — push may still 403"
            echo "          (most common cause: gh-authed user doesn't have write access to $REPO_GUESS)"
          fi
        else
          echo "  ${c_red}FAILED${c_rst} gh auth setup-git couldn't update git config"
          echo "          Manual recovery:"
          echo "          ${c_dim}unset GITHUB_TOKEN${c_rst}"
          echo "          ${c_dim}git config --global --unset credential.helper${c_rst}"
          echo "          ${c_dim}gh auth setup-git${c_rst}"
        fi
        echo
        echo "  ${c_dim}Persistence note: GITHUB_TOKEN will reset on every new terminal in this${c_rst}"
        echo "  ${c_dim}Codespace. To make the unset stick across sessions, add it to ~/.bashrc:${c_rst}"
        echo "  ${c_dim}  echo 'unset GITHUB_TOKEN' >> ~/.bashrc${c_rst}"
        echo
        ;;
      *)
        echo "  ${c_dim}-> skipping auth fix. The commit-and-push step below will likely 403${c_rst}"
        echo "  ${c_dim}   on push — if it does, the manual sequence is in the README's Codespace section.${c_rst}"
        echo
        ;;
    esac
  fi
fi
# ─────────────────────────────────────────────────────────────────
# 4e. Auto-commit-and-push the scaffolded files
# Stages only the files this run created or refreshed (files_created +
# files_refreshed), so any
# other untracked files in the target repo are left untouched. Detects the
# target's current branch via symbolic-ref; falls back to "main" if HEAD is
# detached. Prompts before staging so the user can decline and review.
#
# On decline, prints the equivalent manual commands (with the actual file
# list and detected branch baked in) for copy-paste use later.
#
# On accept, runs the three commands and surfaces git's output verbatim so
# diagnostics aren't hidden. A failed push doesn't abort the script — the
# Remaining Manual Steps block still prints, and the user can re-attempt.
# ─────────────────────────────────────────────────────────────────
if [ $(( ${#files_created[@]} + ${#files_refreshed[@]} )) -gt 0 ]; then
  # Detect target branch
  TARGET_BRANCH="$(git -C "$TARGET" symbolic-ref --short HEAD 2>/dev/null || echo "main")"
  # One staging set: scaffolded and refreshed files ride the same commit.
  commit_files=( "${files_created[@]}" "${files_refreshed[@]}" )
  commit_msg="Scaffold Claude routine pipeline"
  if [ ${#files_refreshed[@]} -gt 0 ]; then
    commit_msg="Scaffold/refresh Claude routine pipeline (${#files_refreshed[@]} refreshed)"
    [ ${#files_forced[@]} -gt 0 ] && commit_msg="Refresh Claude routine pipeline to current template (${#files_refreshed[@]} refreshed, ${#files_forced[@]} forced)"
  fi
  # Compose the manual-recovery command block once, used in both branches.
  manual_cmds=$(printf '       cd %s\n' "$TARGET"
                printf '       git add %s\n' "${commit_files[*]}"
                printf '       git commit -m "%s"\n' "$commit_msg"
                printf '       git push origin %s\n' "$TARGET_BRANCH")
  echo "${c_bold}Commit + push${c_rst}"
  echo "  ${#commit_files[@]} files ready to commit. Will stage ONLY the files this run created or refreshed"
  echo "  (other untracked files in the target are left alone). Target branch: ${c_bold}$TARGET_BRANCH${c_rst}"
  ni_read commit_confirm "  Commit and push the scaffolded files to $TARGET_BRANCH now? [Y/n] " "y"
  case "$commit_confirm" in
    ""|[yY]|[yY][eE][sS])
      # Stage only files this run authored. Use -C so we don't have to cd.
      stage_failed=false
      for rel in "${commit_files[@]}"; do
        git -C "$TARGET" add -- "$rel" || stage_failed=true
      done
      if [ "$stage_failed" = "true" ]; then
        echo "  ${c_red}FAILED${c_rst} couldn't stage one or more files. Manual recovery:"
        echo "$manual_cmds"
      else
        # Commit. Allow empty message to fall through to git's default editor only
        # if the canned message would be a no-op (already-committed case).
        if git -C "$TARGET" diff --staged --quiet; then
          echo "  ${c_dim}nothing to commit (files already in a previous commit, or no changes staged)${c_rst}"
        else
          if git -C "$TARGET" commit -m "$commit_msg" >/dev/null; then
            echo "  ${c_grn}committed${c_rst} ${#commit_files[@]} files to $TARGET_BRANCH"
          else
            echo "  ${c_red}FAILED${c_rst} git commit failed. Manual recovery:"
            echo "$manual_cmds"
          fi
        fi
        # Push. Don't suppress output — diagnostics from a failed push are
        # what the user needs.
        echo "  ${c_dim}-> pushing to origin/$TARGET_BRANCH...${c_rst}"
        if git -C "$TARGET" push origin "$TARGET_BRANCH"; then
          echo "  ${c_grn}pushed${c_rst}    origin/$TARGET_BRANCH is now in sync"
          PUSH_OK=true
        else
          echo
          echo "  ${c_red}push failed${c_rst} (see git output above for the actual error)"
          echo "  Most common causes after this point:"
          echo "    - gh-authed user doesn't have write access to $REPO_GUESS"
          echo "    - branch protection rules require a PR"
          echo "    - the auth swap didn't fully land (try a fresh terminal: 'unset GITHUB_TOKEN && exec bash')"
          echo "  Manual retry:"
          echo "$manual_cmds"
        fi
      fi
      echo
      ;;
    *)
      echo "  ${c_dim}-> skipping commit + push. To do it manually:${c_rst}"
      echo "$manual_cmds"
      echo
      ;;
  esac
else
  # Nothing to commit: every scaffold file already existed and nothing was
  # refreshed, so the scaffold is at origin by construction (the target was
  # just cloned from there). PUSH_OK gates the registry step below on "the
  # scaffold reached origin" — which it has — so a re-onboard of a current
  # repo whose registry row was deleted (a plain target delete in the app)
  # still re-registers it instead of silently skipping the step.
  PUSH_OK=true
  if [ "$failed" -gt 0 ]; then
    echo "${c_dim}Nothing to commit — no file was created this run ($failed could not be fetched).${c_rst}"
  else
    echo "${c_dim}Nothing to commit — scaffold already at origin.${c_rst}"
  fi
  echo
fi
# ─────────────────────────────────────────────────────────────────
# 4d. Registry insert (non-interactive / CI only)
# Add this repo to the shared Supabase inject_targets table so the Worker's
# allowlist and the app's workspace list pick it up with no redeploy — the piece
# that makes onboard.yml a single action. Runs only when the scaffold actually
# reached origin (PUSH_OK) and the Supabase creds + user id are present, so a
# registry row never exists for a repo that failed to push. Interactive laptop
# runs skip this (the +Add target UI already registers repos, and a local run
# doesn't have the creds exported anyway). Check-then-insert so re-onboarding an
# already-registered repo is a no-op, not a duplicate row — no assumption about a
# unique constraint on inject_targets.repo.
# ─────────────────────────────────────────────────────────────────
if [ -n "$NONINTERACTIVE" ] && [ "${PUSH_OK:-false}" = "true" ] \
   && [ -n "${SUPABASE_URL:-}" ] && [ -n "${SUPABASE_SERVICE_ROLE_KEY:-}" ] \
   && [ -n "${ONBOARD_USER_ID:-}" ] && [ -n "${REPO_FOR_GH:-}" ]; then
  echo "${c_bold}Registry${c_rst}"
  reg_base="${SUPABASE_URL%/}"
  reg_nickname="${ONBOARD_NICKNAME:-${PROJECT_NAME:-$REPO_FOR_GH}}"
  reg_src_prefix="${SRC_PREFIX:-}"
  case "$reg_src_prefix" in "("*) reg_src_prefix="" ;; esac
  # ilike with no wildcard = exact match, case-insensitively. GitHub slugs are
  # case-insensitive and the app stores whatever was typed, so an `eq.` here
  # missed a lowercase row and inserted a second one; the registry now also
  # carries a unique index on (user_id, lower(repo)) that would reject that.
  reg_existing=$(curl -sS \
    "$reg_base/rest/v1/inject_targets?select=id&repo=ilike.$REPO_FOR_GH&user_id=eq.$ONBOARD_USER_ID" \
    -H "apikey: $SUPABASE_SERVICE_ROLE_KEY" \
    -H "Authorization: Bearer $SUPABASE_SERVICE_ROLE_KEY" 2>/dev/null || echo "")
  if printf '%s' "$reg_existing" | grep -q '"id"'; then
    echo "  ${c_dim}already registered${c_rst} $REPO_FOR_GH is already an inject target — leaving it as-is"
    # The row is NOT updated on re-onboard: overwriting purpose here would let a
    # re-run answered "personal" silently flip an assignment repo. Surface the
    # mismatch instead so it can be corrected deliberately.
    reg_purpose=$(curl -sS \
      "$reg_base/rest/v1/inject_targets?select=purpose&repo=ilike.$REPO_FOR_GH&user_id=eq.$ONBOARD_USER_ID" \
      -H "apikey: $SUPABASE_SERVICE_ROLE_KEY" \
      -H "Authorization: Bearer $SUPABASE_SERVICE_ROLE_KEY" 2>/dev/null \
      | sed -n 's/.*"purpose"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    if [ -n "$reg_purpose" ] && [ "$reg_purpose" != "$PURPOSE" ]; then
      echo "  ${c_yel}note${c_rst}   registry row says purpose '$reg_purpose' but this run said '$PURPOSE' — update the row if the run is right"
    fi
  else
    # purpose rides along so consumers that cannot ask the user — the row-level
    # drift check in the app, which has only the registry row to go on — know
    # whether to expect the five assignment-purpose files. Without it that check
    # assumes personal and undercounts every assignment repo by exactly five.
    reg_payload=$(printf '{"user_id":"%s","nickname":"%s","repo":"%s","file_path":"TODO.md","src_prefix":"%s","shape":"%s","purpose":"%s","enabled":true}' \
      "$ONBOARD_USER_ID" "$reg_nickname" "$REPO_FOR_GH" "$reg_src_prefix" "$SHAPE" "$PURPOSE")
    reg_status=$(curl -sS -o /dev/null -w '%{http_code}' \
      -X POST "$reg_base/rest/v1/inject_targets" \
      -H "apikey: $SUPABASE_SERVICE_ROLE_KEY" \
      -H "Authorization: Bearer $SUPABASE_SERVICE_ROLE_KEY" \
      -H "Content-Type: application/json" \
      -H "Prefer: return=minimal" \
      -d "$reg_payload" 2>/dev/null || echo "000")
    if [ "$reg_status" = "201" ] || [ "$reg_status" = "200" ] || [ "$reg_status" = "204" ]; then
      echo "  ${c_grn}registered${c_rst} $REPO_FOR_GH in inject_targets (shape: $SHAPE, purpose: $PURPOSE, enabled)"
    else
      echo "  ${c_red}FAILED${c_rst} registry insert returned HTTP $reg_status — add the target manually in the app"
    fi
  fi
  echo
fi
# ─────────────────────────────────────────────────────────────────
# 5. Remaining manual steps — with detected values pre-filled
# ─────────────────────────────────────────────────────────────────
cat <<EOF
${c_bold}Remaining manual steps:${c_rst}
  1. Complete the freeform sections the script can't auto-fill:
       - CLAUDE.md "Key files in this repo" — list the load-bearing files.
       - CLAUDE.md — delete the onboarding-checklist section once reviewed.
       - .claude/routine.md — fill the project-specific conventions / fragile
         areas / notes sections (or write "none" where nothing applies).
     If WORKING_DIR is ".", also remove the now-redundant working-directory:
     lines from the workflow files (they read "working-directory: .").
  2. Claude GitHub App — already covered by your all-repositories install, so
     no action is needed here. (Only if you later narrow the App's scope would
     you re-add this repo: https://github.com/apps/claude )
EOF
# Step 3: OAuth secret — conditionally show as done if gh auto-config set it.
if [ "$GH_SECRET_DONE" = "true" ]; then
  echo "  3. ${c_grn}[DONE via gh CLI ✓]${c_rst} CLAUDE_CODE_OAUTH_TOKEN secret already set."
  echo
else
  echo "  3. Add CLAUDE_CODE_OAUTH_TOKEN secret to this repo:"
  echo "       Settings -> Secrets and variables -> Actions -> New repository secret"
  echo
fi
# Step 3b: Supabase secrets — needed by claude-triage.yml. Conditionally shown
# as done if gh auto-config set them above.
if [ "${GH_SUPABASE_DONE:-false}" = "true" ]; then
  echo "  3b. ${c_grn}[DONE via gh CLI ✓]${c_rst} SUPABASE_URL + SUPABASE_SERVICE_ROLE_KEY secrets already set."
  echo
else
  echo "  3b. Add SUPABASE_URL + SUPABASE_SERVICE_ROLE_KEY secrets to this repo (needed for triage):"
  echo "       Settings -> Secrets and variables -> Actions -> New repository secret"
  echo "       SUPABASE_URL = https://<ref>.supabase.co (no /rest/v1); key = the 'secret' Legacy API key"
  echo
fi
# Step 3c: injector secrets — used by claude-run.yml's post-merge refactor scan
# step. Optional: the step skips cleanly without them, and only a repo with a JS
# source tree under its registry src_prefix can produce a scan at all.
if [ "${GH_INJECTOR_DONE:-false}" = "true" ]; then
  echo "  3c. ${c_grn}[DONE via gh CLI ✓]${c_rst} TODO_INJECTOR_URL + TODO_INJECTOR_SECRET secrets already set."
  echo
else
  if [ "$SHAPE" = "console" ]; then
    echo "  3c. ${c_yel}Needed for capture:${c_rst} add TODO_INJECTOR_URL + TODO_INJECTOR_SECRET secrets:"
    echo "       Settings -> Secrets and variables -> Actions -> New repository secret"
    echo "       run-capture.yml reports program output back through the Worker with these;"
    echo "       without them a captured run strands at 'running' and never settles."
  else
    echo "  3c. ${c_dim}Optional:${c_rst} add TODO_INJECTOR_URL + TODO_INJECTOR_SECRET to enable the refactor scan:"
    echo "       Settings -> Secrets and variables -> Actions -> New repository secret"
    echo "       Only useful for a JS source tree; the run step skips cleanly without them."
  fi
  echo
fi
# Step 3d: Appetize — maui only. The token turns on test.yml's live preview
# upload. The app's link is written to inject_targets.preview_url by that job,
# so the manual publicKey variable is only a fallback when Supabase is absent.
if [ "$SHAPE" = "maui" ]; then
  if [ "${GH_APPETIZE_DONE:-false}" = "true" ]; then
    echo "  3d. ${c_grn}[DONE via gh CLI ✓]${c_rst} APPETIZE_API_TOKEN secret already set."
  else
    echo "  3d. ${c_dim}Optional:${c_rst} add APPETIZE_API_TOKEN to enable the live preview upload:"
    echo "       Settings -> Secrets and variables -> Actions -> New repository secret"
  fi
  echo "       The first push to main creates the app and saves its link to this repo's"
  echo "       inject_targets row (needs the Supabase secrets above). Without them, copy"
  echo "       the publicKey from that run's summary into the repository VARIABLE"
  echo "       APPETIZE_PUBLIC_KEY (Settings -> Secrets and variables -> Actions -> Variables)."
  echo
fi
# Step 3e-3g: ios only — the runner variable, the App Store Connect key, and
# the part only Apple's side can do.
if [ "$SHAPE" = "ios" ]; then
  if [ "${GH_RUNNER_DONE:-false}" = "true" ]; then
    echo "  3e. ${c_grn}[DONE via gh CLI ✓]${c_rst} CI_RUNNER variable set to $IOS_RUNNER_VAL."
  else
    echo "  3e. ${c_yel}Needed, unless it is already there:${c_rst} the repository VARIABLE CI_RUNNER = $IOS_RUNNER_VAL"
    echo "       (this run could not set it, and so could not check it either)"
    echo "       Settings -> Secrets and variables -> Actions -> Variables"
    echo "       claude-run.yml builds on ubuntu-latest without it, where Xcode does not exist."
  fi
  echo "       This repo must be allowed to use that runner, the same way the repos already on it are."
  if [ "${GH_ASC_DONE:-false}" = "true" ]; then
    echo "  3f. ${c_grn}[DONE via gh CLI ✓]${c_rst} ASC_KEY_ID + ASC_ISSUER_ID + ASC_KEY_P8 secrets already set."
  else
    echo "  3f. ${c_dim}For TestFlight:${c_rst} add the secrets ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_P8"
    echo "       (an App Store Connect API key; the same key works for every app on the account)."
    echo "       testflight.yml passes without uploading until all three are set."
  fi
  echo "  3g. In App Store Connect, create the app record for this app's bundle id before the"
  echo "       first upload, then add testers in its TestFlight tab. Try the signing first with"
  echo "       Actions -> TestFlight -> Run workflow -> skip_upload."
  echo
fi
# Step 4: inject registry — the repo must be a row in Supabase inject_targets for
# the Worker allowlist + the app workspace to reach it. Non-interactive (CI) runs
# insert it automatically (result shown in the Registry line above); interactive
# laptop runs don't, so point at the app's + Add target. (The old "edit
# ALLOWED_TARGETS + npm run deploy" step is gone — the allowlist lives in Supabase
# now, not a hardcoded array in the Worker.)
if [ -n "$NONINTERACTIVE" ]; then
  echo "  4. Inject registry — handled automatically in this run; see the Registry line above for the result."
  echo
else
  echo "  4. Register this repo so the Worker + app can reach it — in the app:"
  echo "       Inject settings -> + Add target   (repo: $REPO_GUESS, file: TODO.md)"
  echo
fi
cat <<EOF
  5. Verify the manifest publishes after first deploy, then inject a test entry
     and confirm claude-run.yml picks it up.
EOF
# Step 6: style docs — assignment repos only. The scaffolded style.md describes
# the owner's conventions generically; a repo in a language it doesn't cover
# wants a section adding, and routine-base.md's step 3 reads whatever is there.
if [ "$PURPOSE" != "assignment" ]; then
  cat <<EOF
  6. Fill in project.md — at minimum the \`## Goals\` section, which is what the
     Coverage tab classifies on and what the derive pass reads. Surfaces and
     Look and feel matter most on a UI-first project; commit approved mockups to
     docs/mockups/ as HTML or SVG so a run can read them.
EOF
fi
if [ "$PURPOSE" = "assignment" ]; then
  cat <<EOF
  6. Review the scaffolded style docs in .claude/ — style.md (naming, structure,
     class and module shape) and commenting-style.md. Runs read BOTH before
     writing code, and the docs win where they disagree with thin existing code.
     If this assignment is in a language style.md doesn't cover, add a section
     for it; otherwise nothing to do.
EOF
fi
cat <<EOF
${c_bold}Values that were filled in:${c_rst}
  project name:  $PROJECT_NAME
  description:   $PROJECT_DESCRIPTION
  stack:         $STACK
  working dir:   $WORKING_DIR
  source dir:    $SRC_DIR_VAL
  test command:  $TEST_CMD_VAL
  build command: $BUILD_CMD_VAL
  (review these in the files; re-run with a fresh checkout if any are wrong)
EOF
if [ "$skipped" -gt 0 ]; then
  echo "${c_yel}Note:${c_rst} $skipped file(s) already existed and were skipped — placeholders in"
  echo "      those were NOT touched (the script never edits files it didn't create)."
  echo "      If your repo already has a CLAUDE.md or workflow, merge the template's"
  echo "      content and fill its placeholders by hand."
  echo
fi
# A file this run planned to create and could not get is a failed run, not a
# finished one. Everything that was created is already committed above, so a
# re-run only has the missing files left to do; exiting non-zero here is what
# turns the Actions run red and names the reason.
if [ "$failed" -gt 0 ]; then
  echo "${c_red}FAILED${c_rst} $failed file(s) could not be fetched from the template and were NOT created:"
  for rel in "${files_failed[@]}"; do
    echo "    $rel"
  done
  echo "  Run it again — nothing that already exists is overwritten, so a re-run only fills these in."
  exit 1
fi
echo "${c_grn}Done.${c_rst}"
