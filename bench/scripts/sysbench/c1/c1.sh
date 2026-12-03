#!/bin/bash
# C1: system-crash recovery of PostgreSQL and MySQL, τ against the application's own torn-page protection,
# one trial per cell (the user 12-03: "한 실험은 1번만하고, crash이후 10분까지만 쟤자"; 12-04: "C1에 대한
# 측정은 이 하네스를 쓰는거야"). README.md next to this script has the protocol, the prerequisites and the
# reference run (12-03/04, askcap).
# A cell: the sysbench image restored to the PM1735 (86:00.0), the R2 guest booted (64 GiB on 1 GiB pages,
# 32 vCPUs, the PM1735 through vfio), mount, DB start, 600 s warm-up, oltp_write_only (16 tables, 64 threads)
# with 1 s reports; qemu SIGKILL 300 s into the load; reboot, mount (τ replay), DB start (redo); the
# post-restart load with 1 s reports until 600 s after the kill (run_recovery_vm.sh POST_UNTIL=600).
# Steps (ONLY=<n> runs one, FROM=<n> runs n and on; chain.sh runs a list):
#    1  checks: host settings, apt timers, 1 GiB pages, files, the pinned τ build, the harness committed, the device
#    2  smoke: PG τ-EXT4, 60 s warm-up, the crash 60 s into the load, 60 s post-restart load
#    3  (not used: the first C1's wait for the harness push is gone)
#    4  C1a PG EXT4_App (FPW on, max_wal_size 16GB)           guest: base+
#    5  C1a PG τ-EXT4 16GB                                     guest: τ ($K)
#    6  C1a PG τ-EXT4 1GB (max_wal_size 1GB)                   τ
#    7  C1a MySQL EXT4_App (DWB on)                            base+
#    8  C1a MySQL τ-EXT4                                       τ
#    9  C1b PG τ-XFS (the mkimg image, mkfs.xfs $XFS_MKFS)     τ
#   10  C1b MySQL τ-XFS (the same)                             τ
#   11  report: c1_report.py and recovery_report.py over this run's out.* dirs
# Environment:
#   K       the τ build tree (PINNED; prep.sh done for it)                         required
#   TAG     its name: initrd vm_imgs/initrd.img-6.8.0tjournal+-$TAG, guest disk vm_imgs/r2-guest-$TAG.qcow2   required
#   C1_WORK     state (build_sha256.txt from prep.sh, out.<cell>, smart.txt, report/); default bench/workspace/c1/$TAG
#   C1_RESULTS  default /mnt/tau_backup/c1/$TAG/results; C1_SMOKE default /mnt/tau_backup/c1/$TAG/smoke
# Run: K=<τ build> TAG=<name> STEPS="1 4 5 6 7 8 9 10 11" bash chain.sh (README.md: start it at nice 0)
set -u
S=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
R=$(cd "$S/../../../.." && pwd)
K=${K:?K = the τ build tree (pinned, prep.sh done)}
TAG=${TAG:?TAG = the τ build name (its initrd and guest disk)}
W=${C1_WORK:-$R/bench/workspace/c1/$TAG}
G=/mnt/tau_backup/r2-guest
V=$R/tools/qemu/vm_imgs
B=${BASE_BUILD:-/home/jhlee/codes/linux-6.8.0plus-build}
O=r2-guest-$TAG.qcow2
KREL=6.8.0tjournal+
INITRD=$V/initrd.img-$KREL-$TAG
RES=${C1_RESULTS:-/mnt/tau_backup/c1/$TAG/results}
SMOKE=${C1_SMOKE:-/mnt/tau_backup/c1/$TAG/smoke}
KCMD="log_buf_len=128M"
BDF=0000:86:00.0
BASE_UTS=${BASE_UTS:-"#1 SMP PREEMPT_DYNAMIC Fri Oct 16 09:47:04 KST 2026"}
XFS_MKFS=${XFS_MKFS:-8f25dfa8}
SB=$R/bench/scripts/sysbench
X=300                                   # the crash, s into the load
SERIES="REPORT_INTERVAL=1 POST_UNTIL=600"  # 1 s reports; the post-restart load until 600 s after the kill
FROM=${FROM:-1}
ONLY=${ONLY:-}
log() { echo "[$(date '+%F %T')] $*"; }
run_step() {
	local n=$1 name=$2 rc
	shift 2
	[ -n "$ONLY" ] && [ "$n" != "$ONLY" ] && return 0
	if (( n < FROM )); then log "skip $n $name"; return 0; fi
	log "=== $n $name: $*"
	"$@"; rc=$?
	if (( rc )); then log "!!! $n $name failed (rc $rc); stop here, resume with FROM=$n"; exit "$rc"; fi
	log "--- $n $name done"
}
[ "$(uname -r)" = 6.8.0-base+ ] && [ "$(uname -v)" = "$BASE_UTS" ] || { log "not on base+ #1; stop"; exit 1; }
exec 9>> /home/jhlee/soak-268/vm.lock
flock -n 9 || { log "vm.lock is held by someone else; stop"; exit 1; }
cd "$R" || exit 1
mkdir -p "$W" || exit 1
set +u; source "$R/set_env.sh" > "$W/set_env.txt" 2>&1; set -u
export TAU_RESULTS=$RES
mkdir -p "$TAU_RESULTS" "$SMOKE"
log "kernel $(uname -r) $(uname -v); umbrella $(git -C "$R" log -1 --format=%h); τ $TAG $K; state $W; results $TAU_RESULTS"

