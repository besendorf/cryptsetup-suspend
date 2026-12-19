# SPDX-License-Identifier: GPL-3.0-or-later
# Sourced by the VM runner and exercised separately without a VM.

check_dump() {
    report=$1
    shift
    vm dump-search "$@" >"$report" || fail "memory dump or search failed"
    cat "$report"
    [ "$#" -gt 0 ] && [ "$(wc -l <"$report")" -eq "$#" ] || fail "incomplete memory search"
    for key in "$@"; do
        grep -Fxq -- "${key##*/}"': {"full key": 0, "first half": 0, "second half": 0}' "$report" ||
            fail "unexpected memory search result for ${key##*/}"
    done
}

check_lock() {
    case "$1:$2" in
        default:yes|unlock:no) ;;
        *) fail "unexpected session lock state after $1 cycle: $2";;
    esac
}
