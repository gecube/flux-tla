#!/bin/bash
# Leader variant: 2 helm-controller replicas. The leader starts an upgrade that
# takes ~90s (readiness delay) and would succeed. We SIGSTOP the leader while
# the release is pending-upgrade, let the other replica take the lease and act,
# then SIGCONT the old leader and watch both writers.
. "$(dirname "$0")/lib.sh"
LEASE=helm-controller-leader-election
holder() { kubectl -n flux-system get lease $LEASE -o jsonpath='{.spec.holderIdentity}'; }
pid_of_pod() { # PID of the helm-controller process running in pod $1
  docker exec $NODE sh -c 'for p in $(pgrep -f "^helm-controller "); do h=$(tr "\0" "\n" < /proc/$p/environ | sed -n "s/^HOSTNAME=//p"); echo "$p $h"; done' | awk -v pod="$1" '$2==pod{print $1}'
}
snap() { echo "$(ts) lease=$(holder | cut -d_ -f1) | $(hr_status) | helm: $(helm_last 3 | tr '\n' ' ')"; }

kubectl -n $NS patch hr $HR --type=merge -p '{"spec":{"timeout":"4m","values":{"probes":{"readiness":{"initialDelaySeconds":90}},"podAnnotations":{"rev":"lv0"}}}}' >/dev/null
kubectl -n $NS wait hr/$HR --for=condition=Ready --timeout=400s >/dev/null; echo "$(ts) baseline: $(hr_status)"
kubectl -n flux-system scale deploy/helm-controller --replicas=2 >/dev/null
kubectl -n flux-system rollout status deploy/helm-controller --timeout=180s >/dev/null
L1=$(holder | cut -d_ -f1); echo "$(ts) leader: $L1; pods: $(kubectl -n flux-system get pod -l app=helm-controller -o name | tr '\n' ' ')"

last=$(newest_ver)
kubectl -n $NS patch hr $HR --type=merge -p '{"spec":{"values":{"podAnnotations":{"rev":"lv1"}}}}' >/dev/null
wait_new_pending_upgrade "$last" 120 || { echo "no pending-upgrade"; exit 1; }
sleep 10
P1=$(pid_of_pod "$L1"); docker exec $NODE kill -STOP "$P1"; echo "$(ts) SIGSTOP leader $L1 (pid $P1)"; snap
# wait for the other replica to take the lease and do something with the release
prev=""; for i in $(seq 1 60); do
  s=$(snap); [ "${s#* }" != "${prev#* }" ] && echo "$s"; prev="$s"
  h=$(holder | cut -d_ -f1); [ -n "$h" ] && [ "$h" != "$L1" ] && [ -z "$took" ] && took=1 && echo "$(ts) lease taken by $h"
  [ -n "$took" ] && helm_last | grep -q " pending-upgrade " && [ "$(newest_ver)" -gt $((last+1)) ] && break
  sleep 2
done
sleep ${OVERLAP:-15}
docker exec $NODE kill -CONT "$P1"; echo "$(ts) SIGCONT old leader $L1"; snap
for i in $(seq 1 90); do s=$(snap); [ "${s#* }" != "${prev#* }" ] && echo "$s"; prev="$s"; sleep 2; done
echo "--- old leader $L1 restarts: $(kubectl -n flux-system get pod "$L1" -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>&1)"
echo "--- old leader log (previous container) about the release / leadership"
kubectl -n flux-system logs "$L1" --previous 2>/dev/null | grep -E 'leader|podinfo' | cut -c1-260 | tail -15
echo "--- helm history"; helm_hist
echo "--- release secrets"; helm_last 10
