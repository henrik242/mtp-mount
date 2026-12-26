#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Point the Homebrew cask at a published release. Takes the hash from the
# release's .sha256 asset, so a failed release (no asset) changes nothing.
#
# Usage: scripts/bump-cask.sh <version> <tap repo>
set -euo pipefail

VERSION="${1:?usage: bump-cask.sh <version> <tap repo>}"
TAP="${2:?usage: bump-cask.sh <version> <tap repo>}"
CASK="$TAP/Casks/mtp-mount.rb"
[ -f "$CASK" ] || { echo "error: no cask at $CASK" >&2; exit 1; }

SHA="$(gh release download "v$VERSION" -R henrik242/mtp-mount -p "*.sha256" -O - | awk '{print $1}')"
[[ "$SHA" =~ ^[0-9a-f]{64}$ ]] || { echo "error: no release hash for $VERSION" >&2; exit 1; }

sed -i '' -E -e "s/^  version \".*\"$/  version \"$VERSION\"/" \
    -e "s/^  sha256 \".*\"$/  sha256 \"$SHA\"/" "$CASK"
git -C "$TAP" diff
