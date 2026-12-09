#!/bin/sh
# End-to-end test of cryptsetup-suspend in a Fedora VM installed with
# install-vm.sh. See README.md.
#
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright © 2026 Janik Besendorf <janik@besendorf.org>
# Assisted-by: Claude Opus 5.5
#
# Usage: [OPTIONS...] run-test.sh WORKDIR SRCDIR
#
# 1. boots the VM and reads the LUKS volume keys
# 2. control: suspends without cryptsetup-suspend, the root device's key must
#    be found in the guest memory (shows that the memory search works)
# 3. builds the RPM from SRCDIR in the VM, runs rpmlint and installs it
# 4. suspends with cryptsetup-suspend: no key may be in memory; after
#    wakeup the system must stay locked until the passphrase is entered, a
#    wrong passphrase must be rejected and the right one accepted, without
#    a reboot (same boot ID)
#
# Options (environment variables):
#   EXTRA_DEVICES=y  add three LUKS devices (guest-extra-devices.sh): one with
#                    a passphrase on a second disk, one with a key file in
#                    /etc/crypttab, one in a container file on the root
#                    filesystem; checks the suspend/resume order
#   DESKTOP=y        the VM logs "tester" into a desktop (setup-desktop.sh):
#                    checks that the display returns to the session and
#                    whether it's locked, and repeats step 4 with
#                    UNLOCK_SESSIONS="true", which must unlock it
#   MEMORY=MiB       guest memory (default 3072)
#   SKIP_CONTROL=y   skip step 2
# Screenshots of VT 8 are saved in WORKDIR.

