#!/usr/bin/env bash
# Leader handover: helm-controller runs with 2 replicas and leader election.
# The leader starts an upgrade that waits for a slow readiness probe. The
# script pauses the leader's process (SIGSTOP) during that wait, lets the other
# replica take the lease and act, then resumes the old leader (SIGCONT) at a
# chosen point and records what each writer does to Helm storage and to the
# HelmRelease status.
#
# Each run is described by RESUME[:change]:
#   after-unlock        resume as soon as the new leader has unlocked the release
#   after-ready         resume when the Deployment of the paused upgrade is ready
#   after-new-deployed  resume after the new leader's upgrade is deployed
#   :change             also change the HelmRelease values while the leader is
#                       paused, so the two leaders upgrade to different values
#
# Usage: ./leader-handover.sh
#        RUNS="after-unlock after-new-deployed:change" ./leader-handover.sh
#        HC_IMAGE=helm-controller:dev ./leader-handover.sh   # test a local build
#        RETRIES=0 ./leader-handover.sh                      # upgrade.remediation.retries (default 1)
. "$(dirname "$0")/common.sh"
CLUSTER=${CLUSTER}-leader
NODE="$CLUSTER-control-plane"
RUNS=${RUNS:-"after-unlock after-ready after-new-deployed after-unlock:change after-ready:change after-new-deployed:change"}
DELAY=${DELAY:-60}          # readiness initialDelaySeconds of every upgrade
LEASE=helm-controller-leader-election
trap teardown EXIT

holder() { kubectl -n flux-system get lease $LEASE -o jsonpath='{.spec.holderIdentity}' | cut -d_ -f1; }

# PID of the helm-controller process of pod $1, inside the kind node.
pid_of_pod() {
  docker exec "$NODE" sh -c 'for p in $(pgrep -f "^helm-controller "); do
      h=$(tr "\0" "\n" < /proc/$p/environ | sed -n "s/^HOSTNAME=//p"); echo "$p $h"; done' \
    | awk -v pod="$1" '$2 == pod {print $1}'
}

revs_from() { helm_revisions | awk -v s="$1" '$1 >= s {print $1":"$2}' | tr '\n' ' '; }
snap() { echo "lease=$(holder) | $(hr_status) history=[$(hr_history_versions)] | helm: $(revs_from "$1")"; }

# Release Secrets of $HR: "version status modifiedAt resourceVersion".
secrets_state() {
  kubectl -n $NS get secret -l owner=helm,name=$HR -o json \
    | jq -r '.items[] | "\(.metadata.labels.version) \(.metadata.labels.status) \(.metadata.labels.modifiedAt // "-") \(.metadata.resourceVersion)"' \
    | sort -n
}

deploy_ready() {
  kubectl -n $NS get deploy $HR -o go-template='{{if and (eq .status.observedGeneration .metadata.generation) (eq (or .status.updatedReplicas 0) .spec.replicas) (eq (or .status.availableReplicas 0) .spec.replicas) (eq (or .status.replicas 0) .spec.replicas)}}yes{{end}}'
}

wait_steady() {
  kubectl -n flux-system rollout status deploy/helm-controller --timeout=300s >/dev/null
  kubectl -n flux-system wait pod -l app=helm-controller --for=condition=Ready --timeout=300s >/dev/null
  kubectl -n $NS wait hr/$HR --for=condition=Ready --timeout=600s >/dev/null || true
  local end=$(( $(date +%s) + 120 ))
  while [ "$(date +%s)" -lt "$end" ] && [ "$(newest_status)" != deployed ]; do sleep 3; done
}

setup_cluster
log "leader election flags: $(kubectl -n flux-system get deploy helm-controller -o jsonpath='{.spec.template.spec.containers[0].args}' | tr ',' '\n' | grep -i leader | tr '\n' ' ')"
kubectl -n flux-system scale deploy/helm-controller --replicas=2 >/dev/null
kubectl -n flux-system rollout status deploy/helm-controller --timeout=300s >/dev/null

