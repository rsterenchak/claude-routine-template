#!/bin/bash
#
# Builds the app for iPhone, signs it for the App Store and uploads it to
# TestFlight. Runs on a macOS CI runner; .github/workflows/testflight.yml
# calls it. It cannot run on Linux.
#
# It needs four values in the environment:
#   ASC_KEY_ID, ASC_ISSUER_ID   the App Store Connect API key's ids
#   ASC_KEY_P8                  the contents of the key's .p8 file
#   BUILD_NUMBER                a number higher than any build uploaded before
# Optional:
#   ASC_TEAM_ID                 the Apple team id, when neither
#                               scripts/ios-config.sh nor the project sets one
#   SKIP_UPLOAD=1               stop after signing and checking, upload nothing
#
# Which app it builds comes from scripts/ios-config.sh. With that file empty
# it uses the one Xcode project in the repo and the scheme named after it, and
# reads the bundle ids from the built app and the entitlements files from the
# project's build settings.
#
# How the signing works, and why it is in three steps:
#
# 1. The archive is built unsigned. Automatic signing at archive time wants a
#    development certificate, and on a fresh runner Xcode would create a new
#    one on every run until the account's limit is reached.
# 2. An unsigned build carries no entitlements, and an app that needs one at
#    launch (an App Group, for example) crashes without it. So each app
#    extension and then the app are signed ad hoc with their entitlements
#    files, plus the app identifier and team that Xcode would have added.
# 3. The export signs for real. With the API key and -allowProvisioningUpdates,
#    Xcode uses Apple's cloud-managed distribution certificate and creates the
#    App Store profiles, keeping the entitlements from step 2.
#
# Do not give the archive step the API key or -allowProvisioningUpdates: that
# is what makes Xcode create a development certificate on every run.
#
# Before uploading, the script checks that the app and every extension carry a
# distribution signature, and IOS_REQUIRED_ENTITLEMENT when one is set.
#
# Managed by claude-routine-template: onboarding may refresh this file. Put
# app-specific values in scripts/ios-config.sh, not here.
#
# Written for the bash 3.2 that macOS ships: no mapfile, no associative arrays.

set -euo pipefail
cd "$(dirname "$0")/.."

IOS_PROJECT=""
IOS_SCHEME=""
IOS_TEAM_ID=""
IOS_APP_ENTITLEMENTS=""
IOS_EXTENSION_ENTITLEMENTS=""
IOS_REQUIRED_ENTITLEMENT=""
if [ -f scripts/ios-config.sh ]; then
    # shellcheck disable=SC1091
    . scripts/ios-config.sh
fi

: "${ASC_KEY_ID:?ASC_KEY_ID is not set}"
: "${ASC_ISSUER_ID:?ASC_ISSUER_ID is not set}"
: "${ASC_KEY_P8:?ASC_KEY_P8 is not set}"
: "${BUILD_NUMBER:?BUILD_NUMBER is not set}"

fail() {
    echo "== Failed: $*"
    exit 1
}

# The project: the configured one, else the only one in the repo.
if [ -z "$IOS_PROJECT" ]; then
    found="$(find . -maxdepth 3 -name '*.xcodeproj' \
        -not -path './.git/*' -not -path '*/Pods/*' -not -path '*/node_modules/*' |
        sed 's#^\./##' | sort)"
    count="$(printf '%s\n' "$found" | grep -c . || true)"
    [ "$count" -eq 1 ] || fail "expected one Xcode project and found $count. Set IOS_PROJECT in scripts/ios-config.sh."
    IOS_PROJECT="$found"
fi
[ -d "$IOS_PROJECT" ] || fail "$IOS_PROJECT does not exist (IOS_PROJECT in scripts/ios-config.sh)."
SCHEME="${IOS_SCHEME:-$(basename "$IOS_PROJECT" .xcodeproj)}"
PROJECT_DIR="$(dirname "$IOS_PROJECT")"

WORK="${RUNNER_TEMP:-$(mktemp -d)}/testflight"
ARCHIVE="$WORK/App.xcarchive"
EXPORT="$WORK/export"
rm -rf "$WORK"
mkdir -p "$WORK"

# xcodebuild and altool both look for the key here.
KEY_DIR="$HOME/.appstoreconnect/private_keys"
KEY="$KEY_DIR/AuthKey_$ASC_KEY_ID.p8"
mkdir -p "$KEY_DIR"
printf '%s\n' "$ASC_KEY_P8" > "$KEY"
chmod 600 "$KEY"
if ! grep -q "BEGIN PRIVATE KEY" "$KEY"; then
    fail "ASC_KEY_P8 does not look like a .p8 key file (no BEGIN PRIVATE KEY line)."
fi

# Prints one Release build setting of one target, or nothing.
setting() { # $1=setting name  $2=target name
    xcodebuild -showBuildSettings -project "$IOS_PROJECT" -target "$2" -configuration Release 2>/dev/null |
        awk -v key="$1" '$1 == key && $2 == "=" { sub(/^[^=]*= ?/, ""); print; exit }' || true
}