bdf_dev() {
	local d
	for d in /sys/bus/pci/devices/$BDF/nvme/nvme*/nvme*n1; do
		[ -e "$d" ] && { echo "/dev/$(basename "$d" | sed -E 's/c[0-9]+n/n/')"; return 0; }
	done
	return 1
}
device() {
	local i
	[ "$(basename "$(readlink /sys/bus/pci/devices/$BDF/driver)")" = nvme ] || bash "$R/tools/qemu/passthrough.sh" $BDF reset || return 1
	for (( i = 0; i < 60; i++ )); do bdf_dev > /dev/null && [ -b "$(bdf_dev)" ] && break; sleep 1; done
	set +u; source "$R/set_env.sh" > "$W/set_env.txt" 2>&1; set -u
	export TAU_RESULTS=$RES
	[ -n "${TAU_DEVICE:-}" ] && [ "$TAU_DEVICE" = "$(bdf_dev)" ] || { log "TAU_DEVICE '${TAU_DEVICE:-}' is not $BDF's '$(bdf_dev)'"; return 1; }
}
smart() {
	local u
	[ "$(basename "$(readlink /sys/bus/pci/devices/$BDF/driver)")" = nvme ] || { log "SMART: $BDF not on nvme ($1)"; return 0; }
	u=$(sudo nvme smart-log "$(bdf_dev)" -o json 2>/dev/null | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["data_units_written"])' 2>/dev/null)
	echo "$(date '+%F %T') $1 data_units_written=${u:-?}" >> "$W/smart.txt"
	log "PM1735 data_units_written ${u:-?} ($1)"
}
TIMERS="apt-daily-upgrade.timer apt-daily.timer"
initrd_sum() { echo "$(date '+%F %T') $1 $(sudo sha256sum /boot/initrd.img-6.8.0-base+ | cut -c1-64) $(sudo stat -c '%y' /boot/initrd.img-6.8.0-base+)" >> "$W/initrd_base_sha256.txt"; }
timers_back() { sudo systemctl start $TIMERS && log "apt timers started again"; initrd_sum end; }
apt_quiet() {
	local i
	for (( i = 0; i < 180; i++ )); do
		systemctl is-active -q apt-daily.service apt-daily-upgrade.service unattended-upgrades-run.service 2>/dev/null || break
		(( i == 0 )) && log "an apt run is going on; waiting"
		sleep 10
	done
	sudo systemctl stop $TIMERS || return 1
	trap timers_back EXIT
	initrd_sum start
	log "apt timers stopped for the run"
}
HARNESS="bench/scripts/sysbench bench/scripts/common.sh bench/scripts/postgres bench/scripts/mysql tools/qemu/run_vm.sh tools/tautest/host/vm.sh"
harness_ok() {
	local d
	grep -q 'POST_UNTIL' "$SB/run_recovery_vm.sh" && grep -q 'REPORT_INTERVAL' "$SB/run_recovery_vm.sh" || { log "run_recovery_vm.sh has no REPORT_INTERVAL / POST_UNTIL"; return 1; }
	grep -q 'r2: mount \$fs start' "$SB/recovery_vm_guest.sh" || { log "recovery_vm_guest.sh has no mount markers"; return 1; }
	# shellcheck disable=SC2086
	d=$(git -C "$R" status --short -- $HARNESS)
	[ -z "$d" ] || { log "uncommitted harness changes: $(echo "$d" | tr '\n' ' ')"; return 1; }
}
xfs_images_new() {  # C1b needs the τ-XFS images of mkimg (mkfs.xfs $XFS_MKFS)
	local db
	for db in postgres mysql; do
		grep 'xfs-tau_t16_r32000000_seg16m.img' "$TAU_BACKUP_ROOT/sysbench/$db/README.txt" | tail -1 | grep -q "$XFS_MKFS" ||
			{ log "$db xfs-tau image is not mkimg's (mkfs.xfs $XFS_MKFS)"; return 1; }
	done
}
checks() {
	local f free
	bash "$R/bench/scripts/host_setup.sh" apply || return 1
	bash "$R/bench/scripts/host_setup.sh" check || return 1
	apt_quiet || return 1
	free=$(cat /sys/kernel/mm/hugepages/hugepages-1048576kB/free_hugepages)
	(( free >= 64 )) || { log "only $free free 1 GiB pages"; return 1; }
	if ps -C qemu-system-x86_64 -o pid= > /dev/null; then log "a qemu is running"; return 1; fi
	for f in $V/$O $V/r2-guest.qcow2 $V/qemu-image_2404.qcow2 $INITRD $R/tools/qemu/qemu-7.2.1/build-numa/qemu-system-x86_64 \
		$K/arch/x86/boot/bzImage $K/vmlinux $K/PINNED $B/arch/x86/boot/bzImage $B/vmlinux $W/build_sha256.txt; do
		[ -e "$f" ] || { log "missing $f"; return 1; }
	done
	[ "$(strings $K/arch/x86/boot/bzImage | grep -m1 '^6\.8\.0tjournal' | cut -d' ' -f1)" = "$KREL" ] || { log "$K is not $KREL"; return 1; }
	head -2 "$W/build_sha256.txt" | (cd $K && sha256sum -c --quiet 2> /dev/null) | grep . && { log "$K changed since prep"; return 1; }
	qemu-img info --backing-chain $V/$O > /dev/null || return 1
	harness_ok || return 1
	device || return 1
	smart checks
	log "test device $TAU_DEVICE = $BDF; 1 GiB pages free $free; harness $(git -C "$R" log -1 --format=%h)"
}
provenance() {
	{
		echo "C1 (bench/scripts/sysbench/c1/c1.sh, TAG $TAG, state $W), written $(date '+%F %T')"
		echo "harness: umbrella $(git -C "$R" log -1 --format='%h %s'); origin/main $(git -C "$R" log -1 --format=%h origin/main)"
		echo "  run_recovery_vm.sh: $(git -C "$R" log -1 --format='%h %s' -- bench/scripts/sysbench/run_recovery_vm.sh)"
		echo "  c1/: $(git -C "$R" log -1 --format='%h %s' -- bench/scripts/sysbench/c1)"
		echo "  guest command line extra (VM_KCMDLINE_EXTRA): $KCMD"
		echo "machine: $(hostname), $(nproc) CPUs, $(free -g | awk '/Mem:/ {print $2}') GB; host kernel $(uname -r) $(uname -v)"
		echo "guest tau kernel: $TAG, $K ($(strings $K/arch/x86/boot/bzImage | grep -m1 '^6\.8\.0tjournal'))"
		echo "  bzImage md5 $(md5sum < $K/arch/x86/boot/bzImage | cut -c1-32), .config md5 $(md5sum < $K/.config | cut -c1-32)"
		sed 's/^/  PINNED: /' $K/PINNED
		echo "  initrd $INITRD sha256 $(sha256sum < $INITRD | cut -c1-64)"
		echo "guest base kernel: $B ($(strings $B/arch/x86/boot/bzImage | grep -m1 '^6\.8\.0-base'))"
		echo "guest disk: $V/$O -> $G/$O -> r2-guest.qcow2"
		echo "images (README lines):"
		cat "$TAU_BACKUP_ROOT"/sysbench/postgres/README.txt "$TAU_BACKUP_ROOT"/sysbench/mysql/README.txt 2>/dev/null | sed 's/^/    /'
		echo "PM1735 SMART data units written so far:"
		sed 's/^/    /' "$W/smart.txt" 2>/dev/null
	} > "$1/provenance.txt"
	cp "$R/bench/machines/libra08.env" "$1/"
}
# <cell> <db> <fs groups> <fpw on> <fpw off> <crash times> [env...]
rv() {
	local out n ok tag=$1 db=$2 fs=$3 on=$4 off=$5 times=$6
	shift 6
	env "$@" CRASH_MODE=vm CRASH_TIMES="$times" TAU_KERNEL=$K TAU_INITRD=$INITRD VM_IMAGE=vm_imgs/$O \
		VM_KCMDLINE_EXTRA="$KCMD" FS_GROUPS="$fs" FS_FPWON="$on" FS_FPWOFF="$off" \
		bash "$SB/run_recovery_vm.sh" "$db" || return 1
	out=$(ls -d "$TAU_RESULTS/recovery_vm/$db"/*/ | sort | tail -1); out=${out%/}
	echo "$out" > "$W/out.$tag"
	smart "after $tag"
	provenance "$out"
	n=$(ls "$out"/*.times 2>/dev/null | wc -l)
	ok=$(grep -l "^db_start_s=" "$out"/*.times 2>/dev/null | wc -l)
	log "$out: $ok of $(echo $times | wc -w) trials complete ($n started)"
	(( ok > 0 ))
}
smoke() {
	local rc d n k
	export TAU_RESULTS=$SMOKE
	rv S postgres ext4-tau "" ext4-tau 60 WARMUP_TIME=60 REPORT_INTERVAL=1 POST_LOAD=60; rc=$?
	export TAU_RESULTS=$RES
	(( rc == 0 )) || return 1
	d=$(cat "$W/out.S")
	grep -q "^db_start_s=" "$d"/*.times || { log "smoke: the restart did not finish"; return 1; }
	grep -q "^mount_dmesg=whole" "$d"/*.times || { log "smoke: the mount log lost its start"; return 1; }
	for k in load_start_epoch reboot_epoch mount_start_epoch mount_end_epoch db_start_epoch db_ready_epoch postload_start_epoch postload_end_epoch; do
		grep -q "^$k=" "$d"/*.times || { log "smoke: no $k in .times"; return 1; }
	done
	grep -q "^postload_rc=0" "$d"/*.times || { log "smoke: the post-restart load did not end with rc 0"; return 1; }
	[ "$(grep -c '^\[ [0-9]*s \]' "$d"/*.postload.log)" -ge 50 ] || { log "smoke: the post-restart log has too few 1 s reports"; return 1; }
	# the recovery's part of the restart log only: the server log goes on with the post-restart load,
	# whose sysbench duplicate-key ERROR lines are not the recovery's (12-02 smoke)
	n=$(sed -n '1,/ready to accept connections\|ready for connections/p' "$d"/*.restart.log | grep -c -E '(PANIC|FATAL|ERROR):|\[ERROR\]')
	(( n == 0 )) || { log "smoke: $n error lines in the restart log before the server was ready"; return 1; }
	if grep -E 'BUG:|WARNING: CPU|Oops|Call Trace' "$d/console.log"; then log "smoke: the console shows the lines above"; return 1; fi
	python3 -B "$S/c1_report.py" "$SMOKE/report" "$d" > /dev/null || { log "smoke: c1_report.py failed"; return 1; }
	log "smoke ok: $(grep -h -E '^(mount_s|db_start_s|postload_rc)=' "$d"/*.times | tr '\n' ' ')"
}
report() {
	local t dirs=()
	for t in a1 a2 a3 a4 a5 b1 b2; do [ -s "$W/out.$t" ] && dirs+=("$(cat "$W/out.$t")"); done
	(( ${#dirs[@]} )) || return 1
	python3 -B "$S/c1_report.py" "$W/report" "${dirs[@]}" > /dev/null || return 1
	python3 -B "$SB/recovery_report.py" "${dirs[@]}" > "$W/report/recovery_report.md" || return 1
	cat "$W/report/C1-report.md"
}

if { [ -n "$ONLY" ] && [ "$ONLY" != 1 ]; } || { [ -z "$ONLY" ] && (( FROM > 1 )); }; then apt_quiet || exit 1; fi
run_step 1 "host settings and checks" checks
run_step 2 "smoke: PG ext4-tau, 60 s + crash at 60 s + 60 s post-load, 1 s reports" smoke
run_step 4 "C1a PG EXT4_App (FPW on, 16 GB)" rv a1 postgres ext4 ext4 "" "$X" $SERIES
run_step 5 "C1a PG τ-EXT4 16 GB" rv a2 postgres ext4-tau "" ext4-tau "$X" $SERIES
run_step 6 "C1a PG τ-EXT4 1 GB" rv a3 postgres ext4-tau "" ext4-tau "$X" $SERIES MAX_WAL_SIZE=1GB
run_step 7 "C1a MySQL EXT4_App (DWB on)" rv a4 mysql ext4 ext4 "" "$X" $SERIES
run_step 8 "C1a MySQL τ-EXT4" rv a5 mysql ext4-tau "" ext4-tau "$X" $SERIES
c1b() { xfs_images_new || return 1; rv "$@"; }	# C1b only on mkimg's τ-XFS images
run_step 9 "C1b PG τ-XFS (mkfs.xfs $XFS_MKFS image)" c1b b1 postgres xfs-tau "" xfs-tau "$X" $SERIES
run_step 10 "C1b MySQL τ-XFS (mkfs.xfs $XFS_MKFS image)" c1b b2 mysql xfs-tau "" xfs-tau "$X" $SERIES
run_step 11 "report" report
device > /dev/null 2>&1
smart end
bash "$R/tools/qemu/passthrough.sh" $BDF > /dev/null 2>&1
log "done; 86:00.0 on $(basename "$(readlink /sys/bus/pci/devices/$BDF/driver)")"
