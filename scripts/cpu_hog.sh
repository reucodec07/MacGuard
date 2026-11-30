#!/bin/bash
# Burns CPU so you can watch MacGuard's Activity Monitor and try the auto-kill policy.
#
#   scripts/cpu_hog.sh            # one busy loop (~100% of one core)
#   scripts/cpu_hog.sh 4          # four busy loops (4 processes)
#
# In MacGuard: Settings ▸ Auto-Kill ▸ enable, threshold ~50%. After ~3 polls (≈6 s) the
# the busy `bash` process is asked to quit (SIGTERM). Ctrl-C stops everything.
COUNT="${1:-1}"
echo "Starting $COUNT CPU hog(s)… parent PID: $$"
for _ in $(seq 1 "$COUNT"); do
  ( while :; do :; done ) &
done
trap 'kill $(jobs -p) 2>/dev/null; exit 0' INT TERM
wait
