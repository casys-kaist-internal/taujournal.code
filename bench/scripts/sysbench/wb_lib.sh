# PROFILE=wb (2026-12-03, Figure 11): the test file system's device writes split by kind over the
# measured window (sysbench/wb_split.bt, wb_report.py). Sourced by profile.sh (run_main.sh) and
# run_tpcc.sh; uses their DEVICE, MOUNT_DIR, FS and TAUFS_BENCH. EXT4_Data (ext4 with data=journal)
# and ZFS (zfs-8k/zfs-16k: zfspool + zfspool/log).
#   wb_check                    the file systems and BTF the tracer needs (FS_GROUPS)
#   wb_start <out prefix> <db>  ids and journal sectors (<o>.wbinfo), files (<o>.inodes_begin),
#                               then the tracer (<o>.wb) once every probe is attached; db: 0 for
#                               PostgreSQL, the mysqld pid for MySQL
#   wb_stop <out prefix> [noreport]   the tracer's maps, files (<o>.inodes_end), the report
#                               (<o>.wb.txt) unless noreport: then wb_report_run once the DB counters'
#                               end snapshot is written (profile.sh)
#   wb_pg_stat_io <tag> <file>  pg_stat_io's writes (run_tpcc.sh: q is its psql)

WB_BT="$TAUFS_BENCH/scripts/sysbench/wb_split.bt"
WB_REPORT="$TAUFS_BENCH/scripts/sysbench/wb_report.py"

wb_check() {
  local f
  for f in $FS_GROUPS; do
    case $f in ext4-dj*|zfs-8k|zfs-16k) ;; *) echo "❌ PROFILE=wb is for EXT4_Data (ext4-dj*) and ZFS (zfs-8k/16k), not $f"; return 1 ;; esac
  done
  [[ -e /sys/kernel/btf/vmlinux ]] || { echo "❌ PROFILE=wb needs kernel BTF"; return 1; }
  sudo modprobe zfs 2>/dev/null
  [[ -e /sys/kernel/btf/zfs ]] || { echo "❌ PROFILE=wb needs zfs.ko loaded with BTF (/sys/kernel/btf/zfs)"; return 1; }
  command -v bpftrace > /dev/null || { echo "❌ PROFILE=wb needs bpftrace"; return 1; }
  command -v debugfs > /dev/null || { echo "❌ PROFILE=wb needs debugfs (e2fsprogs)"; return 1; }
  return 0
}

# the files of the test file system(s): "<id> <inode> <size> <path>", id = ext4 or the ZFS objset id
wb_inodes() {
  local out=$1 ds os mp
  if [[ "$FS" == zfs* ]]; then
    : > "$out"
    while read -r ds os mp; do
      [[ -d "$mp" ]] || continue
      sudo find "$mp" -xdev -type f -printf "$os %i %s %p\n" >> "$out" 2>/dev/null
    done < <(sudo zfs get -H -p -o name,value objsetid -r zfspool | while read -r d o; do
               echo "$d $o $(sudo zfs get -H -o value mountpoint "$d")"; done)
  else
    sudo find "$MOUNT_DIR" -xdev -type f -printf 'ext4 %i %s %p\n' > "$out" 2>/dev/null
  fi
}

