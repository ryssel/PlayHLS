#!/bin/bash
# runall.sh <minutes> <slug>...  - realtest + compare per DR channel, in parallel.
#   bash t/live/runall.sh 5 p1 p3 p4kobenhavn p6
# Output and logs go to t/live/out/ (ignored by git).
cd "$(dirname "$0")/../.." || exit 1
m=$1; shift
mkdir -p t/live/out
for s in "$@"; do
  ( perl t/live/realtest.pl $m "ch_$s" "https://drliveradio2.akamaized.net/hls/live/2118698/$s/masterab.m3u8" > "t/live/out/ch_$s.log" 2>&1
    grep -q "^wrote" "t/live/out/ch_$s.log" && python t/live/compare.py "t/live/out/ch_$s" >> "t/live/out/ch_$s.log" 2>&1 ) &
done
wait
for s in "$@"; do echo "== $s"; grep -E "RESULT|timelines|Using backup|Skipping|clip |error" "t/live/out/ch_$s.log"; done