set -eu
DIR="$(cd "$1" && pwd)"
SRC="$(cd "$2" && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
VERSION=0.1.0
EXTRA_DEVICES="${EXTRA_DEVICES:-n}"
DESKTOP="${DESKTOP:-n}"
MEMORY="${MEMORY:-3072}"
vm() { python3 "$HERE/vm.py" --dir "$DIR" "$@"; }
step() { printf '\n=== %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
passphrase() { tr -d '\n' <"$DIR/luks-pass.txt"; }

BOOT_ARGS="--memory $MEMORY"
PROMPTS=1  # passphrase prompts on resume
if [ "$EXTRA_DEVICES" = y ]; then
    [ -f "$DIR/extra.qcow2" ] || qemu-img create -q -f qcow2 "$DIR/extra.qcow2" 1G
    BOOT_ARGS="$BOOT_ARGS --drive $DIR/extra.qcow2"
    PROMPTS=3  # root, csp-pass, csp-container; csp-keyed uses its key file
fi

# Set up the guest after each boot
prepare_guest() {
    vm scp "$HERE/guest-extra-devices.sh" /root/guest-extra-devices.sh
    vm scp "$HERE/guest-session.sh" /root/guest-session.sh
    if [ "$EXTRA_DEVICES" = y ]; then
        passphrase | vm ssh 'sh /root/guest-extra-devices.sh' || fail "couldn't set up the extra devices"
    fi
    if [ "$DESKTOP" = y ]; then
        vm ssh 'sh /root/guest-session.sh wait' || fail "no desktop session"
    fi
}

# (Re)boot the VM. After waking up from S3, the VM firmware doesn't restore
# the ACPI PM I/O base of the emulated ICH9 chipset: then the next suspend
# returns right away and poweroff fails, with or without cryptsetup-suspend.
# A reboot sets it up again, so every suspend gets a freshly booted VM.
fresh_vm() {
    if [ "$(vm status 2>/dev/null || true)" = running ]; then
        vm reboot >/dev/null
    else
        # shellcheck disable=SC2086
        vm boot $BOOT_ARGS >/dev/null
    fi
    prepare_guest
}

suspend_vm() {
    start=$(wc -c <"$DIR/serial.log")
    # the SSH session gets frozen with cryptsetup-suspend; the ServerAlive*
    # options make ssh give up. Kernel messages on the serial console show
    # whether the guest came back right away.
    vm ssh 'dmesg -n 7; systemctl suspend' || true
    vm wait-status suspended --timeout 60 >/dev/null && return 0
    if tail -c +$((start+1)) "$DIR/serial.log" | grep -aq 'Low-level resume complete'; then
        fail "the guest came back right away (ACPI PM registers gone?)"
    fi
    fail "VM didn't suspend"
}

# wait_serial PATTERN COUNT TIMEOUT: wait until PATTERN appeared COUNT times
# on the serial console since $MARK
wait_serial() {
    t=$3
    while [ "$t" -gt 0 ]; do
        n="$(tail -c +$((MARK+1)) "$DIR/serial.log" | grep -ac "$1" || true)"
        [ "$n" -ge "$2" ] && return 0
        sleep 1
        t=$((t-1))
    done
    return 1
}

boot_id() { vm ssh 'cat /proc/sys/kernel/random/boot_id'; }
session_state() { vm ssh 'sh /root/guest-session.sh state'; }
field() { sed -n "s/.*$1=\([^ ]*\).*/\1/p"; }

# locked_cycle NAME: suspend with cryptsetup-suspend, check the memory, wake
# up, check the lock and the passphrase prompts, check the system afterwards
locked_cycle() {
    fresh_vm
    BOOT_ID="$(boot_id)"
    if [ "$DESKTOP" = y ]; then
        BEFORE="$(session_state)"
        echo "desktop before: $BEFORE"
        [ "$(echo "$BEFORE" | field Locked)" = no ] || \
            fail "the session is locked before the suspend, the lock check wouldn't mean anything"
    fi
    suspend_vm
    vm screenshot "$DIR/vt8-$1-suspended.png"
    vm dump-search "$DIR"/keys/*.hex | tee "$DIR/test-$1.txt"
    if grep -v '"full key": 0, "first half": 0, "second half": 0' "$DIR/test-$1.txt"; then
        fail "a volume key is still in memory"
    fi

    MARK=$(wc -c <"$DIR/serial.log")
    vm qmp system_wakeup >/dev/null
    sleep 5
    vm screenshot "$DIR/vt8-$1-prompt.png"
    if vm wait-ssh --timeout 20; then
        fail "SSH works before the passphrase was entered"
    fi
    echo "locked: SSH doesn't respond before the passphrase is entered"
    vm type wrongpassphrase
    sleep 10
    vm screenshot "$DIR/vt8-$1-wrong.png"
    if vm wait-ssh --timeout 10; then
        fail "SSH works after a wrong passphrase"
    fi
    i=1
    while [ $i -le $PROMPTS ]; do
        vm type-passphrase
        wait_serial "cryptsetup-suspend: resumed LUKS device" $i 60 || \
            fail "passphrase $i of $PROMPTS wasn't accepted"
        i=$((i+1))
    done
    vm wait-ssh --timeout 90 || fail "VM didn't come back after entering the passphrase"
    [ "$(boot_id)" = "$BOOT_ID" ] || fail "the VM rebooted instead of resuming"
    echo "resumed without reboot (boot ID $BOOT_ID)"
    sleep 5
    vm screenshot "$DIR/vt8-$1-after.png"

    vm ssh 'set -e
        dmsetup info -c -o name,suspended
        if dmsetup info -c --noheadings -o suspended | grep -q Suspended; then
            echo "a device is still suspended"; exit 1
        fi
        for m in / /mnt/csp-pass /mnt/csp-keyed /mnt/csp-container; do
            if mountpoint -q "$m"; then echo test >"$m/after-resume" && sync && rm "$m/after-resume"; fi
        done
        echo "all filesystems writable"
        # the wrapper logs with systemd-cat, the program to /dev/kmsg: both
        # end up in the journal with the identifier cryptsetup-suspend
        echo "--- journal:"; journalctl -b -o short-monotonic -t cryptsetup-suspend
        journalctl -b -o cat -t cryptsetup-suspend | grep -q "No key available with this passphrase" || { echo "wrong passphrase not logged"; exit 1; }
        echo "--- kernel warnings:"; journalctl -b -k -o cat | grep -A1 "WARNING:" || echo none
        echo "--- systemd-suspend.service:"; journalctl -b -o cat -u systemd-suspend.service | tail -5
        # from the start of the service to the kernel suspend (journald is
        # frozen in between, the kernel log has the real times)
        a="$(journalctl -b -o short-monotonic -u systemd-suspend.service | sed -n "s/^\[ *\([0-9.]*\)\].*Starting systemd-suspend.*/\1/p" | tail -1)"
        b="$(dmesg | sed -n "s/^\[ *\([0-9.]*\)\] PM: suspend entry.*/\1/p" | tail -1)"
        awk -v a="$a" -v b="$b" "BEGIN { printf \"time from systemd-suspend.service start to suspend: %.1f s\n\", b - a }"
        echo "sync_on_suspend: $(cat /sys/power/sync_on_suspend), freeze_filesystems: $(cat /sys/power/freeze_filesystems 2>/dev/null)"
        if [ -e /run/cryptsetup-suspend ]; then echo "chroot left behind"; exit 1; fi
        echo "--- SELinux denials since boot ($(getenforce)):"
        ausearch --input-logs -i -m avc,user_avc -ts boot 2>&1 </dev/null | tail -20 || true'

    if [ "$EXTRA_DEVICES" = y ]; then
        # the container (on a loop device on the root filesystem) must be
        # suspended before and resumed after the root device; csp-keyed is
        # resumed with its key file after the root filesystem is back
        vm ssh "journalctl -b -o cat -t cryptsetup-suspend" >"$DIR/journal-$1.txt"
        s_cont="$(grep -n 'suspended LUKS device csp-container' "$DIR/journal-$1.txt" | head -1 | cut -d: -f1)"
        s_root="$(grep -n "suspended LUKS device $ROOT_NAME" "$DIR/journal-$1.txt" | head -1 | cut -d: -f1)"
        r_root="$(grep -n "resumed LUKS device $ROOT_NAME" "$DIR/journal-$1.txt" | head -1 | cut -d: -f1)"
        r_cont="$(grep -n 'resumed LUKS device csp-container' "$DIR/journal-$1.txt" | head -1 | cut -d: -f1)"
        [ -n "$s_cont" ] && [ -n "$s_root" ] && [ "$s_cont" -lt "$s_root" ] || \
            fail "csp-container wasn't suspended before $ROOT_NAME"
        [ -n "$r_root" ] && [ -n "$r_cont" ] && [ "$r_root" -lt "$r_cont" ] || \
            fail "csp-container wasn't resumed after $ROOT_NAME"
        grep -q "resumed LUKS device csp-keyed using key file" "$DIR/journal-$1.txt" || \
            fail "csp-keyed wasn't resumed with its key file"
        echo "order: csp-container suspended before and resumed after $ROOT_NAME, csp-keyed resumed with its key file"
    fi

    if [ "$DESKTOP" = y ]; then
        AFTER="$(session_state)"
        echo "desktop after: $AFTER"
        [ "$(echo "$AFTER" | field activeVT)" = "tty$(echo "$AFTER" | field VTNr)" ] || \
            fail "the display didn't return to the desktop session"
        echo "the display is back on the desktop session's VT"
        LOCKED_AFTER="$(echo "$AFTER" | field Locked)"
    fi
}

step "boot"
if [ "$(vm status 2>/dev/null || true)" = running ]; then
    # start QEMU again with this test's options
    vm ssh sync || true
    vm quit >/dev/null 2>&1 || true
    sleep 2
fi
fresh_vm

step "system information"
vm ssh 'uname -r; rpm -q systemd cryptsetup kbd; getenforce
        echo "mem_sleep: $(cat /sys/power/mem_sleep)"
        echo "freeze_filesystems: $(cat /sys/power/freeze_filesystems 2>/dev/null)"
        lsblk -o NAME,TYPE,FSTYPE,MOUNTPOINTS'

step "read the volume keys"
rm -rf "$DIR/keys" && mkdir -m 700 "$DIR/keys"
ROOT_NAME="$(vm ssh 'lsblk -nrso NAME,TYPE "$(findmnt -nvo SOURCE /)" | awk '\''$2 == "crypt" { print $1; exit }'\''')"
[ -n "$ROOT_NAME" ] || fail "the root filesystem isn't on a LUKS device"
DEV="$(vm ssh "cryptsetup status $ROOT_NAME | sed -n 's/^ *device: *//p'")"
echo "root LUKS device: $ROOT_NAME on $DEV"
passphrase | vm ssh "cryptsetup luksDump --dump-volume-key -q --key-file - $DEV" \
    | sed -n '/^\(MK dump\|Volume key\):/,$p' | sed 's/^[^:]*://' | tr -dc '0-9a-f' >"$DIR/keys/root.hex"
if [ "$EXTRA_DEVICES" = y ]; then
    passphrase | vm ssh 'sh /root/guest-extra-devices.sh keys' | while read -r name key; do
        printf '%s' "$key" >"$DIR/keys/$name.hex"
    done
fi
for k in "$DIR"/keys/*.hex; do
    [ "$(wc -c <"$k")" -ge 64 ] || fail "couldn't read the volume key ${k##*/}"
