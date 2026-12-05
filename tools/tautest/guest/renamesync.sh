#!/bin/bash
# A directory rename made after a tau file was committed by no fsync of its own
# (an unaligned zero / punch / truncate, journald, sync_file_range) survives the
# file's next fsync or fdatasync and a power cut: that fsync commits the host
# log, as stock ext4's does when it allocates (CrashMonkey seq-2's 28, kernel
# taudocs/bug.md #82).  The host log is synced before the rename, ext4 mounts
# with commit=60: only the fsync can carry the rename.  act / actw: the file
# becomes a tau file (empty, or written before as a plain file) and nothing else
# syncs: the activation's fsync took the host tx early, so the fsync after the
# rename must commit the host log (CrashMonkey seq-2 j-lang7853, bug.md #86).
#   usage: renamesync.sh <xfs|ext4> write|verify <case>
#   case: zero, punch, trunc, sfr, bg, act, actw; -dsync: fdatasync instead of fsync
#   RS_CONTROL=1 (write): a kernel without the fix, whose fsync forces no host log
cd ~/tautest/guest || exit 1
. ./common.sh
FS=$1; MODE=$2; CASE=$3
[ "$FS" = ext4 ] && export TAU_MOUNT_OPTS=${TAU_MOUNT_OPTS:-tjournal,commit=60}
P=/sys/module/tau_journal/parameters
probe() { cat "$P/tau_probe_$1" 2>/dev/null || echo -; }
delta() { [ "$1" = - ] || [ "$2" = - ] && echo - || echo $(($2 - $1)); }
W=$TAU_MNT/rs
# the workload, one case's syscalls exactly (vm_sync_tests copies only *.sh)
PY=/tmp/renamesync.py
cat > $PY <<'PYEOF'
#!/usr/bin/env python3
# The workload of renamesync.sh: one case's syscalls, exactly.
#   renamesync.py prep <dir> <case>   mkdir A; A/foo written (no fsync); the case's op;
#                                     syncfs: everything so far on the host log
#   renamesync.py move <dir> <case>   rename A B; mkdir A; fsync or fdatasync B/foo
#   renamesync.py check <dir> <case>  B/foo whole, no A/foo: exit 0; rename lost: 1; data: 2
import ctypes, os, sys, time

O_TAU_UNTORN = 0o40000000
FALLOC_FL_KEEP_SIZE, FALLOC_FL_PUNCH_HOLE, FALLOC_FL_ZERO_RANGE = 0x01, 0x02, 0x10
SYNC_FILE_RANGE_ALL = 0x1 | 0x2 | 0x4
SIZE, BYTE = 32768, 0xA5
libc = ctypes.CDLL(None, use_errno=True)
libc.fallocate.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_longlong, ctypes.c_longlong]
libc.sync_file_range.argtypes = [ctypes.c_int, ctypes.c_longlong, ctypes.c_longlong, ctypes.c_uint]


def ok(rc, what):
    if rc:
        e = ctypes.get_errno()
        sys.exit(f"{what}: {os.strerror(e)}")


def expected(case):
    """what foo holds after the case's op"""
    if case.startswith("actw"):
        return bytes([BYTE]) * SIZE
    if case.startswith("act"):
        return b""
    d = bytearray([BYTE]) * SIZE
    if case.startswith(("zero", "punch")):
        d[0:5000] = bytes(5000)
    elif case.startswith("trunc"):
        d = d[:2500]
    return bytes(d)


