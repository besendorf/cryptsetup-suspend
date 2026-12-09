#!/bin/sh
# Runs in the test VM (as root) for run-test.sh DESKTOP=y: finds the graphical
# session of the user "tester" (logged in automatically, see setup-desktop.sh).
#
# Usage: guest-session.sh wait   wait until the session is up
#        guest-session.sh state  print its logind state, the active VT and
#                                whether it's locked
#
# Locked=yes if logind's LockedHint is set (GNOME) or xfce4-screensaver is
# active (it reacts to logind's PrepareForSleep, Lock and Unlock but doesn't
# set LockedHint).
#
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright © 2026 Janik Besendorf <janik@besendorf.org>
# Assisted-by: Claude Opus 5.5

set -eu

find_session() {
    loginctl list-sessions --no-legend 2>/dev/null | while read -r s _ user _; do
        [ "$user" = tester ] || continue
        case "$(loginctl show-session "$s" -p Type --value)" in
            x11|wayland) echo "$s"; break ;;
        esac
    done
}

case "${1:-}" in
    wait)
        i=0
        while [ $i -lt 90 ]; do
            s="$(find_session)"
            if [ -n "$s" ] && [ "$(loginctl show-session "$s" -p Active --value)" = yes ]; then
                sleep 15  # let the desktop finish starting
                exit 0
            fi
            i=$((i+1))
            sleep 2
        done
        echo "no graphical session for tester" >&2
        exit 1
        ;;
    state)
        s="$(find_session)"
        [ -n "$s" ] || { echo "no graphical session for tester" >&2; exit 1; }
        hint="$(loginctl show-session "$s" -p LockedHint --value)"
        saver=none
        # the oldest process is the daemon (the unlock dialog has the same
        # truncated name)
        pid="$(pgrep -o -u tester -x xfce4-screensav || true)"
        if [ -n "$pid" ]; then
            env="$(tr '\0' '\n' <"/proc/$pid/environ" | grep -E '^(DBUS_SESSION_BUS_ADDRESS|DISPLAY)=' | tr '\n' ' ')"
            # shellcheck disable=SC2086
            case "$(runuser -u tester -- env $env xfce4-screensaver-command -q 2>/dev/null | head -1)" in
                *" is active") saver=active ;;
                *" is inactive") saver=inactive ;;
                *) saver=unknown ;;
            esac
        fi
        locked=no
        if [ "$hint" = yes ] || [ "$saver" = active ]; then locked=yes; fi
        printf 'session=%s %s Saver=%s Locked=%s activeVT=%s\n' "$s" \
            "$(loginctl show-session "$s" -p Type -p Active -p LockedHint -p VTNr | tr '\n' ' ')" \
            "$saver" "$locked" "$(cat /sys/class/tty/tty0/active)"
        ;;
    *)
        echo "usage: $0 wait|state" >&2
        exit 1
        ;;
esac
