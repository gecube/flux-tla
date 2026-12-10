#!/bin/bash
# A: a second writer holds the Helm lock. A manual `helm upgrade --wait` keeps
# the release in pending-upgrade for ~90s (readiness delay) and would then
# succeed. While it runs, helm-controller is asked to reconcile.
. "$(dirname "$0")/lib.sh"
echo "$(ts) start: $(hr_status) | helm: $(helm_last | tr '\n' ' ')"
last=$(newest_ver)
helm --kubeconfig "$KUBECONFIG" upgrade $HR oci://ghcr.io/stefanprodan/charts/podinfo --version 7.0.0 \
  -n $NS --reuse-values --set probes.readiness.initialDelaySeconds=90 --set podAnnotations.writer=manual \
  --force-conflicts --wait --timeout 5m > "$HERE/a-helm-cli.log" 2>&1 &
HPID=$!
wait_new_pending_upgrade "$last" 60 || { echo "manual upgrade never went pending"; cat "$HERE/a-helm-cli.log"; exit 1; }
MV=$(newest_ver)
echo "$(ts) manual helm upgrade (pid $HPID) holds v$MV pending-upgrade"
sleep 5
kubectl -n $NS annotate hr $HR --overwrite reconcile.fluxcd.io/requestedAt="$(date +%s)" >/dev/null
echo "$(ts) requested helm-controller reconcile"
prev=""; cli=running; done_at=0
while :; do
  if [ "$cli" = running ] && ! kill -0 $HPID 2>/dev/null; then
    wait $HPID; rc=$?; cli="exited rc=$rc"; done_at=$(date +%s)
    echo "$(ts) manual helm CLI $cli"
  fi
  s="cli=$cli | $(hr_status) | helm: $(helm_last 4 | tr '\n' ' ')"
  [ "$s" != "$prev" ] && echo "$(ts) $s" && prev="$s"
  [ "$done_at" -gt 0 ] && [ $(( $(date +%s) - done_at )) -gt ${AFTER:-120} ] && break
  sleep 2
done
echo "--- manual helm CLI output"; cat "$HERE/a-helm-cli.log"
echo "--- helm history"; helm_hist
echo "--- release secrets"; helm_last 10