def prep(top, case):
    a = os.path.join(top, "A")
    os.mkdir(a)
    op = case.split("-")[0]
    if op in ("act", "actw"):  # no syncfs: only the activation's fsync goes ahead of the rename
        if op == "actw":
            fd = os.open(os.path.join(a, "foo"), os.O_CREAT | os.O_RDWR, 0o644)
            os.pwrite(fd, bytes([BYTE]) * SIZE, 0)
            os.close(fd)
        os.close(os.open(os.path.join(a, "foo"), os.O_CREAT | os.O_RDWR | O_TAU_UNTORN, 0o644))
        return
    fd = os.open(os.path.join(a, "foo"), os.O_CREAT | os.O_RDWR | O_TAU_UNTORN, 0o644)
    os.pwrite(fd, bytes([BYTE]) * SIZE, 0)
    if op == "zero":
        ok(libc.fallocate(fd, FALLOC_FL_ZERO_RANGE, 0, 5000), "zero range")
    elif op == "punch":
        ok(libc.fallocate(fd, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE, 0, 5000), "punch")
    elif op == "trunc":
        os.ftruncate(fd, 2500)
    elif op == "sfr":
        ok(libc.sync_file_range(fd, 0, 0, SYNC_FILE_RANGE_ALL), "sync_file_range")
    elif op == "bg":
        time.sleep(float(os.environ.get("RS_BG_WAIT", "10")))   # journald commits 2.5-7.5 s after the write (age 5 s)
    else:
        sys.exit(f"unknown case {case}")
    ok(libc.syncfs(fd), "syncfs")
    os.close(fd)


def move(top, case):
    os.rename(os.path.join(top, "A"), os.path.join(top, "B"))
    os.mkdir(os.path.join(top, "A"))
    fd = os.open(os.path.join(top, "B", "foo"), os.O_RDWR | O_TAU_UNTORN)
    (os.fdatasync if case.endswith("-dsync") else os.fsync)(fd)
    os.close(fd)


def check(top, case):
    b, a = os.path.join(top, "B", "foo"), os.path.join(top, "A", "foo")
    want = expected(case)
    where = b if os.path.exists(b) else a if os.path.exists(a) else None
    if where is None:
        print("  foo is at neither B/foo nor A/foo")
        return 2
    got = open(where, "rb").read()
    if got != want:
        print(f"  {where}: {len(got)} bytes, not what was fsync'd ({len(want)})")
        return 2
    if where == a:
        print("  the rename did not survive: foo is at A/foo, its data intact")
        return 1
    if os.path.exists(a):
        print("  B/foo and A/foo both there")
        return 2
    print(f"  B/foo intact ({len(got)} bytes), no A/foo")
    return 0


if __name__ == "__main__":
    what, top, case = sys.argv[1:4]
    sys.exit({"prep": prep, "move": move, "check": check}[what](top, case) or 0)
PYEOF
RS="sudo -E python3 -I $PY"

case "$MODE" in
write)
	mkfs_mount "$FS"
	sudo mkdir -p "$W"
	c0=$(probe commits); a0=$(probe act_fsync)
	$RS prep "$W" "$CASE" || die "prep"
	c=$(delta "$c0" "$(probe commits)")
	case $CASE in
	act*)	c=$(delta "$a0" "$(probe act_fsync)"); echo "  activations during the op: $c" ;;
	*)	echo "  tau commits during the op: $c" ;;
	esac
	o0=$(probe sync_owed); h0=$(probe sync_host)
	$RS move "$W" "$CASE" || die "move"
	h=$(delta "$h0" "$(probe sync_host)")
	echo "  sync_owed $o0, fsyncs that committed the host log for it: $h"
	echo WRITTEN
	# no commit (activation) by the op: nothing tested; a fixed kernel's fsync must have forced
	[ "$c" = 0 ] && exit 3
	[ "$h" = 0 ] && [ -z "${RS_CONTROL:-}" ] && exit 3
	exit 0
	;;
verify)
	mount_tau "$FS"
	$RS check "$W" "$CASE"
	rc=$?
	sudo umount "$TAU_MNT" || rc=2
	fsck_tau "$FS" || rc=2
	[ "$(kernel_faults)" = "0" ] || { show_kernel_faults; rc=2; }
	case $rc in
	0) echo "RESULT: PASS" ;;
	1) echo "RESULT: FAIL (rename lost)" ;;
	*) echo "RESULT: FAIL (data, fsck or kernel)" ;;
	esac
	exit $rc
	;;
*)
	die "usage: $0 <xfs|ext4> write|verify <case>"
	;;
esac
