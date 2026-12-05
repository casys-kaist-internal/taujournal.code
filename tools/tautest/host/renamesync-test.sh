#!/bin/bash
# A directory rename made after a tau file was committed by no fsync of its own
# survives the file's next fsync / fdatasync and a power cut (guest/renamesync.sh;
# CrashMonkey seq-2's 28 ext4 workloads, kernel taudocs/bug.md #82; act / actw:
# after an activation, bug.md #86).
#   usage: renamesync-test.sh [xfs|ext4|both] [zero,punch,trunc,zero-dsync,sfr,bg,bg-dsync,act,actw,act-dsync]
# EXPECT_FAIL=1 is the control on a kernel without the fix (up to #404; for
# act / actw up to #414): every case must lose the rename there.
# WARNING: runs mkfs on $TAU_DEV inside the guest.

set -u
cd "$(dirname "$0")" || exit 1
. ./vm.sh

FSLIST=${1:-both}
CASES=${2:-zero,punch,trunc,zero-dsync,sfr,bg,bg-dsync,act,actw,act-dsync}
[ "$FSLIST" = both ] && FSLIST="xfs ext4"
CASES=${CASES//,/ }

rc=0
summary=""
for fs in $FSLIST; do
	for c in $CASES; do
		tag="$fs $c"
		echo; echo "############ $tag ############"
		vm_boot_tested || { rc=1; break 2; }
		vm_sync_tests || { rc=1; break 2; }
		ctl=; [ "${EXPECT_FAIL:-0}" = 1 ] && ctl="RS_CONTROL=1 "
		vm_ssh "$ctl~/tautest/guest/renamesync.sh $fs write $c"
		w=$?
		# at once: no host commit may come between the fsync and the cut
		vm_crash || { rc=1; break 2; }
		if [ $w = 3 ]; then
			summary+="$tag: INCONCLUSIVE (no commit by the op, or the fsync forced no host log)\n"
			rc=1
			continue
		elif [ $w != 0 ]; then
			summary+="$tag: FAIL (before the power cut)\n"
			rc=1
			continue
		fi
		vm_boot || { rc=1; break 2; }
		out=$(vm_ssh "~/tautest/guest/renamesync.sh $fs verify $c")
		echo "$out"
		case "$out" in
		*"RESULT: PASS"*) v=PASS ;;
		*"rename lost"*) v=LOST ;;
		*) v=FAIL; vm_console_faults ;;
		esac
		if [ "${EXPECT_FAIL:-0}" = 1 ]; then
			[ $v = LOST ] && summary+="$tag: rename lost, as it must be without the fix\n" ||
				{ summary+="$tag: $v -- the control did not lose the rename\n"; rc=1; }
		else
			[ $v = LOST ] && summary+="$tag: FAIL (rename lost)\n" || summary+="$tag: $v\n"
			[ $v = PASS ] || rc=1
		fi
	done
done
vm_kill

echo
echo "== summary =="
printf "%b" "$summary"
[ $rc -eq 0 ] && echo "ALL PASS" || echo "FAILURES (console log: $VM_LOG)"
exit $rc
