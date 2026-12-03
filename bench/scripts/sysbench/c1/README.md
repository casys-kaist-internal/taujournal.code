# C1: crash recovery of PostgreSQL and MySQL

C1 measures what a system crash costs a database on τ, and what it costs on the application's own
torn-page protection. The user decided the protocol on 12-03 ("한 실험은 1번만하고, crash이후 10분까지만
쟤자"). On 12-04 the user made these scripts the C1 harness ("C1에 대한 측정은 이 하네스를 쓰는거야").

## Protocol

One trial per cell. Each cell runs these steps:

1. The sysbench image is restored to the PM1735 (86:00.0).
2. The R2 guest boots: 64 GiB on 1 GiB pages, 32 vCPUs, the PM1735 through vfio, `log_buf_len=128M` so the
   whole mount log is kept.
3. The filesystem is mounted and the DB is started.
4. A 600 s warm-up runs.
5. The load runs: `oltp_write_only` on 16 tables of 32M rows (`t16_r32000000`), 64 threads, 1 s reports.
6. **qemu is killed with SIGKILL 300 s into the load.**
7. The guest reboots, mounts (τ replays its journal) and starts the DB (redo).
8. The same load runs again with 1 s reports **until 600 s after the kill**
   (`run_recovery_vm.sh POST_UNTIL=600`).

These settings hold in every cell:

- τ journal: 32 GB, 16 MiB segments (images `_seg16m`).
- PostgreSQL: `max_wal_size` 16GB (1GB in cell 6).
- MySQL: fsync, binlog off, buffer pool 16G, redo 16G.

| step | cell (out.*) | filesystem | torn-page protection | guest kernel |
|---|---|---|---|---|
| 4 | a1 PG EXT4_App | ext4 | FPW on | base+ #1 |
| 5 | a2 PG τ-EXT4 16GB | ext4-tau | τ (FPW off) | τ (`$K`) |
| 6 | a3 PG τ-EXT4 1GB | ext4-tau, `max_wal_size` 1GB | τ | τ |
| 7 | a4 MySQL EXT4_App | ext4 | DWB on | base+ #1 |
| 8 | a5 MySQL τ-EXT4 | ext4-tau | τ (DWB off) | τ |
| 9 | b1 PG τ-XFS | xfs-tau (image from mkimg, mkfs.xfs 8f25dfa8) | τ | τ |
| 10 | b2 MySQL τ-XFS | xfs-tau (the same) | τ | τ |

The other steps:

- Step 1 runs checks on the host settings, apt timers, 1 GiB pages, files, the pinned τ build, the
  committed harness and the device.
- Step 2 is a smoke run: PG τ-EXT4 with 60 s warm-up, the crash 60 s into the load, and a 60 s
  post-restart load.
- Step 3 is not used. It was the first C1's wait for a push, now dropped.
- Step 11 is the report.

A cell takes 36-40 min, so all seven take about 4.5 h.

## Files

| file | what it does |
|---|---|
| `c1.sh` | Runs one step (`ONLY=<n>`) or the steps from n on (`FROM=<n>`). It holds `~/soak-268/vm.lock`, stops the apt timers for the run, and gives 86:00.0 back to vfio at the end. |
| `chain.sh` | Runs a list of steps (`STEPS`, default `1 4 5 6 7 8 9 10 11`) and stops at the first failure. |
| `prep.sh` | Makes a τ build's guest initrd and disk overlay (once per kernel). |
| `c1_report.py` | Writes the C1 values per trial and per configuration, plus the 1 s series as CSV. |
| `paper_msg.py` | Turns one finished trial into the message for the Tau: Paper session: values plus the series from −300 to +600 s. |

The scripts use these tracked files:

- `../run_recovery_vm.sh`, which drives the host side and the crash;
- `../recovery_vm_guest.sh`, which runs in the guest;
- `../recovery_report.py`;
- `bench/scripts/common.sh`, which restores the images.

`c1.sh` refuses to run with uncommitted changes under `bench/scripts/sysbench`, `common.sh`,
`postgres/`, `mysql/`, `tools/qemu/run_vm.sh` or `tools/tautest/host/vm.sh`.

## Prerequisites (libra08)

- **Host:** on base+ #1 (`c1.sh` stops otherwise), with at least 64 free 1 GiB pages, no qemu running,
  `vm.lock` free, and 86:00.0 free.
- **Images:** in `$TAU_BACKUP_ROOT/sysbench/{postgres,mysql}/`: ext4 and ext4-tau `t16_r32000000`
  (`_seg16m`), and the xfs-tau images from mkimg with mkfs.xfs 8f25dfa8 (their `README.txt` lines;
  `XFS_MKFS` overrides the hash).
- **Guest disks:** `tools/qemu/vm_imgs/r2-guest-$TAG.qcow2` points to `/mnt/tau_backup/r2-guest/`. Its
  backing chain is `r2-guest.qcow2`, then `qemu-image_2404.qcow2`. Do not delete those two.
- **Base kernel:** the base+ build `/home/jhlee/codes/linux-6.8.0plus-build`, for the App cells.
- **Reference config:** prep's `.config` reference `/mnt/tau_backup/build/linux-tau-f01f7633`.
- **qemu:** `tools/qemu/qemu-7.2.1/build-numa`.

## A new τ kernel

1. **Build a pinned perf tree** under `/mnt/tau_backup/build/linux-tau-<name>`:
   - 81f4707b's `.config`, `CC=gcc-9`, `LOCALVERSION=+`;
   - a `PINNED` note saying what it is;
   - never rebuilt in place.
2. **Prepare it:** `K=<tree> KMD5=<bzImage md5> TAG=<name> bash prep.sh`.
   - This writes `bench/workspace/c1/<name>/build_sha256.txt`, the initrd and the overlay.
   - For a build that already has its initrd and overlay, use `STEPS="1 2 3"`, which only re-checks
     the build and writes `build_sha256.txt`.

## Run

From zsh (Claude's Bash tool), a background `&` job runs at nice 5, so start the chain at nice 0:

```shell
cd bench/scripts/sysbench/c1
bash -c 'sudo -n renice -n 0 -p $$ > /dev/null; K=/mnt/tau_backup/build/linux-tau-c8c295b8-askcap TAG=c8c295b8-askcap \
  STEPS="1 4 5 6 7 8 9 10 11" setsid nohup bash chain.sh > /dev/null 2>&1 < /dev/null &'
```

`$C1_WORK` (default `bench/workspace/c1/$TAG`) holds:

- `chain.log`, with one line per step (`chain: step <n> done`);
- `c1.log`;
- `out.<cell>`, the result dir of each cell;
- `smart.txt` and `report/`.

Results go to `$C1_RESULTS` (default `/mnt/tau_backup/c1/$TAG/results`), in
`recovery_vm/<db>/<time>/`, one dir per cell:

- `<label>.times`: settings, events and epochs;
- `.sysbench.log`: the load, 1 s reports;
- `.postload.log`: the post-restart load;
- `.restart.log`: the DB's log;
- `.mount1.dmesg`: the whole mount log, with τ's replay lines;
- `console.log`, `provenance.txt`.

## Values

Step 11 runs `c1_report.py <outdir> <dirs>`. Its columns:

| column | meaning |
|---|---|
| TPS before | Mean of the 1 s reports in the last 60 s of the load. |
| mount s | Time the mount took. |
| τ replayed / revoked GB, τ files | From the mount log. |
| DB start s | Time the DB took to start after the mount. |
| redo s | PG: "redo done … elapsed". MySQL: from "Starting crash recovery" to the last "Apply batch completed". |
| PG replayed GB | WAL that PG replayed. |
| t90 | Seconds from the kill to the first 10 s window of the post-restart load at ≥ 90% of TPS before. |
| TPS post | The last 60 s of the post-restart load, i.e. 540-600 s after the kill. |

`series/<label>.csv` holds `t_s` (seconds from the kill), tps and phase (`load` / `post`), plus event
rows (reboot, mount, db_start, db_ready, postload_start).

To send each finished cell to Tau: Paper (the user 12-03: "하나 끝날때마다 결과를 tau:Paper에게 보내
시계열 데이터로"):

1. Run `python3 -B paper_msg.py <result dir> <out.txt>`.
2. Send the text.

## Reference run: 12-03/04, kernel askcap

**Kernel:** askcap is `linux-tau-c8c295b8-askcap`, build #3, bzImage md5 9add5091.

- It is c8c295b8 (commit stagger) + `askcap-c8c295b8.diff`: memory walks take their share of the ask, and
  kswapd's ask is capped to the zone shortfall.
- develop committed it locally on 12-04 as new_main 5abdd29d. Its sources match the build tree: 199 files
  in fs/taujournal, ext4, xfs_tau, iomap and mm were compared, and only the generated `*.mod.c` differ.

**Runs:** each cell is one trial, crash at 300 s, values up to 600 s after the kill. The run used the
as-run copies in `/mnt/tau_backup/c1/final/harness-as-run/`. They have the same steps and logic as
`c1.sh`; this directory only names its paths and kernel by variables.

**Reused trials:** two cells come from earlier trials, cut at 600 s after the kill.

- *App cells:* the x300 trial of the 12-02 C1. Those runs had 3 trials and a 900 s post-restart load.
- *PG τ-EXT4 16GB:* develop's askcap x300 from 12-03 21:37, which had a 900 s post-restart load.

| cell | TPS before | mount s | τ replayed GB | τ files | DB start s | DB ready (s after kill) | t90 (s after kill) | TPS post (540-600 s) |
|---|---|---|---|---|---|---|---|---|
| PG App (FPW on, 16GB) | 23.4k | 0.7 | - | - | 49.5 | 65.7 | 67.9 | 24.3k |
| PG τ-EXT4 16GB | 41.5k | 12.4 | 22.63 | 149 | 320.9 | 357.0 | 358.3 | 37.9k |
| PG τ-EXT4 1GB | 41.9k | 11.1 | 19.52 | 137 | 64.9 | 99.6 | 100.8 | 40.2k |
| MySQL App (DWB on) | 28.8k | 0.2 | - | - | 165.4 | 181.1 | 182.3 | 28.2k |
| MySQL τ-EXT4 | 32.2k | 12.9 | 21.60 | 18 | 163.8 | 192.4 | 193.6 | 33.2k |
| PG τ-XFS | 39.7k | 12.2 | 19.64 | 145 | 283.8 | 319.7 | 320.9 | 39.0k |
| MySQL τ-XFS | 29.4k | 19.6 | 20.16 | 18 | 162.4 | 206.1 | 207.4 | 27.3k |

0 kernel log fault lines in every τ cell.

**Where the results are:**

- Results: `/mnt/tau_backup/c1/final/results/`.
- The table with raw dirs: `/mnt/tau_backup/c1/final/report/C1-final-table.md`.
- The reused trials: `/mnt/tau_backup/c1/results/recovery_vm/{postgres/20261202_030813,mysql/20261202_101738}`
  and `/mnt/tau_backup/c1/askcap/results/recovery_vm/postgres/20261203_210907`.

## Earlier runs (superseded)

| run | kernel | protocol | report |
|---|---|---|---|
| First C1 (12-02) | #411 = 9fc437da | 3 trials at 300/304/308 s, 900 s post-restart load | `/mnt/tau_backup/c1/report/` |
| Stagger rerun (12-03) | 9fc437da-stagger = c8c295b8's code | the same | `/mnt/tau_backup/c1/stagger/report/` |

Their scripts stay in `bench/workspace/libra08-c1/`, which their `provenance.txt` files name.

The τ 1GB fluctuation diagnosis is in `bench/workspace/libra08-c1/diag/` and `/mnt/tau_backup/c1/diag/`.
