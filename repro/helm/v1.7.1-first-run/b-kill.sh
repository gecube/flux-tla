#!/bin/bash
# B: an upgrade that would fail, and every upgrade attempt is SIGKILLed while
# the release is pending-upgrade (stands in for an OOM during the upgrade).
# retries=1 allows 2 attempts; we kill KILLS (default 5) attempts.
. "$(dirname "$0")/lib.sh"
KILLS=${KILLS:-5}
echo "$(ts) start: $(hr_status) | helm: $(helm_last | tr '\n' ' ')"
last=$(newest_ver)
kubectl -n $NS patch hr $HR --type=merge -p '{"spec":{"values":{"image":{"tag":"does-not-exist-kill"}}}}'
for n in $(seq 1 "$KILLS"); do
  if ! wait_new_pending_upgrade "$last" 200; then
    echo "$(ts) no new pending-upgrade after v$last within 400s; stop killing"; break
  fi
  sleep "${KILL_AFTER:-15}"
  last=$(newest_ver)
  echo "$(ts) attempt #$n v$last before kill: $(hr_status) | helm: $(helm_last 2 | tr '\n' ' ')"
  kill_hc
  wait_hc_ready
  echo "$(ts) helm-controller back (restarts=$(kubectl -n flux-system get pod -l app=helm-controller -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}'))"
done
echo "$(ts) no more kills; watching"
DURATION=${DURATION:-600} "$HERE/watch.sh"
helm_hist
