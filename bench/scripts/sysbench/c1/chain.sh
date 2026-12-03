#!/bin/bash
# C1: c1.sh's steps one after another (ONLY=<step> each); stops at the first step that fails.
# K and TAG as for c1.sh (required); STEPS (default all: 1 4 5 6 7 8 9 10 11); C1_WORK, C1_RESULTS, C1_SMOKE
# passed on. Logs in $C1_WORK: c1.log (c1.sh's output) and chain.log (one line per step: "chain: step <n>
# done" / "failed", then "chain: all done"); the chain's pid in chain.pid.
# Run at nice 0 (README.md): K=<τ build> TAG=<name> [STEPS="1 6 8"] setsid nohup bash chain.sh > /dev/null 2>&1 < /dev/null &
set -u
S=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
R=$(cd "$S/../../../.." && pwd)
export K=${K:?K = the τ build tree} TAG=${TAG:?TAG = the τ build name}
export C1_WORK=${C1_WORK:-$R/bench/workspace/c1/$TAG}
STEPS=${STEPS:-1 4 5 6 7 8 9 10 11}
mkdir -p "$C1_WORK" || exit 1
echo $$ > "$C1_WORK/chain.pid"
say() { echo "[$(date '+%F %T')] $*" >> "$C1_WORK/chain.log"; }
say "chain: K=$K TAG=$TAG steps $STEPS"
for s in $STEPS; do
	ONLY=$s bash "$S/c1.sh" >> "$C1_WORK/c1.log" 2>&1 || { say "chain: step $s failed; stop"; exit 1; }
	say "chain: step $s done"
done
say "chain: all done"
