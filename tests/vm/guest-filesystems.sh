#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Check each expected mount, including writeback, after resume.
set -eu
for m do
    mountpoint -q "$m" || { echo "missing mount: $m" >&2; exit 1; }
    probe=$(mktemp "$m/.csp-resume.XXXXXXXX")
    trap 'rm -f -- "$probe"' EXIT
    printf '%s\n' test >"$probe"
    sync "$probe"
    contents=$(cat "$probe")
    [ "$contents" = test ] || { echo "readback failed: $m" >&2; exit 1; }
    rm -- "$probe"
    trap - EXIT
done
echo "all expected filesystems writable"
