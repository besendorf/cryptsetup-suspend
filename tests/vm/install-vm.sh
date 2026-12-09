#!/bin/sh
# Install a Fedora test VM for cryptsetup-suspend from the netinstall kernel
# with a kickstart. The root filesystem is on LUKS2: btrfs (the Fedora
# default), LVM, or thin LVM (also used by Qubes OS dom0), chosen with
# LAYOUT.
#
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright © 2026 Janik Besendorf <janik@besendorf.org>
# Assisted-by: Claude Opus 5.5
#
# Usage: [LAYOUT=btrfs|lvm|thinp] install-vm.sh WORKDIR [FEDORA_RELEASE]
# Needs qemu-system-x86_64 with KVM, curl, cpio, ssh-keygen. Generates a
# random LUKS passphrase (WORKDIR/luks-pass.txt) and an SSH key for root
# (WORKDIR/id_ed25519). Then use vm.py --dir WORKDIR boot.

set -eu
DIR="$1"
REL="${2:-45}"
LAYOUT="${LAYOUT:-btrfs}"
case "$LAYOUT" in
    btrfs|lvm|thinp) ;;
    *) echo "LAYOUT must be btrfs, lvm or thinp" >&2; exit 1 ;;
esac
MIRROR="https://download.fedoraproject.org/pub/fedora/linux/releases/$REL/Everything/x86_64/os"

mkdir -p "$DIR"
cd "$DIR"
umask 077

curl -sSfL -o treeinfo "$MIRROR/.treeinfo"
for f in vmlinuz initrd.img; do
    want="$(sed -n "s|^images/pxeboot/$f = sha256:||p" treeinfo)"
    if [ ! -f "$f" ] || ! echo "$want  $f" | sha256sum -c --quiet; then
        curl -sSfL --retry 5 -C - -o "$f" "$MIRROR/images/pxeboot/$f" || \
            curl -sSfL --retry 5 -o "$f" "$MIRROR/images/pxeboot/$f"
        echo "$want  $f" | sha256sum -c --quiet
    fi
done

[ -f luks-pass.txt ] || head -c 18 /dev/urandom | base64 | tr -d '/+=' | head -c 20 >luks-pass.txt
[ -f id_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -C csp-test -f id_ed25519

cat >ks.cfg <<KS
text
lang en_US.UTF-8
keyboard us
timezone UTC --utc
network --bootproto=dhcp --activate --hostname=csp-test
url --mirrorlist="https://mirrors.fedoraproject.org/mirrorlist?repo=fedora-$REL&arch=x86_64"
repo --name=updates --mirrorlist="https://mirrors.fedoraproject.org/mirrorlist?repo=updates-released-f$REL&arch=x86_64"
rootpw --lock
sshkey --username=root "$(cat id_ed25519.pub)"
zerombr
clearpart --all --initlabel --disklabel=gpt
bootloader --timeout=1 --append="console=tty0 console=ttyS0,115200n8"
autopart --type=$LAYOUT --encrypted --luks-version=luks2 --passphrase=$(cat luks-pass.txt)
selinux --enforcing
firewall --enabled --service=ssh
services --enabled=sshd
firstboot --disable
reboot
%packages
@core
kbd
cryptsetup
openssh-server
gcc
make
rpm-build
rpmlint
cryptsetup-devel
pkgconf-pkg-config
systemd-rpm-macros
policycoreutils
%end
KS

rm -rf ksroot && mkdir ksroot && cp ks.cfg ksroot/
(cd ksroot && echo ks.cfg | cpio -o -H newc --quiet >../ks.cpio)
cat initrd.img ks.cpio >initrd-ks.img
rm -rf ksroot ks.cpio
[ -f disk.qcow2 ] || qemu-img create -q -f qcow2 disk.qcow2 20G

# the installer loads its ~1 GB stage2 image into RAM: give it 4 GB
qemu-system-x86_64 -enable-kvm -machine q35 -cpu host -smp 4 -m 4096 \
    -drive file=disk.qcow2,if=virtio,format=qcow2,cache=unsafe \
    -kernel vmlinuz -initrd initrd-ks.img \
    -append "inst.ks=file:/ks.cfg inst.text console=ttyS0,115200n8 inst.stage2=$MIRROR/" \
    -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
    -display none -monitor none -serial file:install-serial.log -no-reboot

grep -q 'reboot: Restarting system' install-serial.log
