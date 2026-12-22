#!/bin/bash
# Package a self-signed tester build: dist/tester/<tag>.zip, .zip.sha256 and .manifest.json.
#
#   just app-tester-package            (owner command; builds with the self-signed identity)
#   TESTER_APP_BUNDLE=<app> scripts/package_tester.sh   (TEST-ONLY: package a prebuilt bundle)
#
# Plan: docs/plans/20261121-feature-selfsigned-tester-channel.md
#
# Refuses, before building, a missing self-signed identity, a dirty tree, a HEAD that is not
# pushed, a tag the installer would refuse, and a tag that already exists locally or on origin (a
# remote lookup that fails for any other reason than "no such tag" refuses too). After building it
# runs install_tester.sh --verify-only on the bundle, writes the ZIP in a hidden scratch folder
# inside dist/tester (removed on every exit) and runs
# install_tester.sh --check-drop <zip> <tag> on it: the installer's own acceptance of a download,
# every step except the network and the swap (download cap, central-directory paths, symlinks,
# entry count and unpacked size, extraction, the extracted tree, mode and ACL normalisation, the
# pinned signer, and the version and build the tag names). Only a ZIP that passes moves into
# dist/. The tag rule, the pin and the limits come from the installer's own modes (--check-tag,
# --print-pin, --check-drop), never from reading its source. It never touches app-version.json,
# rulesets or release evidence.
set -euo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$SCRIPTS")"
OUT="$ROOT/dist/tester"
NAME="Pipecat Service Toolbar.app"
INSTALLER="$SCRIPTS/install_tester.sh"

step() { printf '\033[1m==> %s\033[0m\n' "$*"; }
die() { echo "error: $*" >&2; exit 1; }

cd "$ROOT"

step "Checking the working tree"
TREE_STATUS="$(git status --porcelain)" || die "cannot check whether the working tree is clean"
[ -z "$TREE_STATUS" ] || die "working tree is not clean; commit or stash first"
# --prune drops remote-tracking refs of branches deleted on origin, which would otherwise still
# count a commit as pushed. The command-line refspec replaces every configured remote.origin.fetch
# mapping, so a configured `+refs/tags/*:refs/tags/*` cannot make --prune delete local tags (the
# local tag check below must still see them); --no-prune-tags covers fetch.pruneTags.
git fetch --quiet --prune --no-prune-tags origin '+refs/heads/*:refs/remotes/origin/*' ||
    die "cannot fetch origin; the pushed and on-main checks need current refs"
COMMIT="$(git rev-parse HEAD)"
if [ -z "$(git for-each-ref --contains "$COMMIT" refs/remotes/origin)" ]; then
    die "HEAD $COMMIT is not pushed to origin; push it first so the installer source and the drop name a fetchable commit"
fi
if git merge-base --is-ancestor "$COMMIT" refs/remotes/origin/main 2>/dev/null; then
    ON_MAIN=true
else
    ON_MAIN=false
fi

# app-version.json is the only version source (AGENTS.md); read it, never write it.
read_json() { python3 -c \
    'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$ROOT/app-version.json" "$1"; }
VERSION="$(read_json version)"
BUILD="$(read_json build)"
SHORT="$(git rev-parse --short=7 HEAD)"
TAG="tester-$VERSION-b$BUILD-$SHORT"
# The installer refuses any tag outside its pattern (asked, never duplicated here), so a drop
# named otherwise (a pre-release version such as 1.0.0-alpha.1) could never be installed.
"$INSTALLER" --check-tag "$TAG" 2>/dev/null \
    || die "tag $TAG is not one install_tester.sh accepts; fix app-version.json before a tester drop"
# The pin comes from the one committed copy, never duplicated here. A bare assignment keeps the
# helper's failure visible to set -e.
CERT_SHA1="$("$INSTALLER" --print-pin)"
[[ "$CERT_SHA1" =~ ^[0-9A-F]{40}$ ]] || die "could not read the certificate pin from install_tester.sh"

if git rev-parse --quiet --verify "refs/tags/$TAG" >/dev/null; then
    die "tag $TAG already exists; a second drop needs a new commit"
fi
# `ls-remote --exit-code` exits 2 when no ref matches; any other failure (network, auth, a broken
# remote) means the tag could not be checked, which is not the same as absent.
LS_REMOTE_RC=0
LS_REMOTE_ERR="$(git ls-remote --exit-code --tags origin "refs/tags/$TAG" 2>&1 >/dev/null)" \
    || LS_REMOTE_RC=$?
case "$LS_REMOTE_RC" in
    0) die "tag $TAG already exists on origin; a second drop needs a new commit" ;;
    2) ;;
    *) die "could not check whether tag $TAG exists on origin (git ls-remote exited $LS_REMOTE_RC: ${LS_REMOTE_ERR%%$'\n'*})" ;;
esac

if [ -n "${TESTER_APP_BUNDLE:-}" ]; then
    BUNDLE="$TESTER_APP_BUNDLE"
    echo "TEST-ONLY: packaging prebuilt bundle $BUNDLE"
else
    step "Resolving the self-signed identity"
    # Two steps: `export X="$(…)"` would hide the helper's failure from set -e.
    SIGN_IDENTITY="$("$SCRIPTS/resolve_sign_identity.sh" --require)"
    export SIGN_IDENTITY
    [ "$SIGN_IDENTITY" != "-" ] || die "ad-hoc signing is not a tester build; unset SIGN_IDENTITY"
    # CONFIG pinned: build_app.sh reads it from the environment, and a debug build is no drop.
    TOOLBAR_TESTER_BUILD=1 SIGN_MODE=dev CONFIG=release "$SCRIPTS/build_app.sh"
    BUNDLE="$ROOT/build/$NAME"