done
echo "keys: $(cd "$DIR/keys" && echo *.hex)"

if [ "${SKIP_CONTROL:-}" != "y" ]; then
    step "control: suspend without cryptsetup-suspend"
    vm ssh 'dnf -y -q remove cryptsetup-suspend >/dev/null 2>&1 || true; ! rpm -q cryptsetup-suspend'
    BOOT_ID="$(boot_id)"
    suspend_vm
    vm dump-search "$DIR"/keys/*.hex | tee "$DIR/control.txt"
    grep -q '^root.hex: .*"first half": [1-9]' "$DIR/control.txt" || \
        fail "the key wasn't found without cryptsetup-suspend, the memory search doesn't work"
    vm qmp system_wakeup >/dev/null
    vm wait-ssh --timeout 60 || fail "VM didn't wake up"
    [ "$(boot_id)" = "$BOOT_ID" ] || fail "the VM rebooted"
fi

step "build, lint and install the RPM"
rm -rf "$DIR/src" && cp -r "$SRC" "$DIR/src"
(cd "$DIR/src" && make clean >/dev/null && make dist >/dev/null)
vm scp "$DIR/src/cryptsetup-suspend-$VERSION.tar.gz" /root/
vm ssh "set -e; cd /root; rm -rf rpmbuild
        rpmbuild -ta cryptsetup-suspend-$VERSION.tar.gz >rpmbuild.log 2>&1 || { tail -30 rpmbuild.log; exit 1; }
        grep -E '^(\\+ make check|sh -n)' rpmbuild.log || true
        rpmlint rpmbuild/SRPMS/cryptsetup-suspend-$VERSION-*.src.rpm rpmbuild/RPMS/x86_64/cryptsetup-suspend-$VERSION-*.rpm || true
        dnf -y -q install rpmbuild/RPMS/x86_64/cryptsetup-suspend-$VERSION-*.x86_64.rpm
        sed -i 's/^UNLOCK_SESSIONS=.*//' /etc/cryptsetup-suspend.conf
        rpm -q cryptsetup-suspend"

step "suspend with cryptsetup-suspend"
locked_cycle default

if [ "$DESKTOP" = y ]; then
    LOCKED_DEFAULT="$LOCKED_AFTER"
    step "suspend with UNLOCK_SESSIONS=\"true\""
    vm ssh 'echo "UNLOCK_SESSIONS=\"true\"" >>/etc/cryptsetup-suspend.conf'
    locked_cycle unlock
    vm ssh "sed -i 's/^UNLOCK_SESSIONS=.*//' /etc/cryptsetup-suspend.conf"
    echo "session locked after resume: $LOCKED_DEFAULT by default, $LOCKED_AFTER with UNLOCK_SESSIONS=\"true\""
    if [ "$LOCKED_DEFAULT" = yes ]; then
        [ "$LOCKED_AFTER" = no ] || fail "UNLOCK_SESSIONS=\"true\" didn't unlock the session"
    else
        echo "(the desktop didn't lock the session on suspend, so UNLOCK_SESSIONS can't be checked)"
    fi
fi

step "PASS"
