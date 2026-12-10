# helm-controller repros on kind

Two scripts, one per problem. Each creates its own kind cluster with its own
kubeconfig, installs source-controller and helm-controller from a pinned Flux
release, runs the scenario, prints what it checks, and deletes the cluster
(`KEEP=1` keeps it).

Requirements: docker, kind, kubectl, the flux CLI, helm v4, jq.

| Script | What it shows |
|---|---|
| `b-interrupted-upgrade.sh` | An upgrade interrupted by a helm-controller restart is not counted, the history is cleared, and the rollback target is lost |
| `a-second-writer.sh` | Unlock writes `failed` over a release that a manual `helm upgrade` is still running |

Settings, through environment variables:

| Variable | Default | |
|---|---|---|
| `FLUX_VERSION` | `v2.10.2` | helm-controller v1.7.3 |
| `KIND_NODE_IMAGE` | `kindest/node:v1.37.0` | |
| `HC_IMAGE` | | a local helm-controller image to test, loaded with `kind load` |
| `SIGNAL` | `KILL` | b only: `KILL`, `TERM` or `none` |
| `KILLS` | `3` | b only: how many attempts to interrupt |
| `KEEP` | `0` | `1` keeps the cluster |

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

## Earlier run

`v1.7.1-first-run/` has the first runs, on helm-controller v1.7.1 / Flux
v2.10.0. They included a leader-election variant with 2 replicas and a
paused leader.
