#!/bin/sh
# Runs in the test VM (as root) for run-test.sh EXTRA_DEVICES=y: sets up and
# opens three more LUKS2 devices next to the root device, on the second disk
# /dev/vdb and in a container file on the root filesystem:
#
#   csp-pass       /dev/vdb1, passphrase
#   csp-keyed      /dev/vdb2, key file on the root filesystem, in /etc/crypttab
#   csp-container  /root/csp-container.img (loop device), passphrase
#
# Each gets an ext4 filesystem mounted at /mnt/<name>. The passphrase (the
# same as the root device's) is read from stdin. With "keys DIR", prints the
# volume keys instead, one "NAME HEX" line per device.
#
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright © 2026 Janik Besendorf <janik@besendorf.org>
# Assisted-by: Claude Opus 5.5

set -eu
PASS="$(cat)"
KEY=/etc/cryptsetup-keys.d/csp-keyed.key
IMG=/root/csp-container.img
pass() { printf '%s' "$PASS"; }

volume_key() { # DEVICE KEYFILE
    cryptsetup luksDump --dump-volume-key -q --key-file "$2" "$1" \
        | sed -n '/^\(MK dump\|Volume key\):/,$p' | sed 's/^[^:]*://' | tr -dc '0-9a-f'
}

if [ "${1:-}" = keys ]; then
    printf '%s' "$PASS" >/run/csp-pass
    echo "csp-pass $(volume_key /dev/vdb1 /run/csp-pass)"
    echo "csp-keyed $(volume_key /dev/vdb2 "$KEY")"
    echo "csp-container $(volume_key "$IMG" /run/csp-pass)"
    rm -f /run/csp-pass
    exit 0
fi

if ! cryptsetup isLuks /dev/vdb1 2>/dev/null; then
    printf 'label: gpt\n,512MiB\n,\n' | sfdisk -q /dev/vdb
    udevadm settle
    pass | cryptsetup luksFormat -q --type luks2 --key-file - /dev/vdb1
    mkdir -p "${KEY%/*}"
    (umask 077 && head -c 64 /dev/urandom >"$KEY")
    cryptsetup luksFormat -q --type luks2 --key-file "$KEY" /dev/vdb2
    truncate -s 128M "$IMG"
    pass | cryptsetup luksFormat -q --type luks2 --key-file - "$IMG"
fi
grep -q '^csp-keyed ' /etc/crypttab || echo "csp-keyed /dev/vdb2 $KEY noauto" >>/etc/crypttab

[ -e /dev/mapper/csp-pass ] || pass | cryptsetup open --key-file - /dev/vdb1 csp-pass
[ -e /dev/mapper/csp-keyed ] || cryptsetup open --key-file "$KEY" /dev/vdb2 csp-keyed
[ -e /dev/mapper/csp-container ] || pass | cryptsetup open --key-file - "$IMG" csp-container
for name in csp-pass csp-keyed csp-container; do
    blkid "/dev/mapper/$name" >/dev/null || mkfs.ext4 -q "/dev/mapper/$name"
    mkdir -p "/mnt/$name"
    mountpoint -q "/mnt/$name" || mount "/dev/mapper/$name" "/mnt/$name"
done
