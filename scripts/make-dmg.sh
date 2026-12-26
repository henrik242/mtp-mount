#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Build a distributable disk image from a signed MtpMount.app: a compressed
# DMG containing the app plus an /Applications drag-install target, signed with
# Developer ID and (optionally) notarized + stapled so it passes Gatekeeper
# offline when downloaded. With --notarize the app is notarized and stapled on
# its own first, because Homebrew copies it out of the DMG and the DMG's ticket
# stays behind; then the DMG is notarized and stapled.
#
# Usage:
#   scripts/make-dmg.sh <app> [out.dmg] [--notarize]
#
# Configuration (environment variables):
#   SIGN_IDENTITY    Codesign identity. Default: first "Developer ID Application".
#   VOLNAME          DMG volume name. Default: the app's base name.
#   Notarization (one of the two, required only with --notarize):
#     NOTARY_PROFILE                       notarytool keychain profile name, OR
#     NOTARY_KEY + NOTARY_KEY_ID + NOTARY_ISSUER   ASC API key file + ids
#
# Run scripts/bundle-and-sign.sh (with --timestamp) on the app first.
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

APP=""
OUT=""
NOTARIZE=0
for arg in "$@"; do
    case "$arg" in
        --notarize) NOTARIZE=1 ;;
        -*) die "unknown option $arg" ;;
        *)
            if [ -z "$APP" ]; then APP="$arg"
            elif [ -z "$OUT" ]; then OUT="$arg"
            else die "unexpected argument $arg"
            fi ;;
    esac
done
[ -n "$APP" ] || die "usage: make-dmg.sh <app> [out.dmg] [--notarize]"
[ -d "$APP" ] || die "no app at $APP"
OUT="${OUT:-$(basename "$APP" .app).dmg}"

if [ -z "${SIGN_IDENTITY:-}" ]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning \
        | awk -F'"' '/Developer ID Application/{print $2; exit}')"
fi
[ -n "${SIGN_IDENTITY:-}" ] || die "no signing identity; set SIGN_IDENTITY"
VOLNAME="${VOLNAME:-$(basename "$APP" .app)}"

if [ "$NOTARIZE" -eq 1 ] && [ -z "${NOTARY_PROFILE:-}" ] \
    && { [ -z "${NOTARY_KEY:-}" ] || [ -z "${NOTARY_KEY_ID:-}" ] || [ -z "${NOTARY_ISSUER:-}" ]; }; then
    die "--notarize needs NOTARY_PROFILE or NOTARY_KEY/NOTARY_KEY_ID/NOTARY_ISSUER"
fi
if [ -n "${NOTARY_PROFILE:-}" ]; then
    NOTARY_AUTH=(--keychain-profile "$NOTARY_PROFILE")
else
    NOTARY_AUTH=(--key "${NOTARY_KEY:-}" --key-id "${NOTARY_KEY_ID:-}" --issuer "${NOTARY_ISSUER:-}")
fi

# Submit a file to the notary service and wait for the result. On a refusal,
# print Apple's log, which says why.
notarize() {
    local out id status
    out="$(xcrun notarytool submit "$1" "${NOTARY_AUTH[@]}" --wait --output-format json)" || true
    # The last id and status in the output, whatever else it prints.
    id="$(grep -oE '"id" *: *"[0-9a-fA-F-]{36}"' <<< "$out" | tail -1 | grep -oE '[0-9a-fA-F-]{36}' || true)"
    status="$(grep -oE '"status" *: *"[A-Za-z ]+"' <<< "$out" | tail -1 | sed -E 's/.*"([^"]+)"$/\1/' || true)"
    echo "  id: ${id:-none}"
    echo "  status: ${status:-none}"
    if [ "$status" != "Accepted" ]; then
        echo "$out" >&2
        [ -n "$id" ] && xcrun notarytool log "$id" "${NOTARY_AUTH[@]}" >&2
        die "notarization of $(basename "$1") failed"
    fi
}

WORK="$(mktemp -d)"
STAGE="$WORK/dmg"
mkdir "$STAGE"
STAGED_APP="$STAGE/$(basename "$APP")"
LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
# Copying the app registers its Finder extension; a stray copy can confuse
# File Provider, so unregister it before deleting it.
cleanup() {
    "$LSR" -u "$STAGED_APP/Contents/PlugIns/MtpMountFileProvider.appex" 2>/dev/null || true
    "$LSR" -u "$STAGED_APP" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT
# ditto preserves signatures, xattrs and symlinks inside the bundle.
ditto "$APP" "$STAGED_APP"

if [ "$NOTARIZE" -eq 1 ]; then
    echo "==> Notarizing the app (waits for Apple)"
    ZIP="$WORK/$(basename "$APP" .app).zip"
    ditto -c -k --keepParent "$STAGED_APP" "$ZIP"
    notarize "$ZIP"
    rm -f "$ZIP"
    echo "==> Stapling the app"
    xcrun stapler staple "$STAGED_APP"
    xcrun stapler validate "$STAGED_APP"
fi
ln -s /Applications "$STAGE/Applications"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cp "$REPO/LICENSE" "$STAGE/LICENSE.txt"

echo "==> Creating $OUT"
rm -f "$OUT"
mkdir -p "$(dirname "$OUT")"
hdiutil create -volname "$VOLNAME" -srcfolder "$STAGE" -ov -format UDZO "$OUT" >/dev/null

echo "==> Signing the DMG"
codesign --force --sign "$SIGN_IDENTITY" --timestamp "$OUT"

if [ "$NOTARIZE" -eq 1 ]; then
    echo "==> Notarizing the DMG (waits for Apple)"
    notarize "$OUT"
    echo "==> Stapling the DMG"
    xcrun stapler staple "$OUT"
fi

echo "==> Verifying"
codesign -dv "$OUT" 2>&1 | grep -iE "Authority=Developer ID|Timestamp" | head -2 || true
if [ "$NOTARIZE" -eq 1 ]; then
    # A notarized release must pass Gatekeeper; fail the build if it doesn't.
    spctl -a -t open --context context:primary-signature -vv "$OUT"
    # The app inside must carry its own ticket (see the top of this file).
    MNT="$(mktemp -d)"
    hdiutil attach -nobrowse -readonly -mountpoint "$MNT" "$OUT" >/dev/null
    STAPLED=0
    xcrun stapler validate "$MNT/$(basename "$APP")" && STAPLED=1
    "$LSR" -u "$MNT/$(basename "$APP")" 2>/dev/null || true
    hdiutil detach -quiet "$MNT"
    [ "$STAPLED" -eq 1 ] || die "the app in $OUT has no stapled ticket"
else
    echo "    (not notarized: Gatekeeper check skipped)"
fi
echo "==> Done: $OUT ($(du -h "$OUT" | cut -f1))"
