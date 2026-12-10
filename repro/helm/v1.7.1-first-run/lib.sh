# Source me: . ./lib.sh
# Everything uses the cluster's own kubeconfig, never the user's context.
HERE="$(cd "$(dirname "${BASH_SOURCE:-$0}")" && pwd)"
export KUBECONFIG="$HERE/kubeconfig"
NODE=flux-helm-repro-control-plane
NS=default
HR=podinfo

ts() { date -u +%H:%M:%S; }

# Counters, conditions and Helm-side status in one line.
hr_status() {
  kubectl -n $NS get hr $HR -o go-template='failures={{or .status.failures 0}} upgradeFailures={{or .status.upgradeFailures 0}} installFailures={{or .status.installFailures 0}} lastAction={{.status.lastAttemptedReleaseAction}}{{range .status.conditions}} {{.type}}={{.status}}/{{.reason}}{{end}}{{"\n"}}'
}

helm_hist() { helm --kubeconfig "$KUBECONFIG" -n $NS history $HR 2>&1 | cut -c1-140; }

# Status of the newest Helm release secret.
helm_last() {
  kubectl -n $NS get secret -l owner=helm,name=$HR -o go-template='{{range .items}}{{.metadata.labels.version}} {{.metadata.labels.status}} rv={{.metadata.resourceVersion}}{{"\n"}}{{end}}' | sort -n | tail -${1:-1}
}

# SIGKILL helm-controller inside the kind node: no graceful shutdown, no status patch.
hc_restarts() { kubectl -n flux-system get pod -l app=helm-controller -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}'; }

kill_hc() {
  HC_RESTARTS_BEFORE=$(hc_restarts)
  docker exec $NODE pkill -9 -f '^helm-controller ' && echo "$(ts) SIGKILL helm-controller"
}

# After kill_hc: wait until kubelet has restarted the container and it is ready again.
wait_hc_ready() {
  local i
  for i in $(seq 1 150); do
    [ "$(hc_restarts)" -gt "${HC_RESTARTS_BEFORE:--1}" ] && break
    sleep 2
  done
  for i in $(seq 1 150); do
    [ "$(kubectl -n flux-system get pod -l app=helm-controller -o jsonpath='{.items[0].status.containerStatuses[0].ready}')" = true ] && return 0
    sleep 2
  done
}

# Wait until the newest Helm release secret has the given status (e.g. pending-upgrade).
wait_helm_status() {
  local i
  for i in $(seq 1 ${2:-90}); do
    helm_last | grep -q " $1 " && return 0
    sleep 2
  done
  return 1
}

newest_ver() { helm_last | awk '{print $1}'; }

# Wait for a pending-upgrade release secret with version > $1.
wait_new_pending_upgrade() {
  local i v st
  for i in $(seq 1 ${2:-200}); do
    read -r v st _ <<<"$(helm_last)"
    [ -n "$v" ] && [ "$v" -gt "$1" ] && [ "$st" = pending-upgrade ] && return 0
    sleep 2
  done
  return 1
}

# Back to a healthy, freshly generated spec (a new generation resets the counters).
reset_good() {
  kubectl -n $NS patch hr $HR --type=json -p '[{"op":"replace","path":"/spec/values","value":{"replicaCount":1}}]' >/dev/null
  kubectl -n $NS annotate hr $HR --overwrite reconcile.fluxcd.io/requestedAt="$(date +%s)" >/dev/null
  kubectl -n $NS wait hr/$HR --for=condition=Ready --timeout=${1:-400s} >/dev/null && echo "$(ts) reset: $(hr_status)"
}
