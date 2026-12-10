# helm-controller repro on kind

These runs check two things against a real helm-controller:

- A: Unlock overwrites a pending operation while another writer is still
  running it.
- B: an upgrade cut short by a hard kill is never counted against the retries.

## Setup

| | Version |
|---|---|
| kind | v0.33.0, node v1.37.0, OrbStack |
| flux CLI | v2.10.0 |
| helm-controller | ghcr.io/fluxcd/helm-controller:v1.7.1 (default args, leader election on) |
| source-controller | ghcr.io/fluxcd/source-controller:v1.10.1 |
| helm CLI (second writer) | v4.3.2 |
| chart | oci://ghcr.io/stefanprodan/charts/podinfo 7.0.0 |

```sh
kind create cluster --name flux-helm-repro --kubeconfig ./kubeconfig
export KUBECONFIG=$PWD/kubeconfig      # lib.sh sets this too; never the default context
flux install --components=source-controller,helm-controller
kubectl apply -f base.yaml             # HelmRelease: timeout 2m, upgrade.remediation.retries 1
```

`lib.sh` holds the helpers. `hr_status` prints the counters and conditions.
`helm_last` prints the newest Helm release secrets with their status and
resourceVersion. `kill_hc` sends SIGKILL to helm-controller inside the kind
node; that gives no graceful shutdown and no final status patch.

## B control: a normal failure is counted

`./b-control.sh` (log: `b-control.log`) sets an image tag that does not exist,
with no kills.

```
14:00:50 failures=1 upgradeFailures=1 ... helm: 2 failed, 3 pending-rollback
14:03:06 failures=2 upgradeFailures=2 ... helm: 4 failed, 5 pending-rollback
Stalled=True RetriesExceeded: Failed to upgrade after 2 attempt(s)
```

Two attempts, then a rollback, then Stalled. This is the documented behaviour.

## B: attempts cut short by SIGKILL are not counted — reproduced

`KILLS=5 ./b-kill.sh` (log: `b-kill.log`) uses the same failing upgrade. Each
upgrade attempt gets SIGKILL 15 s after it goes pending-upgrade. The loop
labels in this log are wrong: a helper overwrote `i`. The script is fixed now.

```
14:03:43 v6  pending-upgrade  failures=0 upgradeFailures=0  SIGKILL
14:04:37 v7  pending-upgrade  failures=0 upgradeFailures=0  SIGKILL
14:05:47 v8  pending-upgrade  failures=0 upgradeFailures=0  SIGKILL
14:07:11 v9  pending-upgrade  failures=0 upgradeFailures=0  SIGKILL
14:08:59 v10 pending-upgrade  failures=0 upgradeFailures=0  SIGKILL   (no more kills)
14:11:16 v11 pending-upgrade  failures=0 upgradeFailures=0
14:13:15 failures=1 upgradeFailures=1 Stalled=True/MissingRollbackTarget
```

After each restart, helm-controller logged this sequence:

```
release locked: release with status 'pending-upgrade'
running 'unlock' action with timeout of 2m0s
release not managed by controller: release not observed to be made for object
running 'upgrade' action with timeout of 2m0s
```

Observed:

- **Five attempts were made and none was counted.** With retries=1 there
  were 6 upgrade attempts in total; the control stopped after 2.
- **Unlock writes `failed` and does not count it.** v6–v10 end as
  `Release unlocked from stale 'pending-upgrade' state`.
- **After the kills stopped there was one normal failure, and the counter
  reached 1.** The run then went Stalled with `MissingRollbackTarget`, not
  RetriesExceeded: `status.history` holds only `v11 failed`, and the
  `deployed` v5 is no longer in it.
- **The broken release stayed in the cluster.** The Deployment kept the image
  that does not exist and had no ready pod; the podinfo chart uses
  maxUnavailable 1. The control run, by contrast, ended with a rollback.

Inferred from these logs, not traced further in this repro: after Unlock the
release counts as "not managed", so the controller upgrades again without
checking the retries. If every attempt dies (for example an OOM on a large
chart), this loops forever and never goes Stalled.

## A: Unlock during a manual `helm upgrade` — reproduced

