#!/bin/bash
# The small-tx checkpoint rule waits while its file is written (tau_cp_small_idle,
# kernel #410): 20 s of 16 KiB overwrites with an fdatasync every 64 (txs of 256
# blocks, under tau_cp_small_tx) send no small tx home; 8 s after the writes stop
# they go.  With tau_cp_small_idle 0 they go while the file is written (the old rule).
#   usage: smallidle.sh <ext4|xfs>
# WARNING: runs mkfs on $TAU_DEV.
cd ~/tautest/guest || exit 1
. ./common.sh
FS=${1:-}
case "$FS" in ext4|xfs) ;; *) die "usage: $0 <ext4|xfs>" ;; esac
P=/sys/module/tau_journal/parameters
[ -e $P/tau_cp_small_idle ] || { echo "RESULT: FAIL (no tau_cp_small_idle in this kernel)"; exit 1; }
probe() { cat $P/tau_probe_$1; }
idle0=$(cat $P/tau_cp_small_idle)
mkfs_mount "$FS"
declare -A during after
for idle in 5 0; do
	F=$TAU_MNT/small$idle
	# not tau first: the run's writes are overwrites, journaled
	sudo dd if=/dev/urandom of="$F" bs=1M count=256 conv=fsync status=none || die "fill"
	echo "$idle" | sudo tee $P/tau_cp_small_idle >/dev/null
	c0=$(probe cpw_small)
	sudo python3 - "$F" <<'PY' || die "writer"
import os, random, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | 0o40000000)
buf, slots, end = os.urandom(16384), (256 << 20) // 16384, time.time() + 20
while time.time() < end:
    for _ in range(64):
        os.pwrite(fd, buf, random.randrange(slots) * 16384)
    os.fdatasync(fd)
os.close(fd)
PY
	c1=$(probe cpw_small)
	sleep 8
	c2=$(probe cpw_small)
	during[$idle]=$((c1 - c0)); after[$idle]=$((c2 - c1))
	echo "== idle $idle: small-tx home writes while written ${during[$idle]}, in the 8 s after ${after[$idle]} =="
done
echo "$idle0" | sudo tee $P/tau_cp_small_idle >/dev/null
sudo umount "$TAU_MNT"
if [ "${during[5]}" -ne 0 ]; then
	echo "RESULT: FAIL (small txs went home while their file was written)"; exit 1
elif [ "${after[5]}" -eq 0 ]; then
	echo "RESULT: FAIL (small txs did not go home once the writes stopped)"; exit 1
elif [ "${during[0]}" -eq 0 ]; then
	echo "RESULT: INCONCLUSIVE (with idle 0 no small tx went home during the writes either)"; exit 3
fi
echo "RESULT: PASS"
