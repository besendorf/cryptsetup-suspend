# cryptsetup-suspend for Fedora

Suspend all LUKS devices when the system suspends to RAM, which wipes their
volume keys from memory, and ask for the passphrases on wakeup. This protects
the keys against attacks that read the memory of a suspended machine
(cold-boot and DMA attacks).

It's meant for any Fedora system with LUKS-encrypted disks. It was tested
in Fedora 45 VMs with the default Workstation layout (btrfs on LUKS), thin
LVM on LUKS, additional LUKS disks (with a passphrase or a key file) and a
LUKS container file, with GNOME, with Xfce and without a desktop (see
"Testing in a VM"). It hasn't been tested on real hardware yet. Qubes OS
dom0, which is based on Fedora, is another target (see "Qubes OS").

This is a port of Debian's [`cryptsetup-suspend`][debian] package (Debian
cryptsetup 2:2.8.9-1) to Fedora. The port was started from
[QubesOS/qubes-issues#2890](https://github.com/QubesOS/qubes-issues/issues/2890).

[debian]: https://salsa.debian.org/cryptsetup-team/cryptsetup/-/tree/debian/latest/debian/scripts/suspend

## Installing

Builds for Fedora 43, 44, 45 and rawhide (x86_64 and aarch64) are in the
[besendorf/cryptsetup-suspend](https://copr.fedorainfracloud.org/coprs/besendorf/cryptsetup-suspend/)
Copr repository:

```sh
sudo dnf copr enable besendorf/cryptsetup-suspend
sudo dnf install cryptsetup-suspend
```

Copr is not part of Fedora itself; the package isn't in the official
Fedora repositories yet. To build it yourself, see "Building". aarch64
builds are compiled but haven't been tested.

## Usage

Install the package and suspend as usual: from the desktop, by closing the
lid or with `systemctl suspend`. On wakeup the
screen switches to virtual terminal 8 and asks for the passphrase of each
suspended LUKS device. Devices with a key file in `/etc/crypttab` are
resumed with it, without a prompt (unless `/`, `/usr`, `/etc` or the key file is
stored on that device). Then the display returns to the desktop.

The desktop's own lock screen still comes up after that, so you may have to
unlock twice. To skip it, set `UNLOCK_SESSIONS="true"` in
`/etc/cryptsetup-suspend.conf`. The wrapper then requests that all sessions
unlock (`loginctl unlock-sessions`) only after a successful suspend and
resume with at least one passphrase verified by the helper. A key-file-only
resume leaves sessions locked. This was tested with GNOME and
xfce4-screensaver.

## How it works

A drop-in for `systemd-suspend.service` replaces `systemd-sleep` with
`cryptsetup-suspend-wrapper`, run on VT 8 with `openvt`. The wrapper:

1. finds the active LUKS mappings in sysfs, ordering devices stacked on other
   LUKS devices first;
2. sets up a minimal chroot on a ramfs in `/run/cryptsetup-suspend` holding
   only the `cryptsetup-suspend` program and its shared libraries;
3. runs the `system-sleep` pre hooks and freezes all cgroups except its own;
4. runs `cryptsetup-suspend --resume` in the chroot, which `luksSuspend`s the
   devices, writes `mem` to `/sys/power/state` and, after wakeup, prompts for
   the passphrases and resumes the devices;
5. resumes devices with key files and any devices stacked on them in
   dependency order, prompting for passphrases where needed;
6. thaws the cgroups, runs the post hooks and removes the chroot.

See `man 7 cryptsetup-suspend`.

If a header cannot be loaded or the dependencies form a cycle, the
operation stops before suspending any mapping. If suspending a device
fails, the machine stays awake and the wrapper and helper recover the
devices already suspended. Recovery can still require passphrases.

## Differences from the Debian version

Fedora uses dracut instead of initramfs-tools and has none of Debian's
cryptsetup shell helpers (`/lib/cryptsetup/functions`, `askpass`), so:

- **No unpacked initramfs.** Debian extracts the initramfs into a ramfs and
  chroots into it, to use its shell, `cryptsetup` and `askpass` for resuming.
  The port builds a much smaller chroot (about 10 MB) with only
  `cryptsetup-suspend` and the libraries `ldd` reports. It doesn't depend on
  what dracut put into the image or on its compression format, and nothing is
  unpacked from `/boot`.
- **Resuming is done by `cryptsetup-suspend` itself** (new `--resume` and
  `--no-resume` options; without them it behaves like the Debian program). It
  reads the passphrase from the terminal with echo off and calls
  `crypt_resume_by_passphrase()`, retrying until it succeeds.
- **Devices are found in sysfs** (`/sys/block/dm-*/dm/uuid` starting with
  `CRYPT-LUKS1-` or `CRYPT-LUKS2-`) instead of through `/etc/crypttab`. So
  devices unlocked by `rd.luks.*` options or by hand are covered too.
  `/etc/crypttab` is only read to find key files.
- **Key file devices**: Debian resumes devices that aren't in the initramfs
  with their crypttab settings after the root filesystem is back. The port
  does that for devices with a key file in `/etc/crypttab`, unless `/`,
  `/usr`, `/etc` or the key file itself is stored on that device.
- **`PrivateMounts=yes`** in the drop-in keeps the chroot's mounts out of the
  host's mount namespace. The `system-shutdown` cleanup script and the
  `KEEP_INITRAMFS` setting are gone; building the chroot takes well under a
  second.
- **`/sys/power/state` write errors no longer abort** the program before
  resuming the devices.
- **`/sys/power/freeze_filesystems` is turned off** during the suspend, like
  `sync_on_suspend`, and restored afterwards. Recent kernels can
  freeze all filesystems before suspending, which would write to (and wait
  for) the filesystems on the suspended devices.
- **The memory reservation for the Argon2 PBKDF is now really allocated.** The
  Debian program passes a size in KiB to `malloc()`, which takes bytes, so it
  only reserves 1/1024 of the intended amount. The port reserves the full
  amount and releases it right before resuming the devices. Reported to
  Debian as [#1156923](https://bugs.debian.org/1156923).
- **The kernel crypto API modules** (`af_alg`, `algif_skcipher`,
  `algif_hash`) are loaded before suspending, since they can't be loaded from
  the suspended disk when the keyslots are decrypted. (Fedora's kernel has
  them built in; this is for other kernel configurations.)
- **Stacking order** comes from sysfs (`slaves` and loop backing files)
  and the filesystems holding key files. The wrapper uses `tsort` from
  coreutils to order devices so that a LUKS container on encrypted storage
  is suspended before that storage and resumed after it.
- **Messages also go to `/dev/kmsg`**, so they show up in the journal after
  resume (`journalctl -t cryptsetup-suspend`), although journald is frozen
  while the program runs.
- Paths follow Fedora: `/usr/libexec/cryptsetup-suspend/`,
  `/etc/cryptsetup-suspend.conf`, hooks from `/usr/lib/systemd/system-sleep/`
  (the only directory Fedora's `systemd-sleep` runs them from). A failing hook
  is logged and doesn't stop the suspend, as with `systemd-sleep`.

## Building

```sh
make
make check
sudo make install
```

Build dependencies: a C compiler, `make`, `pkg-config` and
`cryptsetup-devel`. Runtime dependencies: `cryptsetup`, `kbd` (for `openvt`),
`coreutils`, `util-linux`, `glibc-common` (for `ldd`), `kmod` and systemd.

`make check` exercises failure recovery, prompt handling, device ordering
and VM assertions with temporary files and simulated devices. It needs no
root privileges or VM.

To build and install the RPM on Fedora (needs `rpm-build` besides the build
dependencies):

```sh
make dist
rpmbuild -ta cryptsetup-suspend-0.1.0.tar.gz
sudo dnf install ~/rpmbuild/RPMS/x86_64/cryptsetup-suspend-0.1.0-1.fc*.x86_64.rpm
```

## Testing in a VM

`tests/vm/` holds the scripts used to test the port in a QEMU/KVM VM:

- `install-vm.sh WORKDIR [RELEASE]` installs Fedora (default 45) from the
  netinstall kernel with a kickstart, with the root filesystem on LUKS2:
  btrfs (the default, as on Fedora Workstation), or `LAYOUT=lvm` or
  `LAYOUT=thinp` (thin LVM, which Qubes OS dom0 also uses). It generates a
  random LUKS passphrase and an SSH key for root in `WORKDIR`.
- `vm.py --dir WORKDIR …` boots the VM (unlocking LUKS over the serial
  console), runs commands over SSH, waits for the guest to suspend, wakes it
  up, types on its keyboard, takes screenshots and dumps the guest memory to
  look for volume keys. To run several VMs at once, put a different SSH port
  into `WORKDIR/ssh-port`.
- `setup-desktop.sh WORKDIR gnome|xfce` installs GNOME with GDM (as on
  Fedora Workstation) or Xfce with LightDM (as in Fedora's Xfce spin and
  Qubes OS dom0) and logs a user in automatically.
- `run-test.sh WORKDIR SRCDIR` runs the whole test. `EXTRA_DEVICES=y` adds
  three LUKS devices (passphrase on a second disk, key file in
  `/etc/crypttab`, container file on the root filesystem); `DESKTOP=y`
  checks a desktop session and `UNLOCK_SESSIONS`. See the comment at the top
  of the script.

The test compares a suspend without the package (the volume key must be
found in the memory dump, which shows the search works) with a suspend with
the package installed (it must not be found). It searches the dump for the
64-byte XTS key and for each 32-byte half (the AES key schedules start with
those). After wakeup it checks that the system stays locked until the
passphrase is typed on VT 8, that a wrong passphrase is rejected and that
the system resumes without a reboot (same boot ID).

Results of the last run (2026-12-09; Fedora 45, kernel 7.2.11-300.fc45,
systemd 262, cryptsetup 2.8.8, SELinux enforcing; LUKS2 with btrfs `/` and
`/home`; 3 GB RAM):

- without the package, both halves of the volume key were found in the
  memory of the suspended VM; with the package, neither the key nor a half;
- after wakeup, SSH didn't respond until the passphrase was typed on VT 8; a
  wrong passphrase was rejected and logged, the right one resumed the
  system without a reboot;
- afterwards the device was active and writable, `sync_on_suspend` was
  restored, the chroot was gone and there were no SELinux denials;
- the kernel logged the `WARNING` described under "Known limitations".

Further runs on the same day, all passed, `rpmlint` clean:

- `EXTRA_DEVICES=y` (btrfs): all four volume keys were in memory without
  the package and none with it. The container was suspended before and
  resumed after the root device, the key file device was resumed with its
  key file, and the three passphrase devices were resumed from the prompt.
- `LAYOUT=thinp` (thin LVM on LUKS, ext4 `/`): key wiped, locked until the
  passphrase, resumed without reboot, no kernel `WARNING`.
- `DESKTOP=y` with GNOME/GDM (Wayland, btrfs, 4 GB): the display returned
  to the session's VT. The session was locked after resume by default and
  unlocked with `UNLOCK_SESSIONS="true"`.
- `DESKTOP=y` with Xfce/LightDM (X11, thin LVM, xfce4-screensaver 4.20 with
  its default settings): the display returned to the session's VT. The
  screen was locked after resume by default and unlocked with
  `UNLOCK_SESSIONS="true"`. xfce4-screensaver takes a sleep delay inhibitor
  and locks on logind's `PrepareForSleep`, before the wrapper freezes the
  user's processes. It doesn't set logind's `LockedHint`, so the test asks
  xfce4-screensaver itself.
- The test also measures the time from the start of
  `systemd-suspend.service` to the kernel's suspend: 1.5 to 1.9 s on the
  thin LVM VM (the wrapper about 1.1 s, the program about 0.6 s). One
  earlier run on that VM took 56 s; that didn't happen again in three later
  measurements, and the cause is unknown.

Not tested yet: other screen lockers (`light-locker`, `xscreensaver`), real
hardware and Qubes OS dom0.

QEMU notes:

- S3 has to be enabled on the q35 machine with
  `-global ICH9-LPC.disable_s3=0`.
- `-global ICH9-LPC.noreboot=on` is needed: waking from S3 resets the ICH9
  chipset (see the next point), and its TCO watchdog then resets the VM about
  a minute after every wakeup, with or without this package. This is QEMU
  issue [#3505](https://gitlab.com/qemu-project/qemu/-/work_items/3505): it
  started with QEMU 10.2, where the watchdog's "No Reboot" bit defaults to
  off.
- Only the first suspend after boot works (QEMU 11.1.3 with its SeaBIOS).
  After waking up from S3, the firmware doesn't restore the ACPI PM I/O base
  (`PMBASE`, 0x40) and ACPI enable bit (`ACPI_CNTL`, 0x44) in the ICH9 LPC
  config space; QEMU's wakeup reset clears them. The guest then can't reach
  its PM1 registers: the next suspend returns after a few milliseconds and
  poweroff ends in a kernel panic, with or without this package. A reboot
  sets them up again, so `run-test.sh` reboots the VM before each suspend.
  Probably the same cause as #3505, but that issue only describes the
  watchdog reset.

## Known limitations

- Only LUKS devices are handled; keys of plain dm-crypt, TrueCrypt or
  BitLocker mappings stay in memory (a warning is logged).
- Resuming only supports passphrases and key files. Devices unlocked with a
  TPM2, FIDO2 or PKCS#11 token need a passphrase keyslot.
- Only suspend is covered, not hibernate, hybrid sleep or
  suspend-then-hibernate (the same as in Debian).
- The prompt needs a virtual terminal (`openvt`).
- Firmware that drivers load on resume can't be read from a suspended root
  filesystem. Debian copies all of `/lib/firmware` into its chroot for this
  ([mejo/cryptsetup-suspend#38](https://salsa.debian.org/mejo/cryptsetup-suspend/issues/38)).
  The port doesn't: on Fedora that would mean hundreds of MB of RAM, and the
  kernel's firmware loader reads files relative to the root of PID 1
  (`kernel_read_file_from_path_initns()`), not from the chroot. This needs
  to be checked on real hardware.
- With Linux 7.2, waking up logs a harmless `WARNING` in `may_unfreeze()`
  (`fs/super.c`) when a filesystem sits directly on a LUKS device (the
  default btrfs layout): `luksSuspend` freezes that filesystem from
  userspace, and the kernel's suspend code calls `filesystems_thaw()` even
  when `freeze_filesystems` is off. The kernel refuses that thaw, so the
  filesystem stays frozen until `luksResume`. A fix is already in the
  Linux VFS tree, so the warning should go away with a later kernel
  release. With LVM on LUKS there is no warning: `luksSuspend` only freezes
  a filesystem on the LUKS device itself, so filesystems on logical volumes
  aren't frozen. They're synced before the devices are suspended, and the
  kernel freezes the tasks and writeback workers that could write to them.
- FIPS mode is untested: the chroot doesn't contain OpenSSL's FIPS provider.
- Device names with whitespace aren't supported (crypttab doesn't allow them
  either).

## Fedora packaging status

`cryptsetup-suspend.spec` builds the package. `Source0:` expects the
repository at <https://github.com/besendorf/cryptsetup-suspend> with a tag
`v0.1.0`. Before submitting it for review, check the spec and the `rpmlint`
output yourself: the Fedora AI policy doesn't allow an AI to be the final
judge of a contribution.

## Qubes OS

Qubes OS dom0 is based on Fedora, so the same package is meant to be used
there too
([QubesOS/qubes-issues#2890](https://github.com/QubesOS/qubes-issues/issues/2890)).
Qubes OS takes community packages through its
[contributed packages][qubes-contrib] process: the code lives in a GitHub
repository that the QubesOS-contrib organization forks, commits and tags
are signed, and the request is an issue titled `[Contribution]
cryptsetup-suspend` in qubes-issues. Discuss it on qubes-devel first.
Qubes Builder v2 also needs a `.qubesbuilder` file that lists the spec
under `host:` (dom0) and `version`/`rel` files, as in the
[qubes-skeleton](https://github.com/QubesOS-contrib/qubes-skeleton)
example. They aren't in this repository yet because the Qubes build
couldn't be tested here.

The VM tests include a thin LVM on LUKS root with Xfce and LightDM, which
is close to the dom0 layout, but not dom0 itself. Untested and specific to
dom0: suspend under Xen, Qubes OS's own suspend handling for the running
qubes (`system-sleep` hooks run before the devices are suspended and after
they're resumed, and qubesd is frozen while the passphrase is asked), and
dom0's older Fedora release.

[qubes-contrib]: https://doc.qubes-os.org/en/latest/developer/general/package-contributions.html

## AI assistance

The Fedora port was written with AI assistance (Claude Opus 5.5), following
the [Fedora AI-Assisted Contributions Policy][policy]. Files that contain
AI-assisted changes say so with an `Assisted-by:` line, and commits should
carry an `Assisted-by:` trailer. The contributor who submits this code is
its author and is responsible for it.

[policy]: https://docs.fedoraproject.org/en-US/council/policy/ai-contribution-policy/

## License

The C program is GPL-3.0-or-later, the wrapper script and the Debian
packaging files it's based on are GPL-2.0-or-later. See `NOTICE` for the
origin and authors of each file.
