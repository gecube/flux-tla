#!/usr/bin/env bash
# A: helm-controller unlocks a release while another writer is still running
# the operation that holds Helm's lock.
#
# A manual `helm upgrade --wait` keeps the release pending-upgrade for about
# 90s (a readiness delay) and would then succeed. While it runs,
# helm-controller is asked to reconcile. The script prints what each writer
# does and the final Helm history, HelmRelease status and live Deployment.
#
# helm v4 needs --force-conflicts here: server-side apply would otherwise
# refuse the fields that helm-controller owns.
#
# Usage: ./a-second-writer.sh
#        HC_IMAGE=helm-controller:dev ./a-second-writer.sh   # test a local build
. "$(dirname "$0")/common.sh"
CLUSTER=${CLUSTER}-a
NODE="$CLUSTER-control-plane"
trap teardown EXIT

setup_cluster
apply_release 1
start=$(newest_revision)
log "start: helm revision $start, $(hr_status)"

helm --kubeconfig "$KUBECONFIG" upgrade $HR oci://ghcr.io/stefanprodan/charts/podinfo --version 7.0.0 \
  -n $NS --reuse-values \
  --set probes.readiness.initialDelaySeconds=90 --set podAnnotations.writer=manual \
  --force-conflicts --wait --timeout 5m > "$WORKDIR/helm-cli.log" 2>&1 &
cli=$!
wait_pending_upgrade_after "$start" 120 || { cat "$WORKDIR/helm-cli.log"; exit 1; }
manual=$(newest_revision)
log "manual helm upgrade holds revision $manual pending-upgrade"
sleep 5
kubectl -n $NS annotate hr $HR --overwrite reconcile.fluxcd.io/requestedAt="$(date +%s)" >/dev/null
log "requested a helm-controller reconcile"

prev=""; running=1; unlocked_while_running=no; done_at=0
while :; do
  if [ $running = 1 ] && ! kill -0 $cli 2>/dev/null; then
    set +e; wait $cli; rc=$?; set -e
    running=0; done_at=$(date +%s)
    log "manual helm CLI exited rc=$rc: $(grep -m1 -E 'has been upgraded|Error' "$WORKDIR/helm-cli.log" || true)"
  fi
  revs=$(helm_revisions | awk -v s="$start" '$1 >= s {print $1":"$2}' | tr '\n' ' ')
  if [ $running = 1 ] && helm_revisions | awk -v m="$manual" '$1 == m' | grep -q " failed "; then
    unlocked_while_running=yes
  fi
  s="cli=$([ $running = 1 ] && echo running || echo exited) | $(hr_status) | helm: $revs"
  [ "$s" != "$prev" ] && log "$s" && prev="$s"
  [ "$done_at" -gt 0 ] && [ $(( $(date +%s) - done_at )) -gt 90 ] && break
  sleep 2
done

echo
echo "--- helm history (revisions from $start)"
helm_revisions | awk -v s="$start" '$1 >= s'
echo
echo "--- helm-controller log"
kubectl -n flux-system logs deploy/helm-controller 2>/dev/null \
  | jq -rR 'fromjson? | select(.msg? and (.msg | test("^(release |running |no further action)"))) | "\(.ts) \(.msg)"' | tail -12 || true
deployed=$(helm_revisions | awk '$2 == "deployed"' | wc -l | tr -d ' ')
echo
echo "--- checks"
echo "manual revision $manual unlocked (failed) while the CLI was running: $unlocked_while_running"
echo "deployed revisions:      $deployed ($(helm_revisions | awk '$2 == "deployed" {print $1}' | tr '\n' ' '))"
echo "HelmRelease:             $(hr_status)"
echo "live pod template:       writer=$(kubectl -n $NS get deploy $HR -o jsonpath='{.spec.template.metadata.annotations.writer}') readinessDelay=$(kubectl -n $NS get deploy $HR -o jsonpath='{.spec.template.spec.containers[0].readinessProbe.initialDelaySeconds}')"
echo "latest revision values:  $(helm --kubeconfig "$KUBECONFIG" -n $NS get values $HR -o json | jq -c '{writer: .podAnnotations.writer, readinessDelay: .probes.readiness.initialDelaySeconds}')"