fi
[ "$(basename "$BUNDLE")" = "$NAME" ] || die "bundle must be named '$NAME'"

step "Verifying the built bundle against the pin"
"$INSTALLER" --verify-only "$BUNDLE"

step "Writing the ZIP"
ZIP="$TAG.zip"
# The ZIP, checksum and manifest are written and verified in a scratch directory and published
# into dist/ only once they pass, so a failed run leaves no unverified ZIP there for
# `gh release create dist/tester/<tag>*`. The scratch directory is a hidden folder inside dist/tester,
# so every publishing move is a rename on one volume (never a copy that an interrupted run leaves
# half written). Cleanup, on every exit, removes it and, if publishing had started but not
# finished, the drop's files in dist/tester, so no run leaves a partial or mixed drop there.
# Publication holds a lock (a folder in dist/tester, created atomically by mkdir and removed only
# by the run that created it), so two runs for the same tag never publish at once: without it, a
# second run could publish while the first was between its moves, and the first one's cleanup
# would then delete the second one's complete drop (or the two would mix their files). Tracking
# this run's own files by inode would not stop the mixing, so publication is serialised instead.
CHECK=""
PUBLISHING=""
PUBLISH_LOCK=""
cleanup() {
    [ -z "$CHECK" ] || rm -rf "$CHECK"
    [ -z "$PUBLISHING" ] || rm -f "$OUT/$TAG.manifest.json" "$OUT/$ZIP.sha256" "$OUT/$ZIP"
    if [ -n "$PUBLISH_LOCK" ]; then
        rmdir "$PUBLISH_LOCK" 2>/dev/null || echo "note: could not remove $PUBLISH_LOCK" >&2
    fi
}
trap cleanup EXIT
mkdir -p "$OUT"
# Signals are ignored while the folder and the variable that names it come into being together.
trap '' HUP INT TERM
CHECK="$(mktemp -d "$OUT/.tester-package.XXXXXX")"
trap - HUP INT TERM
ditto -c -k --keepParent "$BUNDLE" "$CHECK/$ZIP"

step "Checking the ZIP as the installer will"
# The installer's whole offline acceptance, in its own scratch folder: what passes here is what
# every installer at this commit accepts for $TAG (whose version and build are app-version.json's).
"$INSTALLER" --check-drop "$CHECK/$ZIP" "$TAG"

step "Writing the checksum and manifest"
if command -v shasum >/dev/null 2>&1; then
    ZIP_SHA256="$(shasum -a 256 <"$CHECK/$ZIP" | cut -d' ' -f1)" ||
        die "cannot compute the ZIP checksum"
else
    ZIP_SHA256="$(sha256sum <"$CHECK/$ZIP" | cut -d' ' -f1)" ||
        die "cannot compute the ZIP checksum"
fi
[[ "$ZIP_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "cannot compute the ZIP checksum"
CREATED_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf '%s  %s\n' "$ZIP_SHA256" "$ZIP" > "$CHECK/$ZIP.sha256"
printf '{\n  "tag": "%s",\n  "version": "%s",\n  "build": %s,\n  "commit": "%s",\n  "on_main": %s,\n  "cert_sha1": "%s",\n  "zip": "%s",\n  "zip_sha256": "%s",\n  "created_utc": "%s"\n}\n' \
    "$TAG" "$VERSION" "$BUILD" "$COMMIT" "$ON_MAIN" "$CERT_SHA1" "$ZIP" "$ZIP_SHA256" \
    "$CREATED_UTC" > "$CHECK/$TAG.manifest.json"
# Publication: an earlier drop of this tag goes first, manifest first, so it is never mixed with
# the new files; then the ZIP, the checksum and, last, the manifest, which marks a complete drop.
# HUP, INT and TERM are ignored from taking the lock until it is released, by this shell and the
# mv children it starts: Bash 3.2 would otherwise run the EXIT trap at once, removing published
# files while an mv still lands one. The lock and the variable naming it come into being together.
LOCK_PATH="$OUT/.tester-publish.lock"
trap '' HUP INT TERM
if ! mkdir "$LOCK_PATH" 2>/dev/null; then
    [ -d "$LOCK_PATH" ] || die "could not create $LOCK_PATH"
    die "another package_tester.sh run is publishing into $OUT, or one was interrupted; if none is running, remove the folder $LOCK_PATH and run this again"
fi
PUBLISH_LOCK="$LOCK_PATH"
PUBLISHING=1
rm -f "$OUT/$TAG.manifest.json" "$OUT/$ZIP.sha256" "$OUT/$ZIP"
mv "$CHECK/$ZIP" "$OUT/$ZIP"
mv "$CHECK/$ZIP.sha256" "$OUT/$ZIP.sha256"
mv "$CHECK/$TAG.manifest.json" "$OUT/$TAG.manifest.json"
PUBLISHING=""
rmdir "$PUBLISH_LOCK" 2>/dev/null || echo "note: could not remove $PUBLISH_LOCK" >&2
PUBLISH_LOCK=""
trap - HUP INT TERM

echo
echo "tag:     $TAG"
echo "on_main: $ON_MAIN"
echo "files:   $OUT/$ZIP"
echo "         $OUT/$ZIP.sha256"
echo "         $OUT/$TAG.manifest.json"
[ "$ON_MAIN" = true ] || echo "note: HEAD is not on origin/main; this is a rehearsal drop, not for testers"
