#!/usr/bin/env bash
# B: an upgrade interrupted by a kill of helm-controller.
#
# The HelmRelease allows upgrade.remediation.retries=1, so at most 2 upgrade
# attempts, then a rollback and Stalled. The new values reference an image
# tag that does not exist, so every upgrade fails on its own after the 2m
# timeout. While an attempt is pending-upgrade, helm-controller is signalled.
#
#   SIGNAL=KILL (default)  hard kill, like an OOM kill or a node failure
#   SIGNAL=TERM            graceful shutdown, for comparison
#   SIGNAL=none            no signal: the plain failure path
#
# KILLS (default 3) attempts are interrupted, then the script watches until
# the HelmRelease is Stalled (or WATCH seconds pass) and prints the checks.
#
# Usage: ./b-interrupted-upgrade.sh
#        HC_IMAGE=helm-controller:dev ./b-interrupted-upgrade.sh   # test a local build
. "$(dirname "$0")/common.sh"
SIGNAL=${SIGNAL:-KILL}
KILLS=${KILLS:-3}
WATCH=${WATCH:-900}
CLUSTER=${CLUSTER}-b
NODE="$CLUSTER-control-plane"
trap teardown EXIT

setup_cluster
apply_release 1
start=$(newest_revision)
log "start: helm revision $start, $(hr_status)"

kubectl -n $NS patch hr $HR --type=merge -p '{"spec":{"values":{"image":{"tag":"does-not-exist"}}}}' >/dev/null
log "spec changed: image tag does-not-exist (every upgrade fails after 2m)"

if [ "$SIGNAL" != none ]; then
  last=$start
  for n in $(seq 1 "$KILLS"); do
    if ! wait_pending_upgrade_after "$last" 400; then
      log "no new pending-upgrade after revision $last; stop signalling"
      break
    fi
    sleep 15
    last=$(newest_revision)
    log "attempt $n: revision $last pending-upgrade, $(hr_status)"
    hc_log | tail -4
    signal_hc "$SIGNAL"
  done
fi

log "watching until Stalled (max ${WATCH}s)"
end=$(( $(date +%s) + WATCH )); prev=""
while [ "$(date +%s)" -lt "$end" ]; do
  s="$(hr_status) | helm: $(helm_revisions | tail -2 | awk '{print $1":"$2}' | tr '\n' ' ')"
  [ "$s" != "$prev" ] && log "$s" && prev="$s"
  echo "$s" | grep -q "Stalled=True" && break
  sleep 3
done

echo
echo "--- helm-controller decisions since its last start"
hc_log | tail -8
echo
echo "--- helm history (revisions after $start)"
helm_revisions | awk -v s="$start" '$1 > s'
attempts=$(helm_revisions | awk -v s="$start" '$1 > s && $3 !~ /^Rollback/' | wc -l | tr -d ' ')
rollbacks=$(helm_revisions | awk -v s="$start" '$1 > s && $3 ~ /^Rollback/' | wc -l | tr -d ' ')
image=$(kubectl -n $NS get deploy $HR -o jsonpath='{.spec.template.spec.containers[0].image}')
echo
echo "--- checks (retries=1 allows 2 upgrade attempts, then a rollback)"
echo "signal:              $SIGNAL x $KILLS"
echo "upgrade attempts:    $attempts"
echo "rollbacks:           $rollbacks"
echo "HelmRelease:         $(hr_status)"
echo "status.history:      $(hr_history_versions)"
echo "Stalled message:     $(kubectl -n $NS get hr $HR -o jsonpath='{.status.conditions[?(@.type=="Stalled")].message}')"
echo "Deployment image:    $image"
