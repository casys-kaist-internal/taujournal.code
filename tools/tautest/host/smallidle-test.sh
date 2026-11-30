#!/bin/bash
# The small-tx checkpoint rule waits while its file is written (guest/smallidle.sh).
#   usage: smallidle-test.sh [xfs|ext4|both]
# WARNING: runs mkfs on $TAU_DEV inside the guest.
set -u
cd "$(dirname "$0")" || exit 1
. ./vm.sh
FSLIST=${1:-both}
[ "$FSLIST" = both ] && FSLIST="xfs ext4"
vm_boot_tested || exit 1
vm_sync_tests || exit 1
rc=0
summary=""
for fs in $FSLIST; do
	echo; echo "############ $fs ############"
	out=$(vm_ssh "~/tautest/guest/smallidle.sh $fs" 2>&1)
	echo "$out"
	case "$out" in
	*"RESULT: PASS"*) summary+="$fs: PASS\n" ;;
	*) summary+="$fs: $(echo "$out" | grep -a -o 'RESULT: .*' | tail -1)\n"; rc=1 ;;
	esac
done
echo; echo "== summary =="; printf "$summary"
[ $rc = 0 ] && echo "ALL PASS" || echo "FAILURES"
exit $rc
