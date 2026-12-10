# Shared setup for the helm-controller repros. Source it from a scenario script.
#
# Requirements: docker, kind, kubectl, flux CLI, helm v4, jq.
# Every command uses the cluster's own kubeconfig, never your current context.
set -euo pipefail

CLUSTER=${CLUSTER:-flux-hc-repro}
KIND_NODE_IMAGE=${KIND_NODE_IMAGE:-kindest/node:v1.37.0}
FLUX_VERSION=${FLUX_VERSION:-v2.10.2}   # helm-controller v1.7.3, source-controller v1.10.x
HC_IMAGE=${HC_IMAGE:-}                  # optional: a locally built helm-controller image
WORKDIR=${WORKDIR:-$(mktemp -d)}
export KUBECONFIG="$WORKDIR/kubeconfig"
NODE="$CLUSTER-control-plane"
NS=default
HR=podinfo

ts() { date -u +%H:%M:%S; }
log() { echo "$(ts) $*"; }

setup_cluster() {
  log "creating kind cluster $CLUSTER (kubeconfig $KUBECONFIG)"
  kind create cluster --name "$CLUSTER" --image "$KIND_NODE_IMAGE" --kubeconfig "$KUBECONFIG" >/dev/null
  flux install --version="$FLUX_VERSION" --components=source-controller,helm-controller >/dev/null
  if [ -n "$HC_IMAGE" ]; then
    kind load docker-image "$HC_IMAGE" --name "$CLUSTER" >/dev/null
    kubectl -n flux-system set image deploy/helm-controller manager="$HC_IMAGE" >/dev/null
    kubectl -n flux-system patch deploy/helm-controller --type=json \
      -p '[{"op":"replace","path":"/spec/template/spec/containers/0/imagePullPolicy","value":"IfNotPresent"}]' >/dev/null
  fi
  kubectl -n flux-system rollout status deploy/helm-controller --timeout=180s >/dev/null
  log "helm-controller image: $(kubectl -n flux-system get deploy helm-controller -o jsonpath='{.spec.template.spec.containers[0].image}')"
}

# OCIRepository with the podinfo chart and a HelmRelease with
# upgrade.remediation.retries=$1 (rollback strategy) and a 2m timeout.
apply_release() {
  kubectl apply -f - >/dev/null <<EOF
apiVersion: source.toolkit.fluxcd.io/v1
kind: OCIRepository
metadata:
  name: podinfo
  namespace: $NS
spec:
  interval: 10m
  url: oci://ghcr.io/stefanprodan/charts/podinfo
  ref:
    tag: 7.0.0
  layerSelector:
    mediaType: application/vnd.cncf.helm.chart.content.v1.tar+gzip
    operation: copy
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata:
  name: $HR
  namespace: $NS
spec:
  interval: 1m
  timeout: 2m
  chartRef:
    kind: OCIRepository
    name: podinfo
  upgrade:
    remediation:
      retries: $1
  values:
    replicaCount: 1
EOF
  kubectl -n $NS wait hr/$HR --for=condition=Ready --timeout=300s >/dev/null
  log "HelmRelease ready: $(hr_status)"
}

hr_status() {
  kubectl -n $NS get hr $HR -o go-template='failures={{or .status.failures 0}} upgradeFailures={{or .status.upgradeFailures 0}}{{range .status.conditions}}{{if or (eq .type "Ready") (eq .type "Stalled")}} {{.type}}={{.status}}/{{.reason}}{{end}}{{end}}'
}

hr_history_versions() {
  kubectl -n $NS get hr $HR -o jsonpath='{range .status.history[*]}{.version}:{.status} {end}'
}

# Helm releases as "version status description", oldest first.
helm_revisions() {
  helm --kubeconfig "$KUBECONFIG" -n $NS history $HR -o json | jq -r '.[] | "\(.revision) \(.status) \(.description)"'
}

newest_revision() { helm_revisions | tail -1 | awk '{print $1}'; }
newest_status() { helm_revisions | tail -1 | awk '{print $2}'; }

# Wait for a pending-upgrade revision newer than $1. Returns 1 on timeout ($2 seconds).
wait_pending_upgrade_after() {
  local end=$(( $(date +%s) + ${2:-400} )) v st
  while [ "$(date +%s)" -lt "$end" ]; do
    read -r v st _ <<<"$(helm_revisions | tail -1)"
    if [ -n "$v" ] && [ "$v" -gt "$1" ] && [ "$st" = pending-upgrade ]; then return 0; fi
    sleep 2
  done
  return 1
}

# Decisions logged by the running helm-controller container.
hc_log() {
  kubectl -n flux-system logs deploy/helm-controller 2>/dev/null \
    | jq -rR 'fromjson? | select(.msg? and (.msg | test("^(release |running |no further action)"))) | "  helm-controller: \(.msg)"' || true
}

hc_restarts() {
  kubectl -n flux-system get pod -l app=helm-controller \
    -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}'
}

# Send a signal to the helm-controller process inside the kind node.
# KILL: no graceful shutdown, nothing more is written. TERM: graceful.
signal_hc() {
  local before
  before=$(hc_restarts)
  docker exec "$NODE" pkill "-$1" -f '^helm-controller ' >/dev/null
  log "sent SIG$1 to helm-controller"
  local end=$(( $(date +%s) + 400 ))
  while [ "$(date +%s)" -lt "$end" ] && [ "$(hc_restarts)" -le "$before" ]; do sleep 2; done
  kubectl -n flux-system wait pod -l app=helm-controller --for=condition=Ready --timeout=400s >/dev/null
}

teardown() {
  if [ "${KEEP:-0}" = 1 ]; then
    log "KEEP=1: cluster $CLUSTER kept, KUBECONFIG=$KUBECONFIG"
  else
    kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 \
      || kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 \
      || echo "could not delete kind cluster $CLUSTER; run: kind delete cluster --name $CLUSTER"
  fi
}
