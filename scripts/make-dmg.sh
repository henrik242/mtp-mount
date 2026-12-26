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

# Submit a file to the notary service and wait for the result.
notarize() {
    if [ -n "${NOTARY_PROFILE:-}" ]; then
        xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait
    else
        xcrun notarytool submit "$1" \
            --key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER" --wait
    fi
}
if [ "$NOTARIZE" -eq 1 ] && [ -z "${NOTARY_PROFILE:-}" ] \
    && { [ -z "${NOTARY_KEY:-}" ] || [ -z "${NOTARY_KEY_ID:-}" ] || [ -z "${NOTARY_ISSUER:-}" ]; }; then
    die "--notarize needs NOTARY_PROFILE or NOTARY_KEY/NOTARY_KEY_ID/NOTARY_ISSUER"
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
STAGED_APP="$STAGE/$(basename "$APP")"
# ditto preserves signatures, xattrs and symlinks inside the bundle.
ditto "$APP" "$STAGED_APP"

if [ "$NOTARIZE" -eq 1 ]; then
    echo "==> Notarizing the app (waits for Apple)"
    ZIP="$(mktemp -d)/$(basename "$APP" .app).zip"
    ditto -c -k --keepParent "$STAGED_APP" "$ZIP"
    notarize "$ZIP"
    rm -rf "$(dirname "$ZIP")"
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
    hdiutil detach -quiet "$MNT"
    [ "$STAPLED" -eq 1 ] || die "the app in $OUT has no stapled ticket"
else
    echo "    (not notarized: Gatekeeper check skipped)"
fi
echo "==> Done: $OUT ($(du -h "$OUT" | cut -f1))"
