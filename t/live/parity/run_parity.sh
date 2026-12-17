#!/bin/bash
# run_parity.sh  - show that _parsePL behaves exactly as in 2.12.1 for streams without a backup.
#   bash t/live/parity/run_parity.sh
# Runs parity.pl against the working-tree HLSPLAY.pm and against v2.12.1 from git,
# and compares both with expected.txt (the 2.12.1 output). Output goes to t/live/out/parity/.
cd "$(dirname "$0")/../../.." || exit 1
out=t/live/out/parity; mkdir -p $out
git show v2.12.1:HLSPLAY.pm > $out/HLSPLAY-2.12.1.pm || exit 1
perl -It/stubs t/live/parity/parity.pl ./$out/HLSPLAY-2.12.1.pm > $out/old.txt 2> $out/old.err
perl -It/stubs t/live/parity/parity.pl ./HLSPLAY.pm > $out/new.txt 2> $out/new.err
rc=0
for f in old new; do
  if diff -q t/live/parity/expected.txt $out/$f.txt >/dev/null && [ ! -s $out/$f.err ]; then echo "$f: OK"
  else echo "$f: DIFFERS (see $out/$f.txt, $out/$f.err)"; rc=1; fi
done
exit $rc
