#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
src=$PWD
cd "$1"
fail() { echo "FAIL: $*" >&2; exit 1; }
export DM_DISABLE_UDEV=1

run_helper() {
    want=$1
    shift
    printf 1 >sync_on_suspend
    printf 1 >freeze_filesystems
    : >state
    rc=0
    printf 'x\nx\nx\n' | timeout 5 ./helper --resume "$@" >auth 2>log || rc=$?
    [ "$rc" = "$want" ] || { cat log; fail "helper status $rc"; }
    [ "$(cat sync_on_suspend freeze_filesystems)" = 11 ] || fail "power settings"
}
run_helper 1 good unreadable
if [ -s state ] || [ -s auth ] || grep -q '^suspend ' log; then fail "header preflight"; fi
run_helper 1 inner outer fail untouched
[ ! -s state ] && [ ! -s auth ] || fail "partial suspend"
[ "$(grep -E '^(suspend|resume) ' log)" = "suspend inner
suspend outer
suspend fail
resume outer
resume inner" ] || fail "rollback order"
run_helper 0 external
[ ! -s auth ] || fail "external resume authorised unlocking"
run_helper 0 --no-resume deferred deferred
[ ! -s auth ] && [ "$(cat state)" = mem ] || fail "key-file-only cycle"
run_helper 0 good
[ "$(cat state)" = mem ] && [ "$(cat auth)" = authenticated ] || fail "successful resume"
for error in GET_ERROR SET_ERROR KEEP_ECHO; do
    printf 'x\n' | env "$error=1" ./helper >out || fail "$error consumed input"
    [ ! -s out ] || fail "$error showed prompt"
done

# Substitute a local sysfs tree and stub all privileged operations.
wrapper=$src/src/cryptsetup-suspend-wrapper
sed -n '1,/^## Main script/p' "$wrapper" >wrapper.sh
cat >>wrapper.sh <<'EOF'
MAPPINGS="dm-2 dm-0 dm-1"
CRYPTTAB=crypttab
UNLOCK_SESSIONS=true
stack_of() {
    case "$1" in
        */inner.key) echo dm-1;;
        */outer.key) echo "${KEY_DISK:-dm-0}";;
        *) echo dm-0;;
    esac
}
log() { echo "$2" >&2; }
modprobe() { :; }
mount_chroot() { [ "$mode" != setup ]; }
run_dir() { :; }
freeze_cgroups() { :; }
loginctl() { echo "$*" >login; }
chroot() {
    echo "$*" >args
    [ "$mode" != abort ] || return 1
    echo 1 >sys/block/dm-1/dm/suspended
    echo 1 >sys/block/dm-2/dm/suspended
    [ "$mode" != rollback ] || return 1
    if [ "$mode" != external ]; then echo authenticated; fi
}
cryptsetup() {
    for last do :; done
    case "$mode:$last:$2" in
        keyed:inner:--key-file|*:outer:--key-file) ;;
        keyed:inner:*) exit 2;;
        *:inner:--) ;;
        *) exit 2;;
    esac
    echo "$last" >>resumed
    case "$last" in outer) k=1;; inner) k=2;; *) exit 2;; esac
    echo 0 >"sys/block/dm-$k/dm/suspended"
}
EOF
sed -n '/^plan_devices$/,$p' "$wrapper" >>wrapper.sh
sed -i 's|/sys/block/|sys/block/|g' wrapper.sh
for pair in 0:root 1:outer 2:inner; do
    dev=sys/block/dm-${pair%:*}/dm
    mkdir -p "$dev"
    echo "${pair#*:}" >"$dev/name"
    echo 0 >"$dev/suspended"
done
mkdir -p sys/block/dm-2/slaves
ln -s "$PWD/sys/block/dm-1" sys/block/dm-2/slaves/dm-1
touch inner.key outer.key
echo "outer device $PWD/outer.key" >crypttab
for mode in setup abort rollback external mixed keyed; do
    : >login
    : >resumed
    if [ "$mode" = keyed ]; then echo "inner device $PWD/inner.key" >>crypttab; fi
    rc=0
    mode=$mode timeout 5 sh wrapper.sh 2>log || rc=$?
    case "$mode" in
        setup|abort) [ "$rc" = 1 ] && [ ! -s login ] && [ ! -s resumed ] || fail "$mode";;
        *)
            expected=0
            if [ "$mode" = rollback ]; then expected=1; fi
            [ "$rc" = "$expected" ] && [ "$(cat resumed)" = "outer
inner" ] || fail "$mode resume order"
            grep -q -- '--no-resume outer --no-resume inner -- inner outer root$' args || fail "$mode plan"
            if [ "$mode" = external ] || [ "$mode" = rollback ]; then
                [ ! -s login ] || fail "$mode unlock"
            else
                [ "$(cat login)" = unlock-sessions ] || fail "$mode unlock"
            fi;;
    esac
done
if KEY_DISK=dm-2 mode=cycle timeout 5 sh wrapper.sh 2>log; then fail "dependency cycle"; fi
grep -q 'cannot order' log || fail "cycle detection"

. "$src/tests/vm/assertions.sh"
vm() {
    case "$result" in
        error) return 7;;
        empty) return 0;;
        late_error)
            echo 'root.hex: {"full key": 0, "first half": 0, "second half": 0}'
            echo 'extra.hex: {"full key": 0, "first half": 0, "second half": 0}'
            return 7;;
        *) echo 'root.hex: {"full key": 0, "first half": 0, "second half": 0}';;
    esac
}
for result in error late_error empty partial; do
    if (check_dump report root.hex extra.hex) >/dev/null 2>&1; then fail "accepted $result dump"; fi
done
check_dump report root.hex >/dev/null
check_lock default yes
check_lock unlock no
if (check_lock default no) 2>/dev/null; then fail "default session unlocked"; fi
if (check_lock unlock yes) 2>/dev/null; then fail "unlock unsuccessful"; fi

# Test the guest probe without needing real mounts or a read-only disk.
mkdir bin volume
cat >bin/mountpoint <<'EOF'
#!/bin/sh
test "$2" = volume
EOF
chmod +x bin/mountpoint
probe_mounts() {
    PATH="$PWD/bin:$PATH" sh "$src/tests/vm/guest-filesystems.sh" "$@" >report 2>&1
}
probe_mounts volume || fail "writable filesystem"
if probe_mounts volume missing; then fail "missing mount accepted"; fi
printf '%s\n' '#!/bin/sh' 'exit 1' >bin/sync
chmod +x bin/sync
if probe_mounts volume; then fail "sync failure ignored"; fi
[ -z "$(ls -A volume)" ] || fail "probe left behind"
rm bin/sync
printf '%s\n' '#!/bin/sh' 'echo volume' >bin/mktemp
chmod +x bin/mktemp
if probe_mounts volume; then fail "write failure ignored"; fi
echo "Suspend, recovery and VM assertion checks passed"
