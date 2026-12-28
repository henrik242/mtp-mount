#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Collect what is needed to see why a device doesn't show up in Finder, into
# one text file to attach to an issue. Reads only; changes nothing.
#
# Usage: scripts/diagnose.sh [minutes of log, default 30]
set -uo pipefail

MINUTES="${1:-30}"
OUT="$HOME/Desktop/mtpmount-diagnose-$(date +%Y%m%d-%H%M%S).txt"
APP=/Applications/MtpMount.app
LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

section() { printf '\n===== %s =====\n' "$1"; }
{
    section "System"
    sw_vers
    section "Versions"
    defaults read "$APP/Contents/Info" CFBundleShortVersionString 2>&1
    pgrep -lf "MtpMount.app/Contents/MacOS" 2>&1
    section "Helper job"
    launchctl print "gui/$(id -u)/no.synth.mtpmount.helper" 2>&1 | head -20
    section "Gatekeeper"
    spctl -a -vv "$APP" 2>&1
    xcrun stapler validate "$APP" 2>&1 | tail -1
    section "Finder extension"
    pluginkit -m -v -i no.synth.mtpmount.fileprovider 2>&1
    section "Registered copies (only /Applications is expected)"
    "$LSR" -dump | grep -E '^path:.*MtpMount' | sort -u
    section "USB owners"
    ioreg -r -c IOUSBHostInterface -l -w0 | grep -E '"USB Interface Name"|UsbExclusiveOwner|"bInterfaceClass"'
    section "Log, last $MINUTES minutes"
    log show --last "${MINUTES}m" --style compact --info --predicate \
        '(subsystem == "no.synth.mtpmount" AND process != "xctest") OR (process == "fileproviderd" AND eventMessage CONTAINS[c] "error")' 2>&1 \
        | tail -400
} > "$OUT" 2>&1
echo "Wrote $OUT. Check it for anything private, then attach it to the issue."
