# HelmRelease.tla

helm-controller's AtomicRelease against Helm storage, with an optional second
writer: a `helm upgrade` run by hand, a paused old leader, or another shard.
The model follows fluxcd/helm-controller `d00b783` and helm.sh/helm/v4
v4.3.3. The header of `HelmRelease.tla` maps each step to the code.

```sh
./check.sh                 # 32 configs, ~1 min
./run.sh CrashLoopDefault  # one config, with the trace
```

`run.sh` passes `-deadlock`: the revision bound (`MaxRev`) stops the search.
To show that a passing config was not cut short by that bound, every passing
config also checks `BoundNotHit`.

## B. A kill during an upgrade: endless retries and a lost rollback

Code facts:
- `upgrade.go:110` increments the failure count only after `RunUpgrade`
  returns.
- The release a crashed attempt created never reaches `status.history`,
  because the status patch did not run.
- After a restart, the release is Locked and `Unlock` writes `failed` over
  it.
- `observeUnlock` only updates a snapshot that is already in the history, so
  the release stays "not observed to be made for object". That makes it
  Unmanaged.
- For Unmanaged, `actionForState` calls `ClearHistory()` and runs an upgrade.
  It checks neither the retries nor the counters.

The kind run in `../repro/helm` shows this path in the logs, the counters
staying at 0 through 5 killed attempts, and a final
`Stalled MissingRollbackTarget` with the broken image left in place.

| Config | Retries | Upgrade outcome | Result |
|---|---|---|---|
| CrashLoopDefault | 0 (default) | kills the controller | AttemptsBounded violated |
| CrashLoop | 1 | kills the controller | AttemptsBounded violated |
| CrashThenFail | 1 | a kill, then an ordinary failure | MissingRollbackTarget (matches the kind run) |
| RandomCrashRollback | 1 | ok/fail, plus 1 unrelated kill | MissingRollbackTarget |
| FailCounted | 1 | fails | ok: rollback, then Stalled RetriesExceeded |
| RandomCrashAttempts | 1 | ok/fail, plus 2 kills | ok: at most one extra attempt per kill |
| CountOnUnlock, CountBeforeRun | 1 | kills the controller | still violated: Unmanaged ignores the counters |
| UnlockAdopt(Default) | 1 / 0 | any | ok |
| UnlockAdoptRandomCrash | 1 | ok/fail, plus 1 kill | MissingRollbackTarget: a kill after Helm's final write is not covered |
| WriteAhead(Default) | 1 / 0 | any, plus 1 kill | ok |
| GracefulStopAttempts / GracefulStopRollback | 1 | fails, plus SIGTERM during apply | AttemptsBounded / MissingRollbackTarget violated |
| GracefulStopUnlockAdopt | 1 | same | MissingRollbackTarget: no unlock is involved |
| FixedAdoptPatch(Default) | 1 / 0 | any, plus 2 SIGTERMs | ok |
| FixedAdoptPatchHardKill | 1 | ok/fail, plus 1 SIGKILL | MissingRollbackTarget: a SIGKILL right after Helm's final write |

`UnlockAdopt`: unlock adds the release to the history and counts a failure.
It is small, and it fixes the loop and the rollback after a kill during
apply/wait. `WriteAhead`: patch the pending release into the history (and
count the attempt) right after Helm creates it and before apply/wait. That
also covers a kill between Helm's final write and the status patch. It is the
same write-ahead pattern as the kustomize-controller inventory.

**Graceful stop (SIGTERM).** The kind runs on v1.7.3 showed a second
path. Helm writes the release as `failed` ("context canceled"), but the
deferred status patch in `HelmReleaseReconciler.Reconcile` uses the
canceled context and fails. The release is then "not observed" and goes the
same Unmanaged way, with no unlock involved. `CStop` models this.
`FixPatchOnCancel` is the fix: the final patch uses a new context.

**The fix as implemented** is `FixUnlockAdopt` + `FixPatchOnCancel`
(`FixedAdoptPatch*`), on gecube/helm-controller `fix-unlock-unobserved`.
Kind runs with it: `../repro/helm`.

## A. Unlock breaks Helm's lock

The kind run (`../repro/helm`, helm-controller v1.7.1, helm v4.3.2) showed:
- helm-controller unlocked a manual `helm upgrade --wait` that was still
  running, then started its own upgrade.
- The CLI finished and wrote `deployed` over the unlock.
- In the end both v15 and v16 were `deployed`, and the live Deployment matched
  neither release. helm-controller still reported Ready.

Code facts:
- Helm treats a pending last release as its lock: `pkg/action/upgrade.go`
  says "This should act as a pessimistic lock".
- `unlock.go` writes `failed` over any pending release as soon as it sees
  one. It does not check the release's age or who wrote it.
- Helm's Secrets driver `Update` sends no resourceVersion, so the last writer
  wins.

| Config | Fix | Second writer | Result |
|---|---|---|---|
| TwoWritersUnlock / Concurrent / Deployed | none | yes | Unlock hits a live operation; two actions apply at once; two `deployed` revisions |
| UnlockAge | unlock only once the writer is gone (age > its timeout) | yes, plus 1 kill | ok |
| UnlockAgeFrozen* | same | paused past the age | two `deployed` revisions, concurrent applies |
| UnlockAgeFrozenCAS | age + Helm storage updates with resourceVersion | paused | ok for storage; applies still overlap |
| CASOnly* | resourceVersion only | yes | storage ok; applies overlap |

Trace for two `deployed` revisions (13 steps):
1. W creates rev2 `pending` and applies its resources.
2. The controller unlocks rev2 (`failed`).
3. The controller upgrades: rev3 is `deployed` and rev1 is `superseded`.
4. W writes rev2 `deployed`.

An age check (comparing the release's `LastDeployed` with the action timeout)
handles a writer that is killed or that respects its timeout. It does not
handle one that is paused and resumes. Conditional writes in Helm storage keep
the records consistent, but nothing in this design prevents two applies from
overlapping when a writer comes back from a pause. That would need fencing in
the apply itself.

## Limits

- One HelmRelease; the upgrade remediation uses the rollback strategy.
- Not modelled: install, tests, drift correction, uninstall, the
  `RetryOnFailure` strategy.
- The second writer runs only one upgrade.
- There is no time. "Frozen" means the writer looks gone to an age check but
  is still running.
- Bounds: up to 12 revisions, 2 controller kills.