wb_start() {
  local o=$1 filt=$2 devnum mode bs ranges i cond=0 rqname rqdev=0 dname
  devnum=$(( (0x$(stat -c %t "$DEVICE") << 20) | 0x$(stat -c %T "$DEVICE") ))
  # the node the requests are issued on: the hidden multipath path (nvme0c0n1) if there is one
  dname=$(basename "$DEVICE")
  if [[ "$dname" =~ ^(nvme[0-9]+)(n[0-9]+)$ ]]; then
    rqname=$(awk -v re="^${BASH_REMATCH[1]}c[0-9]+${BASH_REMATCH[2]}\$" '$3 ~ re {print $3; exit}' /proc/diskstats)
  fi
  rqname=${rqname:-$dname}
  rqdev=$(awk -v n="$rqname" '$3 == n {print ($1 * 1048576) + $2; exit}' /proc/diskstats)
  {
    echo "fs=$FS device=$DEVICE devnum=$devnum rq_node=$rqname rq_dev=$rqdev mount=$MOUNT_DIR kernel=$(uname -r) db_filter=$filt"
    echo "mounts: $(grep -E " $MOUNT_DIR(/[^ ]*)? " /proc/mounts | tr '\n' ';')"
  } > "$o.wbinfo"
  if [[ "$FS" == zfs* ]]; then
    mode=2
    sudo zfs get -H -p -o name,value objsetid -r zfspool | sed 's/^/objsetid /' >> "$o.wbinfo"
    sudo zfs get -H -o name,property,value recordsize,logbias,compression,copies,redundant_metadata,sync \
      -r zfspool | sed 's/^/zfsprop /' >> "$o.wbinfo"
  else
    mode=1
    bs=$(sudo dumpe2fs -h "$DEVICE" 2>/dev/null | awk -F: '/^Block size/ {gsub(/ /, "", $2); print $2}')
    # the journal inode's extents, merged into contiguous runs of physical blocks
    ranges=$(sudo debugfs -R 'stat <8>' "$DEVICE" 2>/dev/null | tr ',' '\n' \
      | sed -nE 's/.*\(([0-9]+)(-([0-9]+))?\):([0-9]+)(-([0-9]+))?.*/\4 \6/p' \
      | awk '{a = $1; b = ($2 == "" ? $1 : $2); print a, b}' | sort -n \
      | awk 'NR == 1 {s = $1; e = $2; next} $1 == e + 1 {e = $2; next} {print s, e; s = $1; e = $2} END {print s, e}')
    echo "blocksize=$bs journal_runs=$(echo "$ranges" | wc -l) journal_blocks=$(echo "$ranges" | tr '\n' ' ')" >> "$o.wbinfo"
    [[ -n "$bs" && -n "$ranges" ]] || { echo "❌ PROFILE=wb: no journal extents for $DEVICE"; return 1; }
    # the runs as sector ranges on the disk: "($s >= a && $s < b) || ..."
    cond=$(echo "$ranges" | awk -v bs="$bs" '{printf "%s($s >= %d && $s < %d)", (NR > 1 ? " || " : ""), $1 * bs / 512, ($2 + 1) * bs / 512}')
    echo "journal_sectors=$cond" >> "$o.wbinfo"
  fi
  python3 -c 'import sys; t = open(sys.argv[1]).read(); open(sys.argv[2], "w").write(t.replace("WB_JOURNAL_SECTORS", sys.argv[3]))' \
    "$WB_BT" "$o.wb.bt" "$cond" || return 1
  wb_inodes "$o.inodes_begin"
  sudo env BPFTRACE_MAX_MAP_KEYS=200000 bpftrace "$o.wb.bt" "$mode" "$devnum" "$filt" "$rqdev" > "$o.wb" 2>&1 &
  WB_BT_PID=$!
  # the measurement starts once every kfunc/kretfunc program is linked: bpftrace prints
  # "Attaching" before it attaches, and the kfuncs take a few more seconds (12-04: ~4 s; a 2-s wait
  # lost the first second of submit_bio)
  local want have=0 bpid
  want=$(grep -c -E '^k(ret)?func:' "$o.wb.bt")
  for (( i = 0; i < 180; i++ )); do
    bpid=$(pgrep -n -f "bpftrace $o.wb.bt")
    [[ -n "$bpid" ]] && have=$(sudo ls -l "/proc/$bpid/fd" 2>/dev/null | grep -c 'bpf_link')
    (( have >= want )) && break
    sleep 0.5
  done
  (( have >= want )) || { echo "❌ PROFILE=wb: $have of $want kfunc links after 90 s: $(head -3 "$o.wb")"; return 1; }
  echo "links=$have of $want after $((i / 2)) s" >> "$o.wbinfo"
  sleep 2
  echo "begin $(date -u +%s.%N)" > "$o.wbtime"
  log_dev_stat begin "$o.wbio"   # the device counter over the tracer's own window (the sum check)
  return 0
}

wb_stop() {
  local o=$1
  echo "end $(date -u +%s.%N)" >> "$o.wbtime"
  log_dev_stat end "$o.wbio"
  sudo kill -INT "$WB_BT_PID" 2>/dev/null
  wait "$WB_BT_PID" 2>/dev/null
  WB_BT_PID=
  wb_inodes "$o.inodes_end"
  [[ "${2:-}" == noreport ]] || wb_report_run "$o"
  return 0
}

wb_report_run() { python3 "$WB_REPORT" "$1" > "$1.wb.txt" 2>&1; }

wb_pg_stat_io() {   # same lines as profile.sh's profile_snapshot: tag|backend|object|context|writes|fsyncs
  $PG_BIN/psql -XAt -F '|' -h 127.0.0.1 -p "$PG_PORT" -d tpcc -c "select '$1', backend_type, object, context,
     writes, fsyncs from pg_stat_io where coalesce(writes, 0) > 0 or coalesce(fsyncs, 0) > 0" >> "$2"
}
