#!/bin/sh
# Install a desktop in a test VM and log the user "tester" in automatically,
# for run-test.sh DESKTOP=y.
#
#   gnome: GNOME with GDM (as on Fedora Workstation)
#   xfce:  Xfce with LightDM (as in Fedora's Xfce spin and Qubes OS dom0)
#
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright © 2026 Janik Besendorf <janik@besendorf.org>
# Assisted-by: Claude Opus 5.5
#
# Usage: setup-desktop.sh WORKDIR gnome|xfce
# The VM must be running (vm.py boot). tester's password is written to
# WORKDIR/user-pass.txt. Reboot the VM afterwards.

set -eu
DIR="$(cd "$1" && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
vm() { python3 "$HERE/vm.py" --dir "$DIR" "$@"; }

case "${2:-}" in
    gnome)
        PKGS="@gnome-desktop gdm"
        AUTOLOGIN='mkdir -p /etc/gdm
            printf "[daemon]\nAutomaticLoginEnable=True\nAutomaticLogin=tester\n" >/etc/gdm/custom.conf'
        ;;
    xfce)
        PKGS="@xfce-desktop lightdm lightdm-gtk"
        AUTOLOGIN='mkdir -p /etc/lightdm/lightdm.conf.d
            printf "[Seat:*]\nautologin-user=tester\nautologin-session=xfce\n" \
                >/etc/lightdm/lightdm.conf.d/50-csp-autologin.conf
            getent group autologin >/dev/null || groupadd -r autologin
            usermod -aG autologin tester
            systemctl disable gdm.service sddm.service 2>/dev/null || true
            systemctl enable lightdm.service'
        ;;
    *)
        echo "usage: $0 WORKDIR gnome|xfce" >&2
        exit 1
        ;;
esac

umask 077
[ -f "$DIR/user-pass.txt" ] || head -c 18 /dev/urandom | base64 | tr -d '/+=' | head -c 16 >"$DIR/user-pass.txt"

vm ssh "set -e
    dnf -y -q install $PKGS
    id tester >/dev/null 2>&1 || useradd -m tester
    $AUTOLOGIN
    systemctl set-default graphical.target"
tr -d '\n' <"$DIR/user-pass.txt" | vm ssh 'p="$(cat)"; echo "tester:$p" | chpasswd'
if [ "$2" = xfce ]; then
    # Turn off xfce4-screensaver's idle activation, so that run-test.sh only
    # sees the lock on suspend. Everything else stays at the defaults.
    vm ssh 'set -e
        d=~tester/.config/xfce4/xfconf/xfce-perchannel-xml
        install -d -o tester -g tester -m 700 ~tester/.config ~tester/.config/xfce4 ~tester/.config/xfce4/xfconf "$d"
        cat >"$d/xfce4-screensaver.xml"
        chown tester:tester "$d/xfce4-screensaver.xml"' <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfce4-screensaver" version="1.0">
  <property name="saver" type="empty">
    <property name="idle-activation" type="empty">
      <property name="enabled" type="bool" value="false"/>
    </property>
  </property>
</channel>
EOF
fi
echo "desktop installed, reboot the VM"
