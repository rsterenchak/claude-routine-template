#!/usr/bin/env bash
# create-repo.sh — make a new repo from one of the template-* repos, so that
# onboarding can start from nothing. The step before onboard.sh, not a part of
# it: onboard.sh scaffolds a repo that exists, this makes the repo exist.
#
# Run by onboard.yml when its `create_from` input is set. On a laptop:
#
#   TARGET_REPO=owner/NewRepo CREATE_FROM=owner/template-ios APP_NAME=TrailNotes \
#     GH_TOKEN=<pat> ./create-repo.sh
#
# What it does, in order:
#   1. Refuses unless the target does NOT exist, the source is a template-*
#      repo of the same owner, and GitHub has it marked as a template.
#   2. Generates the repo (POST /repos/{template}/generate) and waits for the
#      first commit, which GitHub writes asynchronously.
#   3. With APP_NAME set, replaces the template's placeholder name everywhere
#      it appears — file contents, file names, folder names — writes a README
#      for the new app, and pushes that as one commit.
#
# It never touches a repo that already exists: the existence check is the
# first network call, and every later step works on the repo it just made.
#
# Env:
#   TARGET_REPO        owner/name of the repo to create. Required.
#   CREATE_FROM        owner/template-<x> to generate it from. Required.
#   GH_TOKEN           token for gh and for the clone. Needs Administration
#                      read/write on all repositories (creating a repo) and
#                      Contents read/write (the rename commit). Required.
#   APP_NAME           the app's name, a Swift/C# identifier. Optional: with it
#                      empty the repo is generated and left as the template has it.
#   CREATE_VISIBILITY  public (default) or private.
#   CREATE_PLACEHOLDER the name the template uses for itself. Default AppTemplate.
#
# Offline check of the rename alone, no network and no token:
#   ./create-repo.sh --rename-only <dir> <AppName>

set -euo pipefail

PLACEHOLDER="${CREATE_PLACEHOLDER:-AppTemplate}"

fail() { echo "create-repo: $*" >&2; exit 1; }

# A name that is safe both as a Swift module and inside a sed replacement:
# letters, digits and underscores, starting with a letter.
valid_app_name() {
  [[ "$1" =~ ^[A-Za-z][A-Za-z0-9_]*$ ]]
}

# rename_placeholder <dir> <name> — replace PLACEHOLDER with <name> in every
# text file's contents and in every file and folder name under <dir>. .git is
# left alone. Paths are renamed deepest first, so a folder is renamed only
# after everything inside it has been.
rename_placeholder() {
  local dir="$1" name="$2" f base
  valid_app_name "$name" || fail "'$name' is not a valid app name (letters, digits, underscores; starting with a letter)"
  [ "$name" != "$PLACEHOLDER" ] || fail "the app name is the template's own placeholder ($PLACEHOLDER)"

  # -I skips binary files (the app icon); -Z/-0 keeps odd file names whole.
  if grep -rlIZ --exclude-dir=.git -- "$PLACEHOLDER" "$dir" >/dev/null 2>&1; then
    grep -rlIZ --exclude-dir=.git -- "$PLACEHOLDER" "$dir" \
      | xargs -0 sed -i "s/${PLACEHOLDER}/${name}/g"
  fi

  # A bundle id takes letters, digits, hyphens and periods, never an underscore.
  # The replace above wrote the app name into it unchanged, so an app called
  # My_App got com.owner.My_App, which signing and App Store Connect reject.
  # Turn each underscore inside a bundle id value into a hyphen, as Xcode does
  # when it derives one from a product name. Both project formats are covered:
  # "PRODUCT_BUNDLE_IDENTIFIER": "a.b_c" and PRODUCT_BUNDLE_IDENTIFIER = a.b_c;
  if grep -rlIZ --exclude-dir=.git -- "PRODUCT_BUNDLE_IDENTIFIER" "$dir" >/dev/null 2>&1; then
    grep -rlIZ --exclude-dir=.git -- "PRODUCT_BUNDLE_IDENTIFIER" "$dir" \
      | xargs -0 sed -i -E '/PRODUCT_BUNDLE_IDENTIFIER/{
:a
s/(PRODUCT_BUNDLE_IDENTIFIER"?[ :=]+"?[^"_;]*)_/\1-/
ta
}'
  fi

  while IFS= read -r -d '' f; do
    base="$(basename "$f")"
    mv "$f" "$(dirname "$f")/${base//$PLACEHOLDER/$name}"
  done < <(find "$dir" -depth -name "*${PLACEHOLDER}*" -not -path '*/.git/*' -print0)

  # Nothing may be left behind: a half-renamed Xcode project builds a target
  # whose folder no longer exists.
  if grep -rlI --exclude-dir=.git -- "$PLACEHOLDER" "$dir" >/dev/null 2>&1 \
     || [ -n "$(find "$dir" -name "*${PLACEHOLDER}*" -not -path '*/.git/*' -print -quit)" ]; then
    fail "the placeholder $PLACEHOLDER is still present after the rename"
  fi
}

if [ "${1:-}" = "--rename-only" ]; then
  [ $# -eq 3 ] || fail "usage: create-repo.sh --rename-only <dir> <AppName>"
  [ -d "$2" ] || fail "'$2' is not a directory"
  rename_placeholder "$2" "$3"
  echo "create-repo: renamed $PLACEHOLDER to $3 under $2"
  exit 0
fi

: "${TARGET_REPO:?create-repo: TARGET_REPO is required (owner/name)}"
: "${CREATE_FROM:?create-repo: CREATE_FROM is required (owner/template-x)}"
: "${GH_TOKEN:?create-repo: GH_TOKEN is required}"
APP_NAME="${APP_NAME:-}"
VISIBILITY="${CREATE_VISIBILITY:-public}"

slug_re='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
[[ "$TARGET_REPO" =~ $slug_re ]] || fail "TARGET_REPO must be owner/name, got '$TARGET_REPO'"
[[ "$CREATE_FROM" =~ $slug_re ]] || fail "CREATE_FROM must be owner/name, got '$CREATE_FROM'"

owner="${TARGET_REPO%%/*}"
name="${TARGET_REPO#*/}"
tmpl_owner="${CREATE_FROM%%/*}"
tmpl_name="${CREATE_FROM#*/}"

# Only this account's own template-* repos are a valid source. The workflow is
# dispatched with a token that can write to every repo, so the source is pinned
# down here rather than trusted from the input.
[ "$tmpl_owner" = "$owner" ] || fail "the template ($CREATE_FROM) and the new repo ($TARGET_REPO) must have the same owner"
[[ "$tmpl_name" == template-* ]] || fail "'$CREATE_FROM' is not a template-* repo"
case "$VISIBILITY" in
  public)  private=false ;;
  private) private=true ;;
  *) fail "CREATE_VISIBILITY must be public or private, got '$VISIBILITY'" ;;
