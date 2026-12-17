# scripts/ios-config.sh — what the iOS scripts need to know about THIS app.
#
# scripts/xcode-test.sh and scripts/testflight-upload.sh both read this file.
# It is yours to edit: onboarding writes it once and never overwrites it.
# Those two scripts are managed copies of the template's, so app-specific
# values belong here, not in them.
#
# Every value is optional. Leave one empty and the scripts work it out from
# the Xcode project.

# The Xcode project, relative to the repo root, e.g. "MyApp/MyApp.xcodeproj".
# Empty = the one *.xcodeproj found within three folders of the root.
IOS_PROJECT=""

# The app's scheme. Empty = the scheme named after the project.
# The scheme must be shared (Xcode: Product > Scheme > Manage Schemes > Shared),
# or it is not in the repo and CI cannot see it.
IOS_SCHEME=""

# Other schemes to build before the tests run, space separated. A widget or
# other extension with its own scheme goes here.
IOS_EXTRA_SCHEMES=""

# Set to 1 to build without running tests. Use it only until the project has
# a test target: with it set, nothing checks a change before it merges.
IOS_SKIP_TESTS=""

# Apple developer team id, e.g. "AB12CD34EF".
# Empty = the ASC_TEAM_ID secret, else the team set in the Xcode project.
IOS_TEAM_ID=""

# The app's entitlements file, relative to the repo root.
# Empty = the target's CODE_SIGN_ENTITLEMENTS build setting, or none.
IOS_APP_ENTITLEMENTS=""

# Entitlements files for app extensions, one per line as
#   <Name>.appex=<file relative to the repo root>
# Empty = each extension target's CODE_SIGN_ENTITLEMENTS build setting.
IOS_EXTENSION_ENTITLEMENTS=""

# A value every signed bundle must carry in its entitlements, e.g. an App
# Group id. The upload stops if the app or an extension lacks it.
# Empty = no such check.
IOS_REQUIRED_ENTITLEMENT=""