`./a-second-writer.sh` (log: `a-second-writer.log`) starts a manual upgrade
from the helm v4 CLI. The upgrade uses `--reuse-values`, a 90 s readiness
delay, a `writer=manual` pod annotation, `--force-conflicts`, `--wait` and a
5 m timeout. While it is pending, the script asks helm-controller to
reconcile.

Without `--force-conflicts`, helm v4 server-side apply fails on the fields
owned by `helm-controller` (`a-second-writer.ssa-conflict.log`). With the
flag:

```
14:16:49 manual helm upgrade holds v15 pending-upgrade
14:16:54 requested helm-controller reconcile
14:16:57 cli=running   | helm: 14 deployed, 15 failed (rv 3318), 16 pending-upgrade
14:17:07 manual helm CLI exited rc=0  ("Release has been upgraded", REVISION 15)
14:17:08               | helm: 14 superseded, 15 deployed (rv 3393), 16 pending-upgrade
14:17:10               | helm: 15 deployed, 16 deployed
14:17:13 Ready=True/UpgradeSucceeded
```

helm-controller log for the same run:

```
14:16:54.649 release locked: release with status 'pending-upgrade'
14:16:54.670 running 'unlock' action
14:16:54.850 release not managed by controller: release not observed to be made for object
14:16:54.903 running 'upgrade' action
14:17:10.684 release in-sync with desired state
```

Observed:

- **helm-controller unlocked v15 (pending to failed) while the CLI was still
  running it.** It then ran its own upgrade (v16) at the same time.
- **The CLI then wrote `deployed` over the unlock's `failed` on v15.** The
  resourceVersion went from 3318 to 3393, and the write was not rejected.
- **The final history has two `deployed` revisions, 15 and 16.**
- **The live Deployment matches neither release record.** It has
  `writer=manual` (from v15) together with `readinessDelay=1` (from v16).
  helm-controller still reports Ready and "in-sync" (drift detection is off by
  default).
- **The CLI reported success after about 18 s, not 90 s.** Its watcher saw the
  Deployment become ready with helm-controller's readiness value.

## Leader variant: overlapping writes seen, no corruption in one run

`OVERLAP=15 ./leader.sh` (log: `leader.log`) runs 2 helm-controller replicas
with the default leader election settings. The leader L1 (`76ggj`) starts an
upgrade that takes about 90 s (readiness delay, 4 m timeout). The script sends
SIGSTOP to L1's process while the release is pending-upgrade, waits for L2
(`glvsp`) to take the lease and act, then sends SIGCONT to L1.

```
14:22:02 L1: running 'upgrade' (v18)
14:22:14 SIGSTOP L1                       helm: 17 deployed, 18 pending-upgrade (rv 4011)
14:22:54 L2: Successfully acquired lease
14:22:54 L2: release locked → unlock      helm: 18 failed (rv 4151)
14:22:55 L2: not managed → running 'upgrade' (v19)
14:23:14 SIGCONT L1
14:23:14 L1: Stopping and waiting for leader election runnables
                                          helm: 18 failed (rv 4192)  "Upgrade failed: context canceled"
14:23:25 L1: failed to wait for object to sync in-cache after patching; Failed to renew lease
14:23:41 L2: v19 deployed, Ready=True
```

Observed:

- **L2 unlocked the release that L1 was still running.** L1 was paused, not
  dead.
- **After resuming, L1 wrote to v18 once more.** The resourceVersion went from
  4151 to 4192, and the description changed from the unlock text to
  `context canceled`. L1 also tried to patch the HelmRelease status after it
  had lost the lease; that is the patch after a cancelled context in
  `atomic_release.go`. So the deposed leader did write after the new leader
  took over.
- **In this single run the overlap did no harm.** controller-runtime
  cancelled L1's context as soon as it resumed, so L1's Helm action failed
  instead of completing. L2's later writes won.
- **Not observed:** L1 finishing its upgrade and writing `deployed` after the
  handover.

The second `deployed` (v15) in this history is left over from run A.

## Rerun

```sh
. ./lib.sh
./b-control.sh; reset_good
KILLS=5 ./b-kill.sh; reset_good
./a-second-writer.sh; reset_good
./leader.sh
kind delete cluster --name flux-helm-repro
```

The cluster was deleted after these runs. Recreate it with the Setup commands.
