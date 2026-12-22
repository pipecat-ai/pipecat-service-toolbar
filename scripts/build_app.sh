#!/usr/bin/env bash
# Build "Pipecat Service Toolbar.app": the SwiftUI menu bar app plus everything
# it needs to install speech services on demand: a pinned uv, the pinned TTS
# server wheel, a recorded TTS constraints file and the
# STT environments' hash-pinned constraints.
# Python itself is NOT bundled; uv installs a managed CPython on first use.
#
#   scripts/build_app.sh                    # release build, ad-hoc signed
#   SIGN_IDENTITY="Code Signing" scripts/build_app.sh
#   SIGN_MODE=release scripts/build_app.sh  # Developer ID, ready for notarization
#
# SIGN_MODE=dev (default) signs with SIGN_IDENTITY (default "-", ad hoc) and no timestamp, so
# local builds stay fast and offline. SIGN_MODE=release is the only mode notarization accepts:
# before building it loads .env (scripts/lib/release_env.sh), requires APPLE_TEAM_ID, resolves
# the team's Developer ID Application identity (scripts/resolve_release_identity.sh; SIGN_IDENTITY
# only narrows the choice), and refuses CONFIG other than release and any BUNDLE_ID override.
# It then signs with a secure timestamp and checks the result (scripts/verify_release_signature.sh).
#
# Output: build/Pipecat Service Toolbar.app
set -euo pipefail

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
MACOS_DIR="$(dirname "$SCRIPTS")"
CONFIG="${CONFIG:-release}"
SIGN_MODE="${SIGN_MODE:-dev}"
export TOOLBAR_TESTER_BUILD="${TOOLBAR_TESTER_BUILD:-0}"
APP="$MACOS_DIR/build/Pipecat Service Toolbar.app"
EXE=PipecatServiceToolbar
WORK="$MACOS_DIR/.build/app-staging"

step() { printf '\033[1m==> %s\033[0m\n' "$*"; }
die() { echo "error: $*" >&2; exit 1; }
[[ "$TOOLBAR_TESTER_BUILD" == 0 || "$TOOLBAR_TESTER_BUILD" == 1 ]] || die "TOOLBAR_TESTER_BUILD must be 0 or 1"

# Everything a release build can be refused for is checked here, before the build, so a
# missing setup fails in seconds rather than after compiling.
case "$SIGN_MODE" in
    dev)
        SIGN_IDENTITY="${SIGN_IDENTITY:--}"
        TIMESTAMP="--timestamp=none"
        ;;
    release)
        [[ "$TOOLBAR_TESTER_BUILD" == 0 ]] || die "Release builds require Sparkle"
        step "Checking release signing setup"
        # shellcheck source=lib/release_env.sh
        source "$SCRIPTS/lib/release_env.sh"
        load_release_env "$MACOS_DIR/.env" || exit 1
        [[ -n "${APPLE_TEAM_ID:-}" ]] \
            || die "APPLE_TEAM_ID is not set: copy .env.example to .env and fill it in"
        valid_team_id "$APPLE_TEAM_ID" || die "APPLE_TEAM_ID is not a 10-character Apple Team ID"
        [[ "$CONFIG" == "release" ]] || die "SIGN_MODE=release requires CONFIG=release (got '$CONFIG')"
        [[ -z "${BUNDLE_ID:-}" ]] || die "SIGN_MODE=release refuses a BUNDLE_ID override"
        SIGN_IDENTITY="$("$SCRIPTS/resolve_release_identity.sh" "$APPLE_TEAM_ID")" || exit 1
        TIMESTAMP="--timestamp"
        UPDATE_KEY_FILE="$MACOS_DIR/updates/public-key.txt"
        [[ -f "$UPDATE_KEY_FILE" ]] || die "Missing updates/public-key.txt (see docs/development.md, Software updates)"
        UPDATE_PUBLIC_KEY="$(cat "$UPDATE_KEY_FILE")"
        [[ "$UPDATE_PUBLIC_KEY" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$ ]] \
            || die "updates/public-key.txt must contain a base64 Ed25519 public key"
        echo "    Developer ID identity $SIGN_IDENTITY (team $APPLE_TEAM_ID)"
        ;;
    *) die "SIGN_MODE must be dev or release (got '$SIGN_MODE')" ;;
esac

step "Preparing the pinned server wheel"
rm -rf "$WORK" && mkdir -p "$WORK/wheels"
uv run --no-project --python 3.12 "$SCRIPTS/prepare_tools.py" --output "$WORK/wheels"
WHEEL="$(cat "$WORK/wheels/MANIFEST")"
VERSION="$(uv run --no-project --python 3.12 python -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$MACOS_DIR/app-version.json")"
BUILD_NUMBER="$(uv run --no-project --python 3.12 python -c 'import json,sys; print(json.load(open(sys.argv[1]))["build"])' "$MACOS_DIR/app-version.json")"

step "Fetching uv"
UV_BIN="$("$SCRIPTS/fetch_uv.sh")"
echo "    $("$UV_BIN" --version)"

step "Compiling the app ($CONFIG)"
SWIFT_BUILD_ARGS=(--package-path "$MACOS_DIR")
if [[ "$TOOLBAR_TESTER_BUILD" == 1 ]]; then
    SWIFT_BUILD_ARGS+=(--scratch-path "$MACOS_DIR/.build/tester")