esac
if [ -n "$APP_NAME" ]; then
  valid_app_name "$APP_NAME" || fail "'$APP_NAME' is not a valid app name (letters, digits, underscores; starting with a letter)"
  [ "$APP_NAME" != "$PLACEHOLDER" ] || fail "the app name is the template's own placeholder ($PLACEHOLDER)"
fi

# 1. The target must not exist. Checked before anything is created, and this
#    script only ever writes to the repo it creates below.
if gh api "repos/${TARGET_REPO}" --jq .full_name >/dev/null 2>&1; then
  fail "${TARGET_REPO} already exists — onboard it as an existing repo (run without create_from)"
fi
is_template="$(gh api "repos/${CREATE_FROM}" --jq .is_template 2>/dev/null || true)"
[ "$is_template" = "true" ] || fail "${CREATE_FROM} was not found, or is not marked as a template repository (Settings > General > Template repository)"

# 2. Generate. A 403 here means the token cannot create repositories: it needs
#    Administration read/write and access to all repositories.
echo "create-repo: generating ${TARGET_REPO} (${VISIBILITY}) from ${CREATE_FROM}"
gen_err="$(mktemp)"
if ! gh api -X POST "repos/${CREATE_FROM}/generate" \
       -f owner="$owner" -f name="$name" \
       -F private="$private" -F include_all_branches=false \
       --jq .full_name 2>"$gen_err"; then
  cat "$gen_err" >&2
  fail "GitHub refused to generate ${TARGET_REPO}. On a 403, give the token Administration read/write on all repositories."
fi
rm -f "$gen_err"

# GitHub answers before the template's files are committed. Wait for the first
# commit on main, or the clone below (and onboard.yml's own) gets an empty repo.
ready=false
for i in $(seq 1 24); do
  if gh api "repos/${TARGET_REPO}/commits?per_page=1" --jq '.[0].sha' >/dev/null 2>&1; then
    ready=true
    break
  fi
  echo "create-repo: waiting for the first commit (${i}/24)"
  sleep 5
done
[ "$ready" = "true" ] || fail "${TARGET_REPO} was created but still has no commit after 2 minutes"

if [ -z "$APP_NAME" ]; then
  echo "create-repo: ${TARGET_REPO} created; no app name given, so nothing was renamed"
  exit 0
fi

# 3. Name the app. The repo exists from here on, so a failure below leaves it
#    created but still carrying the placeholder, and a second run would refuse
#    it as "already exists". Say how to get out of that state.
work="$(mktemp -d)"
named=false
on_exit() {
  rm -rf "$work"
  if [ "$named" != "true" ]; then
    echo "create-repo: ${TARGET_REPO} was created but NOT renamed to ${APP_NAME}." >&2
    echo "create-repo: delete it and run again, or clone it and run: create-repo.sh --rename-only <clone> ${APP_NAME}" >&2
  fi
}
trap on_exit EXIT
git clone -q "https://x-access-token:${GH_TOKEN}@github.com/${TARGET_REPO}" "$work/repo"

if ! grep -rqI --exclude-dir=.git -- "$PLACEHOLDER" "$work/repo" \
   && [ -z "$(find "$work/repo" -name "*${PLACEHOLDER}*" -not -path '*/.git/*' -print -quit)" ]; then
  echo "create-repo: ${CREATE_FROM} carries no ${PLACEHOLDER} placeholder — nothing to rename"
  named=true
  exit 0
fi

# The template's README describes the template. The new repo gets its own,
# written before the rename so the template's wording does not survive it.
printf '# %s\n\nCreated from `%s`.\n' "$APP_NAME" "$CREATE_FROM" > "$work/repo/README.md"
rename_placeholder "$work/repo" "$APP_NAME"

git -C "$work/repo" add -A
git -C "$work/repo" commit -q -m "Name the app ${APP_NAME}"
git -C "$work/repo" push -q origin HEAD
named=true
echo "create-repo: ${TARGET_REPO} created and named ${APP_NAME}"
