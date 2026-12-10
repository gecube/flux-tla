#!/bin/bash
# B control: an upgrade that fails on its own (image tag does not exist, timeout 2m), no kills.
. "$(dirname "$0")/lib.sh"
echo "$(ts) start: $(hr_status)"
kubectl -n $NS patch hr $HR --type=merge -p '{"spec":{"values":{"image":{"tag":"does-not-exist-control"}}}}'
DURATION=${DURATION:-720} "$HERE/watch.sh"
helm_hist