# Prints the entitlements file of one target, relative to the repo root, or
# nothing when the target has none.
entitlements_of() { # $1=target name
    local rel
    rel="$(setting CODE_SIGN_ENTITLEMENTS "$1")"
    [ -n "$rel" ] || return 0
    if [ "$PROJECT_DIR" = "." ]; then printf '%s\n' "$rel"; else printf '%s\n' "$PROJECT_DIR/$rel"; fi
}

bundle_id_of() { # $1=bundle folder
    /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Info.plist"
}

xcodebuild -version
echo "== Archiving build $BUILD_NUMBER of scheme $SCHEME, unsigned"
xcodebuild archive \
    -quiet \
    -project "$IOS_PROJECT" \
    -scheme "$SCHEME" \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -archivePath "$ARCHIVE" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    INFOPLIST_KEY_ITSAppUsesNonExemptEncryption=NO

APP="$(find "$ARCHIVE/Products/Applications" -maxdepth 1 -name '*.app' 2>/dev/null | head -1)"
if [ -z "$APP" ] || [ ! -d "$APP" ]; then
    echo "== Failed: no .app in the archive. Found:"
    find "$ARCHIVE/Products" -maxdepth 4 2>/dev/null | head -40
    exit 1
fi
APP_NAME="$(basename "$APP" .app)"
APP_BUNDLE_ID="$(bundle_id_of "$APP")"

TEAM="${IOS_TEAM_ID:-${ASC_TEAM_ID:-}}"
[ -n "$TEAM" ] || TEAM="$(setting DEVELOPMENT_TEAM "$APP_NAME")"
[ -n "$TEAM" ] || fail "no Apple team id. Set IOS_TEAM_ID in scripts/ios-config.sh, add the ASC_TEAM_ID secret, or pick a team for the app target in Xcode."

APP_ENTITLEMENTS="$IOS_APP_ENTITLEMENTS"
[ -n "$APP_ENTITLEMENTS" ] || APP_ENTITLEMENTS="$(entitlements_of "$APP_NAME")"
if [ -n "$APP_ENTITLEMENTS" ] && [ ! -f "$APP_ENTITLEMENTS" ]; then
    fail "the app's entitlements file $APP_ENTITLEMENTS does not exist. Set IOS_APP_ENTITLEMENTS in scripts/ios-config.sh."
fi

# The app extensions inside the app, one per line.
EXTENSIONS="$(find "$APP/PlugIns" -maxdepth 1 -name '*.appex' 2>/dev/null | sort || true)"

# Prints the entitlements file for one extension: the configured one, else the
# one its target names, else nothing.
extension_entitlements() { # $1=<Name>.appex
    local line
    while IFS= read -r line; do
        case "$line" in
            "$1="*) printf '%s\n' "${line#*=}"; return 0 ;;
        esac
    done <<< "$IOS_EXTENSION_ENTITLEMENTS"
    entitlements_of "${1%.appex}"
}

echo "== App: $APP_NAME ($APP_BUNDLE_ID), team $TEAM"
echo "   entitlements: ${APP_ENTITLEMENTS:-none}"

echo "== Signing ad hoc with entitlements"
# Sets one string or bool entry, whether or not the file already has it.
put() { # $1=file $2=key $3=type $4=value
    /usr/libexec/PlistBuddy -c "Add :$2 $3 $4" "$1" 2>/dev/null ||
        /usr/libexec/PlistBuddy -c "Set :$2 $4" "$1"
}
# Writes a bundle's entitlements: its own file, with the variables Xcode would
# fill in replaced, plus the two identifiers Xcode adds. A bundle with no file
# gets the identifiers alone.
entitlements_for() { # $1=source file, may be empty  $2=bundle id  $3=out
    local source="$1" bundle_id="$2" out="$3"
    if [ -n "$source" ]; then
        sed -e "s/\$(TeamIdentifierPrefix)/$TEAM./g" \
            -e "s/\$(AppIdentifierPrefix)/$TEAM./g" \
            -e "s/\$(CFBundleIdentifier)/$bundle_id/g" \
            -e "s/\$(PRODUCT_BUNDLE_IDENTIFIER)/$bundle_id/g" \
            "$source" > "$out"
    else
        cat > "$out" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict/>
</plist>
PLIST
    fi
    put "$out" "application-identifier" string "$TEAM.$bundle_id"
    put "$out" "com.apple.developer.team-identifier" string "$TEAM"
    put "$out" "get-task-allow" bool false
}

# Inside out: anything nested first, then each extension, then the app.
if [ -d "$APP/Frameworks" ]; then
    find "$APP/Frameworks" -maxdepth 1 \( -name '*.framework' -o -name '*.dylib' \) -print0 |
        while IFS= read -r -d '' item; do codesign --force --sign - "$item"; done