summary=()
n=0
for spec in $RUNS; do
  n=$((n + 1))
  resume=${spec%%:*}; change=no; [ "$spec" != "$resume" ] && change=yes
  echo
  echo "===== run $n: resume=$resume change-during-pause=$change"
  HR=podinfo-r$n            # a fresh Helm release for every run
  kubectl -n flux-system rollout status deploy/helm-controller --timeout=300s >/dev/null
  kubectl -n flux-system wait pod -l app=helm-controller --for=condition=Ready --timeout=300s >/dev/null
  apply_release ${RETRIES:-1}
  kubectl -n $NS patch hr $HR --type=merge -p "{\"spec\":{\"timeout\":\"5m\",\"values\":{\"probes\":{\"readiness\":{\"initialDelaySeconds\":$DELAY}},\"podAnnotations\":{\"rev\":\"run$n-base\"}}}}" >/dev/null
  wait_steady
  log "release $HR: $(revs_from 1), $(hr_status), leader $(holder)"
  start=$(( $(newest_revision) + 1 ))
  L1=$(holder)
  kubectl -n $NS patch hr $HR --type=merge -p "{\"spec\":{\"values\":{\"podAnnotations\":{\"rev\":\"run$n-a\"}}}}" >/dev/null
  if ! wait_pending_upgrade_after $(( start - 1 )) 180; then
    log "no pending-upgrade from the leader"; summary+=("run $n $spec: no upgrade started"); continue
  fi
  own=$(newest_revision)
  sleep 5
  P1=$(pid_of_pod "$L1")
  if [ -z "$P1" ]; then
    log "no process found for leader $L1"; summary+=("run $n $spec: leader process not found"); continue
  fi
  docker exec "$NODE" kill -STOP "$P1"
  log "SIGSTOP leader $L1 (pid $P1) while revision $own is pending-upgrade"
  if [ $change = yes ]; then
    kubectl -n $NS patch hr $HR --type=merge -p "{\"spec\":{\"values\":{\"podAnnotations\":{\"rev\":\"run$n-b\"}}}}" >/dev/null
    log "changed the HelmRelease values to rev=run$n-b"
  fi

  # Wait for the resume point.
  prev=""; took=""; reached=""; end=$(( $(date +%s) + 420 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    s=$(snap "$start"); [ "$s" != "$prev" ] && log "$s" && prev="$s"
    h=$(holder)
    if [ -z "$took" ] && [ -n "$h" ] && [ "$h" != "$L1" ]; then took=$h; log "lease taken by $h"; fi
    st_own=$(helm_revisions | awk -v r="$own" '$1 == r {print $2}')
    newer=$(helm_revisions | awk -v r="$own" '$1 > r {print $2}' | tail -1)
    case $resume in
      after-unlock) [ -n "$took" ] && [ "$st_own" = failed ] && reached=1 ;;
      after-ready) [ "$(deploy_ready)" = yes ] && reached=1 ;;
      after-new-deployed) [ "$newer" = deployed ] && reached=1 ;;
    esac
    [ -n "$reached" ] && break
    sleep 1
  done
  [ -z "$reached" ] && log "resume point $resume not reached in 420s, resuming anyway"
  before=$(secrets_state)
  docker exec "$NODE" kill -CONT "$P1"
  resumed_at=$(date -u +%Y-%m-%dT%H:%M:%S)
  log "SIGCONT old leader $L1"

  # Watch both writers.
  prev=""; end=$(( $(date +%s) + 150 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    s=$(snap "$start"); [ "$s" != "$prev" ] && log "$s" && prev="$s"
    sleep 2
  done

  echo "--- helm history of $HR"
  helm_revisions
  after=$(secrets_state)
  echo "--- release Secrets: version status modifiedAt resourceVersion, before SIGCONT -> at the end"
  joined=$(join -a1 -a2 -e - -o 0,1.2,1.3,1.4,2.2,2.3,2.4 <(echo "$before" | sort) <(echo "$after" | sort) | sort -n)
  echo "$joined" | awk '{ ch = ($4 != $7) ? "  <- written after SIGCONT" : ""; print "  v" $1 ": " $2 " " $3 " rv=" $4 "  ->  " $5 " " $6 " rv=" $7 ch }'
  # superseded before SIGCONT, deployed at the end: an older release written back as deployed
  rewritten=$(echo "$joined" | awk '$2 == "superseded" && $5 == "deployed" {print $1}' | tr '\n' ' ')
  echo "--- old leader $L1 after SIGCONT (previous container log)"
  kubectl -n flux-system logs "$L1" --previous 2>/dev/null \
    | jq -rR --arg t "$resumed_at" 'fromjson? | select(.ts? and .ts >= $t) | "  \(.ts) \(.msg) \(.error // .err // "")"' | cut -c1-220 | head -20 || true
  echo "--- new leader $took"
  kubectl -n flux-system logs "$took" 2>/dev/null \
    | jq -rR 'fromjson? | select(.msg? and (.msg | test("^(release |running |no further action)"))) | "  \(.ts) \(.msg)"' | tail -8 || true
  deployed=$(helm_revisions | awk '$2 == "deployed" {print $1}' | tr '\n' ' ')
  ndeployed=$(echo "$deployed" | wc -w | tr -d ' ')
  live=$(kubectl -n $NS get deploy $HR -o jsonpath='{.spec.template.metadata.annotations.rev}')
  latest_vals=$(helm --kubeconfig "$KUBECONFIG" -n $NS get values $HR -o json | jq -r '.podAnnotations.rev')
  canceled=$(helm_revisions | awk -v s="$start" '$1 >= s' | grep -c "context canceled" || true)
  upgrades=$(helm_revisions | awk -v s="$start" '$1 >= s' | wc -l | tr -d ' ')
  echo "--- checks"
  echo "deployed revisions:        $ndeployed ($deployed)"
  echo "revisions in this run:     $upgrades ($(revs_from "$start"))"
  echo "written by the old leader after SIGCONT ('context canceled'): $canceled"
  echo "superseded before SIGCONT, deployed at the end: ${rewritten:-none}"
  echo "live pod template rev:     $live; latest deployed revision values rev: $latest_vals; desired rev: $(kubectl -n $NS get hr $HR -o jsonpath='{.spec.values.podAnnotations.rev}')"
  echo "HelmRelease:               $(hr_status) history=[$(hr_history_versions)]"
  summary+=("run $n $spec: deployed=$ndeployed ($deployed) rewritten-as-deployed=${rewritten:-none} revisions=$upgrades live=$live latest=$latest_vals | $(hr_status) history=[$(hr_history_versions)]")
  kubectl -n $NS delete hr $HR --wait=true --timeout=300s >/dev/null 2>&1 || log "could not delete $HR"
done

echo
echo "===== summary"
printf '%s\n' "${summary[@]}"
