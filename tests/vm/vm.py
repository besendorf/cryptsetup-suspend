#!/usr/bin/python3
# Drive a QEMU/KVM test VM for cryptsetup-suspend: boot it (unlocking LUKS
# over the serial console), run commands over SSH, suspend/wake it, type on
# its keyboard, take screenshots and search its memory for a key.
#
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright © 2026 Janik Besendorf <janik@besendorf.org>
# Assisted-by: Claude Opus 5.5
#
# All state lives in the work directory (--dir, default $CSP_VM_DIR or
# ./vm): disk.qcow2, id_ed25519 (SSH key for root), luks-pass.txt (LUKS
# passphrase of the test VM), sockets and logs. The SSH port forwarded to
# the guest is 22522, or the number in WORKDIR/ssh-port (to run several VMs
# at once).

import argparse
import json
import mmap
import os
import socket
import subprocess
import sys
import time

DEFAULT_SSH_PORT = 22522
SSH_OPTS = ["-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
            "-o", "ConnectTimeout=5", "-o", "BatchMode=yes", "-o", "LogLevel=ERROR",
            # give up on sessions that get frozen by the suspend
            "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2"]


class VM:
    def __init__(self, workdir):
        self.dir = os.path.abspath(workdir)
        self.qmp_path = os.path.join(self.dir, "qmp.sock")
        self.serial_path = os.path.join(self.dir, "serial.sock")
        self.serial_log = os.path.join(self.dir, "serial.log")
        self.pidfile = os.path.join(self.dir, "qemu.pid")
        try:
            with open(self.path("ssh-port")) as f:
                self.ssh_port = int(f.read())
        except FileNotFoundError:
            self.ssh_port = DEFAULT_SSH_PORT

    def path(self, name):
        return os.path.join(self.dir, name)

    def passphrase(self):
        with open(self.path("luks-pass.txt")) as f:
            return f.read().strip()

    # -- QEMU -------------------------------------------------------------

    def start(self, memory, extra=()):
        for p in (self.qmp_path, self.serial_path):
            if os.path.exists(p):
                os.unlink(p)
        cmd = [
            "qemu-system-x86_64", "-enable-kvm", "-machine", "q35", "-cpu", "host",
            "-smp", "2", "-m", str(memory),
            # enable S3 (suspend to RAM) in the guest's ACPI tables
            "-global", "ICH9-LPC.disable_s3=0",
            # Waking up from S3 resets the emulated chipset, which clears the
            # NO_REBOOT bit the guest's iTCO_wdt driver set: the TCO timer
            # then resets the VM about a minute after every wakeup (with or
            # without cryptsetup-suspend). Keep the TCO from rebooting.
            "-global", "ICH9-LPC.noreboot=on",
            "-drive", "file=%s,if=virtio,format=qcow2" % self.path("disk.qcow2"),
            "-netdev", "user,id=n0,hostfwd=tcp:127.0.0.1:%d-:22" % self.ssh_port,
            "-device", "virtio-net-pci,netdev=n0",
            "-vga", "std", "-display", "none",
            "-chardev", "socket,id=ser0,path=%s,server=on,wait=off,logfile=%s,logappend=on"
                % (self.serial_path, self.serial_log),
            "-serial", "chardev:ser0",
            "-qmp", "unix:%s,server=on,wait=off" % self.qmp_path,
            "-daemonize", "-pidfile", self.pidfile,
        ] + list(extra)
        subprocess.run(cmd, check=True)

    def qmp(self, command, **arguments):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect(self.qmp_path)
        f = s.makefile("rw")
        json.loads(f.readline())  # greeting
        f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n")
        f.flush()
        json.loads(f.readline())
        msg = {"execute": command}
        if arguments:
            msg["arguments"] = arguments
        f.write(json.dumps(msg) + "\n")
        f.flush()
        while True:
            resp = json.loads(f.readline())
            if "event" in resp:
                continue
            s.close()
            if "error" in resp:
                raise RuntimeError("QMP %s: %s" % (command, resp["error"]))
            return resp["return"]

    def running(self):
        try:
            with open(self.pidfile) as f:
                os.kill(int(f.read()), 0)
            return True
        except (FileNotFoundError, ValueError, ProcessLookupError):
            return False

    def poweroff(self, timeout):
        """Shut the guest down; QEMU exits. Kill QEMU after the timeout."""
        self.ssh("systemctl poweroff")
        end = time.time() + timeout
        while time.time() < end:
            if not self.running():
                return True
            time.sleep(1)
        self.qmp("quit")
        return False

    def unlock(self, start):
        """Wait for the LUKS prompt on the serial console after offset start,
        enter the passphrase and wait for SSH."""
        if self.wait_serial("assphrase", 180, start) < 0:
            sys.exit("no passphrase prompt on the serial console")
        time.sleep(2)
        self.serial_send(self.passphrase() + "\n")
        if not self.wait_ssh(300):
            sys.exit("SSH didn't come up")

    def status(self):
        return self.qmp("query-status")["status"]

    def wait_status(self, wanted, timeout):
        end = time.time() + timeout
        while time.time() < end:
            st = self.status()
            if st == wanted:
                return True
            time.sleep(0.5)
        return False

    # -- serial console ---------------------------------------------------

    def serial_text(self):
        try:
            with open(self.serial_log, "rb") as f:
                return f.read().decode("utf-8", "replace")
        except FileNotFoundError:
            return ""

    def wait_serial(self, needle, timeout, start=0):
        end = time.time() + timeout
        while time.time() < end:
            text = self.serial_text()
            i = text.find(needle, start)
            if i >= 0:
                return i
            time.sleep(1)
        return -1

    def serial_send(self, data):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect(self.serial_path)
        s.sendall(data.encode())
        time.sleep(0.5)
        s.close()

    # -- keyboard & screen ------------------------------------------------

    def type(self, text, enter=True):
        keys = []
        for ch in text:
            if ch.isascii() and ch.isalpha():
                if ch.isupper():
                    keys.append(["shift", ch.lower()])
                else:
                    keys.append([ch])
            elif ch.isdigit():
                keys.append([ch])
            elif ch == " ":
                keys.append(["spc"])
            else:
                raise ValueError("can't type %r" % ch)
        if enter:
            keys.append(["ret"])
        for combo in keys:
            self.qmp("send-key", keys=[{"type": "qcode", "data": k} for k in combo])
            time.sleep(0.05)

    def screenshot(self, filename):
        self.qmp("screendump", filename=os.path.abspath(filename), format="png")

    # -- SSH --------------------------------------------------------------

    def ssh(self, command, timeout=None, check=False, capture=False):
        cmd = ["ssh", "-q", "-i", self.path("id_ed25519"), "-p", str(self.ssh_port)] \
            + SSH_OPTS + ["root@127.0.0.1", command]
        return subprocess.run(cmd, timeout=timeout, check=check,
                              stdout=subprocess.PIPE if capture else None, text=True)

    def wait_ssh(self, timeout):
        end = time.time() + timeout
        while time.time() < end:
            try:
                if self.ssh("true", timeout=10).returncode == 0:
                    return True
            except subprocess.TimeoutExpired:
                pass
            time.sleep(2)
        return False

    def scp_to(self, src, dst):
        subprocess.run(["scp", "-q", "-i", self.path("id_ed25519"), "-P", str(self.ssh_port)]
                       + SSH_OPTS + [src, "root@127.0.0.1:" + dst], check=True)

    # -- memory -----------------------------------------------------------

    def dump_memory(self, filename):
        filename = os.path.abspath(filename)
        if os.path.exists(filename):
            os.unlink(filename)
        self.qmp("dump-guest-memory", paging=False, protocol="file:" + filename)
        return filename