fi
swift build "${SWIFT_BUILD_ARGS[@]}" -c "$CONFIG" --product "$EXE"
BIN_DIR="$(swift build "${SWIFT_BUILD_ARGS[@]}" -c "$CONFIG" --show-bin-path)"

step "Rendering the icon"
ICONSET="$WORK/AppIcon.iconset"
"$BIN_DIR/$EXE" --render-icon "$ICONSET"
iconutil -c icns "$ICONSET" -o "$WORK/AppIcon.icns"

step "Assembling $(basename "$APP")"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources/bin" "$APP/Contents/Resources/wheels"
cp "$BIN_DIR/$EXE" "$APP/Contents/MacOS/$EXE"
if [[ "$TOOLBAR_TESTER_BUILD" == 0 ]]; then
    FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
    ditto "$BIN_DIR/Sparkle.framework" "$FRAMEWORK"
    # The SwiftPM executable can find Sparkle alongside itself during swift run/test.
    # The installed app instead has the framework in its standard bundle location.
    install_name_tool -add_rpath @loader_path/../Frameworks "$APP/Contents/MacOS/$EXE"
    # This app is unsandboxed, so it needs neither of the optional XPC services.
    rm -rf "$FRAMEWORK/Versions/Current/XPCServices" "$FRAMEWORK/XPCServices"
    cp "$MACOS_DIR/.build/artifacts/sparkle/Sparkle/LICENSE" "$APP/Contents/Resources/Sparkle-LICENSE.txt"
fi
cp "$SCRIPTS/Info.plist" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"
if [[ "$SIGN_MODE" == release ]]; then
    /usr/libexec/PlistBuddy -c "Add :SUFeedURL string https://pipecat-ai.github.io/pipecat-service-toolbar/appcast.xml" "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $UPDATE_PUBLIC_KEY" "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :SUEnableAutomaticChecks bool true' "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :SUAutomaticallyUpdate bool false' "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :SURequireSignedFeed bool true' "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :SUSignedFeedFailureExpirationInterval integer 0' "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :SURequireFeedBundleIdentifier bool true' "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :SUVerifyUpdateBeforeExtraction bool true' "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :SUAllowsPackageUpdates bool false' "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :SUAllowsKeyRotationBeforeExtraction bool false' "$APP/Contents/Info.plist"
fi
if [[ -n "${BUNDLE_ID:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Contents/Info.plist"
fi
printf 'APPL????' > "$APP/Contents/PkgInfo"
cp "$WORK/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
install -m 0755 "$UV_BIN" "$APP/Contents/Resources/bin/uv"
cp "$WORK/wheels/$WHEEL" "$WORK/wheels/constraints.txt" "$APP/Contents/Resources/wheels/"
echo "$WHEEL" > "$APP/Contents/Resources/wheels/MANIFEST"
# Hash-pinned STT constraints: checked in (regenerate with
# scripts/compile_stt_constraints.py), so the build itself stays offline-reproducible.
mkdir -p "$APP/Contents/Resources/constraints"
cp "$MACOS_DIR"/server-pins/stt/constraints/stt-*.txt "$APP/Contents/Resources/constraints/"

step "Signing (identity: $SIGN_IDENTITY, $SIGN_MODE)"
# Inside-out: the nested uv binary first, then the bundle seal. A release signature asks
# Apple's timestamp server, so it needs the network.
codesign --force --options runtime "$TIMESTAMP" --sign "$SIGN_IDENTITY" "$APP/Contents/Resources/bin/uv"
if [[ "$TOOLBAR_TESTER_BUILD" == 0 ]]; then
    for nested in "$FRAMEWORK/Versions/Current/Autoupdate" "$FRAMEWORK/Versions/Current/Updater.app" "$FRAMEWORK"; do
        codesign --force --options runtime "$TIMESTAMP" --sign "$SIGN_IDENTITY" "$nested"
    done
fi
ENTITLEMENTS="$SCRIPTS/PipecatServiceToolbar.entitlements"
if [[ "$TOOLBAR_TESTER_BUILD" == 0 && "$SIGN_MODE" == dev ]] && codesign -dvv "$FRAMEWORK" 2>&1 | grep -qx 'TeamIdentifier=not set'; then
    # Ad-hoc and self-signed development builds have no Developer ID TeamIdentifier.
    ENTITLEMENTS="$WORK/dev.entitlements"
    cp "$SCRIPTS/PipecatServiceToolbar.entitlements" "$ENTITLEMENTS"
    /usr/libexec/PlistBuddy -c 'Add :com.apple.security.cs.disable-library-validation bool true' "$ENTITLEMENTS"
fi
codesign --force --options runtime "$TIMESTAMP" --sign "$SIGN_IDENTITY" \
    --entitlements "$ENTITLEMENTS" "$APP"
codesign --verify --deep --strict "$APP"
if [[ "$SIGN_MODE" == "release" ]]; then
    "$SCRIPTS/verify_release_signature.sh" "$APP" "$APPLE_TEAM_ID"
fi

step "Done"
echo "    $APP"
echo "    open \"$APP\""
