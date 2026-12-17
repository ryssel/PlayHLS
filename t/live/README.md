# Live test harness (backup stream)

Checks the backup-stream code (2.13.0, playlist failover 2.14.0) against real HLS streams, plus a parity check that streams
without a backup behave exactly as in 2.12.1. These scripts use the network (DR's CDN) and are not
unit tests; the offline tests are in `t/` (see `t/README.md`).

All output (audio clips, raw TS, logs, parity dumps) goes to `t/live/out/`, which git ignores.
Run everything from the repository root. Needs perl, python 3 and ffmpeg (taken from `$FFMPEG`,
else from PATH).

| Script | What it does |
|---|---|
| `bash t/live/parity/run_parity.sh` | Runs `_parsePL` scenarios (synthetic + 3 real playlists) against the working tree and against `v2.12.1` from git; both must match `parity/expected.txt` |
| `perl t/live/realtest.pl <min> <name> [master URL]` | Observes the normal and backup playlists like the plugin does, pretends a recent segment is missing, rebuilds it from the backup, writes `clip.aac`, `n.aac`, `spliced.aac`, `original.aac` to `t/live/out/<name>/` |
| `perl t/live/failover.pl <warm-up min> <outage s> <name> [master URL]` | Plays the stream through the plugin code with a player model (~20 s buffer), makes the normal playlist answer 404 for the outage, and reports chunks made from the backup, skipped chunk numbers and player stall. Writes `played.aac` and `seg_<n>/clip.aac` + `n.aac` per chunk made from the backup (compare each with `compare.py`) |
| `python t/live/compare.py t/live/out/<name>` | Decodes `clip.aac` vs `n.aac` and reports correlation and time offset |
| `bash t/live/runall.sh <min> <slug>...` | `realtest` + `compare` for several DR channels in parallel, e.g. `bash t/live/runall.sh 10 p1 p3 p4kobenhavn p6` |
| `python t/live/pdt_refine.py [seconds]` | Stand-alone check of the PDT timeline refinement (Python model), verified by cross-correlation; output in `t/live/out/probe/` |
| `python t/live/xcorr.py a.raw b.raw` | Cross-correlates two mono 16-bit 8 kHz raw files |

What to expect: after 10 minutes of observation the rebuilt segment is typically within 0.02-0.2 s
of the real one with correlation 0.96-1.00 (17 DR channels, December 2026). Short runs (1-2 min)
have few backup observations, so the offset can be up to ~0.3 s.
