#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Unregister every MtpMount.app outside /Applications from LaunchServices.
# Each build (xcodebuild test, a scratch build, a mounted DMG) registers its
# File Provider extension, and a stray copy can stop Finder from using the
# installed one. Run it after local builds.
set -euo pipefail

LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSR" -dump | sed -nE 's/^path: +(.*MtpMount\.app) \(0x[0-9a-f]+\)$/\1/p' | sort -u \
    | grep -v '^/Applications/' | while IFS= read -r app; do
        echo "unregistering $app"
        "$LSR" -u "$app/Contents/PlugIns/MtpMountFileProvider.appex" 2>/dev/null || true
        "$LSR" -u "$app" 2>/dev/null || true
    done
