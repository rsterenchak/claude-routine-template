#!/bin/bash
#
# Builds the app's scheme, and any extra schemes, and runs the app's tests on
# an iPhone simulator. Exits non-zero if any step fails.
#
# This is what CI (.github/workflows/test.yml) and the Claude run pipeline
# call. It needs a Mac with Xcode and at least one iPhone simulator installed.
# It needs no certificate, provisioning profile or Apple account.
#
# Usage: bash ./scripts/xcode-test.sh          build, then test
#        bash ./scripts/xcode-test.sh build    build only
#   SIMULATOR_UDID=<udid>  use this simulator instead of picking one
#
# What it builds comes from scripts/ios-config.sh. With that file empty it
# uses the one Xcode project in the repo and the scheme named after it.
#
# Managed by claude-routine-template: onboarding may refresh this file. Put
# app-specific values in scripts/ios-config.sh, not here.
#
# Written for the bash 3.2 that macOS ships: no mapfile, no associative arrays.

set -euo pipefail

cd "$(dirname "$0")/.."

MODE="${1:-test}"

IOS_PROJECT=""
IOS_SCHEME=""
IOS_EXTRA_SCHEMES=""
IOS_SKIP_TESTS=""
if [ -f scripts/ios-config.sh ]; then
    # shellcheck disable=SC1091
    . scripts/ios-config.sh
fi

# The project: the configured one, else the only one in the repo.
if [ -z "$IOS_PROJECT" ]; then
    found="$(find . -maxdepth 3 -name '*.xcodeproj' \
        -not -path './.git/*' -not -path '*/Pods/*' -not -path '*/node_modules/*' |
        sed 's#^\./##' | sort)"
    count="$(printf '%s\n' "$found" | grep -c . || true)"
    if [ "$count" -eq 0 ]; then
        echo "error: no Xcode project found. Create one in Xcode and commit it, or set IOS_PROJECT in scripts/ios-config.sh." >&2
        exit 1
    fi
    if [ "$count" -gt 1 ]; then
        echo "error: more than one Xcode project found. Set IOS_PROJECT in scripts/ios-config.sh to one of:" >&2
        printf '  %s\n' $found >&2
        exit 1
    fi
    IOS_PROJECT="$found"
fi
if [ ! -d "$IOS_PROJECT" ]; then
    echo "error: $IOS_PROJECT does not exist (IOS_PROJECT in scripts/ios-config.sh)." >&2
    exit 1
fi
SCHEME="${IOS_SCHEME:-$(basename "$IOS_PROJECT" .xcodeproj)}"

# Sign ad hoc ("-"), with no team: nothing has to be installed on the machine.
# Signing is not switched off completely (CODE_SIGNING_ALLOWED=NO), because
# that drops the entitlements, and an app that needs one of them at launch
# (an App Group, for example) then crashes in the tests.
SIGNING=(CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM=)

# Picks an available iPhone simulator on the newest installed iOS runtime.
# A simulator that is already booted wins, so a local run reuses it.
pick_simulator() {
    xcrun simctl list devices available | awk '
        /^-- / {
            version = ""
            if ($2 == "iOS") version = $3
            next
        }
        version != "" && /^ +iPhone / {
            if (!match($0, /\([0-9A-F-]{36}\)/)) next
            udid = substr($0, RSTART + 1, RLENGTH - 2)
            name = substr($0, 1, RSTART - 1)
            gsub(/^ +| +$/, "", name)
            booted = ($0 ~ /\(Booted\)/) ? 1 : 0
            split(version, part, ".")
            rank = part[1] * 1000000 + part[2] * 1000 + part[3]
            if (rank > bestRank || (rank == bestRank && booted > bestBooted)) {
                bestRank = rank
                bestBooted = booted
                best = udid "\t" name "\tiOS " version
            }
        }
        END { if (best != "") print best }
    '
}

if [ -n "${SIMULATOR_UDID:-}" ]; then
    udid="$SIMULATOR_UDID"
    description="$udid (from SIMULATOR_UDID)"
else
    picked="$(pick_simulator)"
    if [ -z "$picked" ]; then
        echo "error: no available iPhone simulator found." >&2
        xcrun simctl list devices available >&2
        exit 1
    fi
    IFS=$'\t' read -r udid name runtime <<< "$picked"
    description="$name, $runtime ($udid)"
fi

echo "== Xcode"
xcodebuild -version
echo "== Project: $IOS_PROJECT, scheme $SCHEME"
echo "== Simulator: $description"

destination="platform=iOS Simulator,id=$udid"
started=$SECONDS

build() {
    echo "== Building scheme $1"
    xcodebuild build \
        -project "$IOS_PROJECT" \
        -scheme "$1" \
        -destination "$destination" \
        "${SIGNING[@]}"
}

build "$SCHEME"
for extra in $IOS_EXTRA_SCHEMES; do
    build "$extra"
done

if [ "$MODE" = "build" ]; then
    echo "== Passed: built in $((SECONDS - started))s (build only, no tests run)"
    exit 0
fi
if [ "$IOS_SKIP_TESTS" = "1" ]; then
    echo "== Passed: built in $((SECONDS - started))s. Tests are switched off (IOS_SKIP_TESTS=1 in scripts/ios-config.sh), so nothing was tested."
    exit 0
fi

echo "== Testing scheme $SCHEME"
xcodebuild test \
    -project "$IOS_PROJECT" \
    -scheme "$SCHEME" \
    -destination "$destination" \
    -parallel-testing-enabled NO \
    "${SIGNING[@]}"

echo "== Passed: built and tested in $((SECONDS - started))s"
echo "== Xcode: $(xcodebuild -version | tr '\n' ' ')"
echo "== Simulator: $description"
