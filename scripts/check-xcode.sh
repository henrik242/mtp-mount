#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Fail unless the selected Xcode has the given major version. Releases come
# from this compiler, so CI must not drift to another one.
#
# Usage: scripts/check-xcode.sh <major>
set -euo pipefail

MAJOR="${1:?usage: check-xcode.sh <major>}"
VERSION="$(xcodebuild -version)"
echo "$VERSION"
sw_vers
[[ "${VERSION%%$'\n'*}" == "Xcode $MAJOR."* ]] || { echo "::error::Expected Xcode $MAJOR"; exit 1; }
