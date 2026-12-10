# helm-controller repros on kind

Three scripts. Each creates its own kind cluster with its own
kubeconfig, installs source-controller and helm-controller from a pinned Flux
release, runs the scenario, prints what it checks, and deletes the cluster
(`KEEP=1` keeps it).

Requirements: docker, kind, kubectl, the flux CLI, helm v4, jq.

| Script | What it shows |
|---|---|
| `b-interrupted-upgrade.sh` | An upgrade interrupted by a helm-controller restart is not counted, the history is cleared, and the rollback target is lost |
| `a-second-writer.sh` | Unlock writes `failed` over a release that a manual `helm upgrade` is still running |
| `leader-handover.sh` | 2 replicas with leader election: the leader is paused (SIGSTOP) during an upgrade, the other replica takes over, the old leader resumes (SIGCONT) at a chosen point |

Settings, through environment variables:

| Variable | Default | |
|---|---|---|
| `FLUX_VERSION` | `v2.10.2` | helm-controller v1.7.3 |
| `KIND_NODE_IMAGE` | `kindest/node:v1.37.0` | |
| `HC_IMAGE` | | a local helm-controller image to test, loaded with `kind load` |
| `SIGNAL` | `KILL` | b only: `KILL`, `TERM` or `none` |
| `KILLS` | `3` | b only: how many attempts to interrupt |
| `KEEP` | `0` | `1` keeps the cluster |
| `RUNS` | 6 timings | leader-handover only: `after-unlock`, `after-ready`, `after-new-deployed`, each optionally `:change` |
| `RETRIES` | `1` | leader-handover only: `upgrade.remediation.retries` |

## Results

Runs on 2026-12-10, kind v0.33.0 on OrbStack (arm64), helm v4.3.2. Logs:
`b-*.log`, `a-v1.7.3.log`.

`b-interrupted-upgrade.sh`, `retries: 1`, an upgrade that fails after its
2m timeout, the signal sent 15 s after each new `pending-upgrade` revision, 3
times:

| helm-controller | Signal | Upgrade attempts | Rollbacks | End | `status.history` | Deployment image |
|---|---|---|---|---|---|---|
| v1.7.3 | none | 2 | 2 | Stalled RetriesExceeded | 5:deployed 4:failed 3:superseded | 7.0.0 |
| v1.7.3 | KILL | 4 | 0 | Stalled MissingRollbackTarget | 5:failed | does-not-exist |
| v1.7.3 | TERM | 4 | 0 | Stalled MissingRollbackTarget | 5:failed | does-not-exist |
| fix | KILL | 2 | 2 | Stalled RetriesExceeded | 5:deployed 4:failed 3:superseded | 7.0.0 |
| fix | TERM | 2 | 2 | Stalled RetriesExceeded | 5:deployed 4:failed 3:superseded | 7.0.0 |

"fix" is gecube/helm-controller `fix-unlock-unobserved` (commits 48eaf0d,
6c61b26), built locally and passed with `HC_IMAGE`.

`a-second-writer.sh` on v1.7.3:
- helm-controller wrote the manual revision 2 as `failed` while the CLI was
  still running, then upgraded to revision 3.
- The CLI then wrote revision 2 as `deployed`.
- Revisions 2 and 3 both ended `deployed`, and the HelmRelease reported
  `Ready=True`.
- The live pod template has `writer=manual` (from revision 2) with a
  readiness delay of 1 (from revision 3).

`leader-handover.sh`: a fresh release per run, readiness `initialDelaySeconds:
60`, `timeout: 5m`, default leader election (lease taken about 38 s after
SIGSTOP). The old leader resumes after the new leader unlocked its revision
(`after-unlock`), when the paused upgrade's `Deployment` is ready
(`after-ready`), or after the new leader's upgrade is deployed
(`after-new-deployed`). `:change` also changes the values while the leader is
paused. Logs: `leader-*.log`.

| helm-controller | retries | Resume point | Runs | Two `deployed` revisions | End |
|---|---|---|---|---|---|
| v1.7.3 | 1 | after-unlock (± change) | 2 | 0/2 | Ready, history = [new revision] |
| v1.7.3 | 1 | after-ready (± change) | 2 | 0/2 | Ready, history = [new revision] |
| v1.7.3 | 1 | after-new-deployed (± change) | 4 | 4/4 | Ready, history = [new revision] |
| v1.7.3 | 0 | after-unlock | 1 | 0/1 | Ready, new values applied |
| fix 6c61b26 | 1 | after-unlock | 1 | 0/1 | Ready after a rollback and a new upgrade, `upgradeFailures=1` |
| fix 6c61b26 | 1 | after-new-deployed (± change) | 2 | 2/2 | Ready, `upgradeFailures=1` |
| fix 6c61b26 | 0 | after-unlock | 1 | 0/1 | `Stalled=True/RetriesExceeded`, the new values not applied |

How the second `deployed` revision appears (v1.7.3, run 3 of
`leader-v1.7.3.log`): the new leader unlocks revision 3, upgrades to 4 and
supersedes 2. The old leader resumes, its wait ends with `context canceled`,
and Helm writes revision 3 `failed` and revision 2, its original release, back
from its in-memory copy as `deployed` (`recordRelease(originalRelease)` in
`pkg/action/upgrade.go`):

```
  v2: superseded rv=2570  ->  deployed rv=2584  <- written after SIGCONT
  v3: failed rv=2531      ->  failed rv=2581    <- written after SIGCONT
  v4: deployed rv=2571    ->  deployed rv=2571
```

## Earlier run

`v1.7.1-first-run/` has the first runs, on helm-controller v1.7.1 / Flux
v2.10.0. They included a leader-election variant with 2 replicas and a
paused leader.