fi
n=0
while IFS= read -r ext; do
    [ -n "$ext" ] || continue
    n=$((n + 1))
    ext_name="$(basename "$ext")"
    ext_id="$(bundle_id_of "$ext")"
    ext_source="$(extension_entitlements "$ext_name")"
    if [ -n "$ext_source" ] && [ ! -f "$ext_source" ]; then
        fail "the entitlements file $ext_source for $ext_name does not exist. Set IOS_EXTENSION_ENTITLEMENTS in scripts/ios-config.sh."
    fi
    echo "   extension: $ext_name ($ext_id), entitlements: ${ext_source:-none}"
    entitlements_for "$ext_source" "$ext_id" "$WORK/extension-$n.entitlements"
    codesign --force --sign - --entitlements "$WORK/extension-$n.entitlements" "$ext"
done <<< "$EXTENSIONS"
entitlements_for "$APP_ENTITLEMENTS" "$APP_BUNDLE_ID" "$WORK/app.entitlements"
codesign --force --sign - --entitlements "$WORK/app.entitlements" "$APP"

cat > "$WORK/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>app-store-connect</string>
    <key>destination</key><string>export</string>
    <key>teamID</key><string>$TEAM</string>
    <key>signingStyle</key><string>automatic</string>
    <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
PLIST

echo "== Exporting, signed for the App Store"
xcodebuild -exportArchive \
    -archivePath "$ARCHIVE" \
    -exportOptionsPlist "$WORK/ExportOptions.plist" \
    -exportPath "$EXPORT" \
    -allowProvisioningUpdates \
    -authenticationKeyPath "$KEY" \
    -authenticationKeyID "$ASC_KEY_ID" \
    -authenticationKeyIssuerID "$ASC_ISSUER_ID"

IPA="$(find "$EXPORT" -maxdepth 1 -name '*.ipa' | head -1)"
if [ -z "$IPA" ]; then
    echo "== Failed: the export produced no .ipa. Found:"
    ls -la "$EXPORT" || true
    exit 1
fi

echo "== Checking the signed build"
unzip -q "$IPA" -d "$WORK/ipa"
check_signed() { # $1=bundle folder  $2=name for messages
    local bundle="$1" name="$2"
    local details entitlements
    details="$(codesign -dvv "$bundle" 2>&1)"
    entitlements="$(codesign -d --entitlements - "$bundle" 2>/dev/null || true)"
    if ! grep -q "Authority=Apple Distribution" <<<"$details"; then
        echo "== Failed: $name is not signed with an Apple Distribution certificate:"
        grep -E "Authority=|Signature=|TeamIdentifier=" <<<"$details" || true
        exit 1
    fi
    if [ -n "$IOS_REQUIRED_ENTITLEMENT" ] && ! grep -q "$IOS_REQUIRED_ENTITLEMENT" <<<"$entitlements"; then
        echo "== Failed: $name is missing the entitlement $IOS_REQUIRED_ENTITLEMENT. It has:"
        echo "$entitlements"
        exit 1
    fi
    echo "   $name: distribution signature present"
}
SIGNED_APP="$WORK/ipa/Payload/$APP_NAME.app"
[ -d "$SIGNED_APP" ] || fail "the .ipa does not contain Payload/$APP_NAME.app."
while IFS= read -r ext; do
    [ -n "$ext" ] || continue
    check_signed "$SIGNED_APP/PlugIns/$(basename "$ext")" "$(basename "$ext")"
done <<< "$EXTENSIONS"
check_signed "$SIGNED_APP" "the app"

if [ "${SKIP_UPLOAD:-}" = "1" ]; then
    echo "== Stopped before uploading (SKIP_UPLOAD=1). Build $BUILD_NUMBER is signed and checked."
    exit 0
fi

echo "== Uploading build $BUILD_NUMBER to App Store Connect"
if xcrun --find altool >/dev/null 2>&1; then
    set +e
    xcrun altool --upload-app --type ios --file "$IPA" \
        --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID" 2>&1 | tee "$WORK/upload.log"
    status=${PIPESTATUS[0]}
    set -e
    if [ "$status" -ne 0 ] || grep -qE "ERROR ITMS|Failed to upload|\*\*\* Error" "$WORK/upload.log"; then
        fail "the upload did not succeed."
    fi
else
    # No altool in this Xcode: let xcodebuild export again and upload itself.
    sed -i '' 's#<string>export</string>#<string>upload</string>#' "$WORK/ExportOptions.plist"
    xcodebuild -exportArchive \
        -archivePath "$ARCHIVE" \
        -exportOptionsPlist "$WORK/ExportOptions.plist" \
        -exportPath "$WORK/upload" \
        -allowProvisioningUpdates \
        -authenticationKeyPath "$KEY" \
        -authenticationKeyID "$ASC_KEY_ID" \
        -authenticationKeyIssuerID "$ASC_ISSUER_ID"
fi

echo "== Uploaded build $BUILD_NUMBER. Apple processes it before it appears in TestFlight."