def search_key(dumpfile, key_hex):
    """Count occurrences of the volume key and of its halves (the two AES-XTS
    keys, which also start the expanded AES key schedules) in a dump."""
    key = bytes.fromhex(key_hex)
    needles = {"full key": key}
    if len(key) >= 32:
        half = len(key) // 2
        needles["first half"] = key[:half]
        needles["second half"] = key[half:]
    result = {}
    with open(dumpfile, "rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as m:
        for name, needle in needles.items():
            n, i = 0, m.find(needle)
            while i >= 0:
                n += 1
                i = m.find(needle, i + 1)
            result[name] = n
    return result


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", default=os.environ.get("CSP_VM_DIR", "vm"))
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("boot", help="start the VM and unlock LUKS over the serial console")
    p.add_argument("--memory", type=int, default=3072)
    p.add_argument("--drive", action="append", default=[],
                   help="additional qcow2 disk image (virtio), may be repeated")
    p.add_argument("--qemu-arg", action="append", default=[],
                   help="extra QEMU argument, may be repeated")
    sub.add_parser("status")
    p = sub.add_parser("qmp")
    p.add_argument("command")
    p.add_argument("arguments", nargs="?", default="{}")
    p = sub.add_parser("ssh")
    p.add_argument("command")
    p = sub.add_parser("type", help="type text on the VM's keyboard, then Enter")
    p.add_argument("text")
    sub.add_parser("type-passphrase", help="type the LUKS passphrase, then Enter")
    p = sub.add_parser("screenshot")
    p.add_argument("file")
    p = sub.add_parser("wait-status")
    p.add_argument("status")
    p.add_argument("--timeout", type=int, default=60)
    p = sub.add_parser("wait-ssh")
    p.add_argument("--timeout", type=int, default=120)
    p = sub.add_parser("dump-search", help="dump guest memory and search for keys")
    p.add_argument("keyfile", nargs="+",
                   help="file with a volume key in hex; prints one line per file")
    p.add_argument("--keep", metavar="FILE")
    p = sub.add_parser("scp", help="copy a file to the guest")
    p.add_argument("src")
    p.add_argument("dst")
    sub.add_parser("reboot", help="reboot the guest and unlock LUKS again")
    sub.add_parser("poweroff", help="shut the guest down and wait for QEMU to exit")
    sub.add_parser("quit")
    args = ap.parse_args()

    vm = VM(args.dir)
    if args.cmd == "boot":
        start = len(vm.serial_text())
        extra = []
        for d in args.drive:
            extra += ["-drive", "file=%s,if=virtio,format=qcow2" % os.path.abspath(d)]
        vm.start(args.memory, extra + args.qemu_arg)
        vm.unlock(start)
        print("VM is up")
    elif args.cmd == "reboot":
        start = len(vm.serial_text())
        vm.ssh("systemctl reboot")
        vm.unlock(start)
        print("VM is up")
    elif args.cmd == "status":
        print(vm.status())
    elif args.cmd == "qmp":
        print(json.dumps(vm.qmp(args.command, **json.loads(args.arguments)), indent=2))
    elif args.cmd == "ssh":
        sys.exit(vm.ssh(args.command).returncode)
    elif args.cmd == "type":
        vm.type(args.text)
    elif args.cmd == "type-passphrase":
        vm.type(vm.passphrase())
    elif args.cmd == "screenshot":
        vm.screenshot(args.file)
    elif args.cmd == "wait-status":
        ok = vm.wait_status(args.status, args.timeout)
        print(vm.status())
        sys.exit(0 if ok else 1)
    elif args.cmd == "wait-ssh":
        sys.exit(0 if vm.wait_ssh(args.timeout) else 1)
    elif args.cmd == "dump-search":
        keys = []
        for name in args.keyfile:
            with open(name) as f:
                keys.append((os.path.basename(name), f.read().strip()))
        dump = vm.dump_memory(args.keep or vm.path("mem.elf"))
        try:
            for name, key_hex in keys:
                print("%s: %s" % (name, json.dumps(search_key(dump, key_hex))))
        finally:
            if not args.keep:
                os.unlink(dump)
    elif args.cmd == "scp":
        vm.scp_to(args.src, args.dst)
    elif args.cmd == "poweroff":
        if vm.running() and not vm.poweroff(120):
            sys.exit("the guest didn't shut down, QEMU was killed")
    elif args.cmd == "quit":
        vm.qmp("quit")


if __name__ == "__main__":
    main()
