#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Check that the signed app and its File Provider extension are both in the
# extension's document group. File Provider finds the extension for the app
# through that group: without it no device gets a Finder location.
#
# Usage: scripts/check-entitlements.sh <MtpMount.app>
set -euo pipefail

APP="${1:?usage: check-entitlements.sh <MtpMount.app>}"
APPEX="$APP/Contents/PlugIns/MtpMountFileProvider.appex"
GROUP="$(/usr/libexec/PlistBuddy -c "Print :NSExtension:NSExtensionFileProviderDocumentGroup" \
    "$APPEX/Contents/Info.plist")"
ENT="$(mktemp)"
trap 'rm -f "$ENT"' EXIT

for bundle in "$APP" "$APPEX"; do
    codesign -d --entitlements - --xml "$bundle" > "$ENT" 2>/dev/null
    GROUPS_FOUND="$(/usr/libexec/PlistBuddy -c "Print :com.apple.security.application-groups" "$ENT" 2>/dev/null || true)"
    if ! grep -qx "[[:space:]]*$GROUP" <<< "$GROUPS_FOUND"; then
        echo "error: $(basename "$bundle") is not in the app group $GROUP" >&2
        exit 1
    fi
done
echo "App and extension share the document group $GROUP"
