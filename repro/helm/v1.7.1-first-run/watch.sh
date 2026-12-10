#!/bin/bash
# Print HelmRelease counters/conditions and the newest Helm secret whenever they change.
# Stops on Stalled=True or after DURATION seconds.
. "$(dirname "$0")/lib.sh"
prev=""
end=$(( $(date +%s) + ${DURATION:-600} ))
while [ "$(date +%s)" -lt "$end" ]; do
  s="$(hr_status) | helm: $(helm_last 2 | tr '\n' ' ')"
  [ "$s" != "$prev" ] && echo "$(ts) $s" && prev="$s"
  echo "$s" | grep -q "Stalled=True" && break
  sleep 3
done
