# flux-tla

An experiment in finding defects in the Flux controllers with TLA+. Parts of
the controllers are modelled by hand from a pinned commit and checked with the
TLC model checker. Every counterexample is then confirmed on the real code,
with envtest or on a kind cluster, before it is reported. Whether the approach
pays off is still to be decided.

It follows [argoproj/argo-cd#31585](https://github.com/argoproj/argo-cd/issues/31585)
and [Formal verification of Go using TLA+ and Lean 4](https://www.alexecollins.com/formal-verification-of-go-using-tla-and-lean-4/).
Tracking issue: [fluxcd/flux2#6261](https://github.com/fluxcd/flux2/issues/6261).

TLA+ models of kustomize-controller, checked with TLC:

- `KustomizePrune.tla`: apply → inventory → prune, the finalizer
  (deletionPolicy), `prune: disabled`, reads from the informer cache, and the
  FAQ procedures for moving an object between Kustomizations;
- `KustomizeDeps.tla`: `dependsOn`.

The models follow fluxcd/kustomize-controller `9ed68b7` and fluxcd/pkg
`3a999db`. Each module header maps its steps to lines in the code.

Other parts:

- `helm/`: helm-controller AtomicRelease and Helm storage (an upgrade
  interrupted by a restart, Unlock against a second writer);
- `repro/helm/`: the same two problems reproduced on kind;
- `lean/`: go2lean on `inventory.Diff` and the image policies;
- `negative/`: a check that found no defect (helm-controller and the stale
  cache);
- `patches/`: fixes with tests (`ssa.Delete` preconditions, Kustomization
  read through the APIReader).

## Run

```sh
./check.sh            # all configs, ~3 min
SLOW=1 ./check.sh     # plus AllFixedStale, ~10 min more
./run.sh PartialApply # one config; prints the counterexample trace
MODULE=KustomizeDeps ./run.sh DepsCycle
```

TLC is `tla2tools.jar` v1.7.4 from `~/.cache/tla-tools`. If there is no local
Java, it runs in the `eclipse-temurin:21-jre` image.

## Properties

- `NoOrphan`: once every Kustomization is idle and has applied the current
  revision, each object Flux created is in its owner's source or
  status.inventory. An object in neither will never be pruned.
- `NoLeftoverAfterDelete`: once a Kustomization with prune is deleted,
  nothing labelled for it is left (except objects marked `prune: disabled`).
- `NoForeignPrune` / `NoExcludedPrune`: a delete never hits an object that,
  when the DELETE is sent, carries another Kustomization's labels or
  `prune: disabled`.
- `NoDowntime` (moves): Flux never deletes an object that a current source
  wants. `MoveCompletes`: after the last step, the object belongs to B and A
  no longer lists it.
- `Converges` (dependsOn): after the last commit, every Kustomization that is
  not suspended applies the latest revision.

## Results

Faults: crashes of the controller, failed status patches, commits, deletions
and `kubectl annotate` at any step. "Stale cache" means a reconcile may read
the Kustomization from an informer cache that has not seen the last patch
yet.

| Config | Fix | Faults | Result |
|---|---|---|---|
| PartialApply | none | – | NoOrphan violated (kustomize-controller#1803) |
| CrashAfterApply | none | 1 crash | NoOrphan violated |
| MergeOnce | partial change set in the final patch | – | ok |
| MergeOnceCrash / MergeOncePatchFail | same | 1 crash / 1 failed patch | NoOrphan violated |
| StagePatchCrash | patch after each stage | 1 crash | NoOrphan violated |
| WriteAhead(Big) | patch inventory ∪ desired before apply | up to 2 crashes, 2 failed patches | ok |
| ForeignPrune | none | – | NoForeignPrune violated |
| Precondition | DELETE with resourceVersion precondition | – | ok |
| AllFixed | write-ahead + precondition | 1 crash, 1 failed patch | ok |
| FinPartialApply / FinCrash | none | deletion + partial apply / crash | NoLeftoverAfterDelete violated |
| FinStale | none | deletion, stale cache | NoLeftoverAfterDelete violated |
| FinWriteAhead | write-ahead | deletion, crash, failed patch | ok |
| FinStaleFreshRead | read the Kustomization with the APIReader | deletion, stale cache | ok |
| FinPrecondition | precondition | deletion, 2 Kustomizations | ok |
| StaleRead | none | stale cache | NoOrphan violated |
| StaleWriteAhead | write-ahead + precondition | stale cache | NoOrphan violated |
| StaleFreshRead | APIReader | stale cache | ok |
| StaleLock | optimistic lock on status patches | stale cache | ok |
| AllFixedStale (SLOW) | write-ahead + precondition + APIReader | all of the above, 2 Kustomizations | ok (26M states, 10 min) |
| AnnotateRace | none | `kubectl annotate prune=disabled` | NoExcludedPrune violated |
| AnnotatePrecondition | precondition | same | ok |
| MoveDirect | – | move in one commit | NoDowntime violated (known) |
| MoveAnnot / MovePruneFalse | – | FAQ procedure, crash, failed patch, stale cache | ok |
| MoveAnnotNoVerify / MovePruneFalseNoVerify | – | FAQ procedure without its checks | NoDowntime violated |
| DepsChain / DepsFanIn | – | 2 commits, 1 failure, interval runs | Converges holds |
| DepsFanInBackToBack | – | dependencies reconcile back to back forever | Converges violated |
| DepsCycle | – | A → B → A | Converges violated (documented) |
| DepsSuspended | – | dependency suspended | Converges violated |
| DepsSpuriousNotReady | – | interval run of a dependency | Ready=False reachable |

The `Reach*` configs are sanity checks and must fail. They show that the
passing configs reach the states their properties are about: quiescence
after the whole fault budget, a finalized Kustomization, a precondition or
lock conflict, a reconcile that started from a stale cache, the end of a
move.

## Findings

1. **#1803, choosing a fix.** Returning the partial change set and patching
   once fixes the reported case, but it loses the objects if the process dies
   or the final patch fails. Patching after each stage narrows that window
   but does not close it. Writing the inventory ahead
   (`old ∪ desired`, before `ApplyAllStaged`) closes it within the model's
   bounds, for prune and for the finalizer. It costs one extra status patch,
   and only in reconciles that add new objects. Implementation caveats the
   model does not cover:
   - the inventory IDs written ahead must be normalised the same way as the
     change set (for example, a cluster-scoped object that has a namespace in
     its manifest);
   - the inventory briefly lists objects that do not exist yet.
2. **Same orphan without a rejected object.** If the process dies after
   apply and before the status patch, and the next revision drops the new
   object, that object is orphaned. The same holds when the Kustomization is
   deleted instead.
3. **`ssa.Delete` does a GET, the label and exclusion checks, then a DELETE,
   with no preconditions.** If another Kustomization takes the object, or
   someone marks it `prune: disabled`, between the two calls, the prune or
   the finalizer deletes it anyway.
   `patches/pkg-ssa-delete-preconditions.patch` (on fluxcd/pkg `3a999db`)
   contains:
   - an envtest test that fails on current code;
   - a fix: DELETE with the UID and resourceVersion from the GET, and on 409
     the GET and checks run again (`retry.RetryOnConflict`).

   With the fix, the new test and the whole `ssa` suite pass. The impact is
   small: moving an object in one commit already deletes it when A prunes
   before B applies. The race only breaks the order where B was first.
4. **The inventory is read from the informer cache and written back with a
   merge patch that has no lock.** `Reconcile` reads the Kustomization with
   the cached client (`kustomization_controller.go:146`). The status patch is
   a JSON merge patch from that object (`pkg/runtime/patch/patch.go:259`).
   When a reconcile starts right after the previous one patched the
   inventory, it can see the old inventory. Two consequences:
   - **prune:** it computes stale objects from the old inventory and
     overwrites the new one. Example: commit 1 adds `x`, commit 2 renames `x`
     to `y` while commit 1 is being reconciled. `x` then stays in the
     cluster, in no inventory, and is never pruned.
   - **finalizer:** the Kustomization is deleted while a reconcile that
     creates objects is running. Finalize reads the old inventory, deletes
     only that, and removes the finalizer.

   Both happen on unmodified code, with the real manager and cache:
   `patches/kc-stale-cache-inventory.patch` adds `internal/stalerepro`
   (envtest, no Vault).

   | Run | Quick commits: `x` leaked | Deletion: `x` left |
   |---|---|---|
   | Without the fix | 5/20, 6/20 | 7/20, 9/20 |
   | With the fix (APIReader in Reconcile) | 0/20 | 0/20 |

   The trigger is an event that arrives while the previous reconcile is
   running, which makes controller-runtime start the next one immediately.
   Write-ahead does not help here: it writes from the same stale base. An
   optimistic lock on status patches also passes in the model, but it was
   not tested in Go. The cost of the fix is one uncached GET per reconcile.
   Upstream has #1583 (stale cache of sources, which led to
   `DirectSourceFetch`); I found no issue for the Kustomization itself.
5. **Moving objects (FAQ).** Both procedures (`prune: false` on A, or the
   `prune: disabled` annotation) are safe in the model, with crashes, failed
   patches and a stale cache. They become unsafe when their checks are
   skipped. For the annotation procedure, that means pushing the move before
   A has applied the annotation: Flux reconciles only the latest revision, so
   two quick commits skip the annotated one. The `flux reconcile ks app1`
   step matters: an earlier version of the model checked only `flux tree`
   and let A's older reconcile put the object back into its inventory. With
   the annotation in place, the GET → DELETE window never matters, because
   the GET already sees the exclusion.
6. **dependsOn.**
   - Chains and fan-ins converge, as long as a dependency stays Ready
     between its reconciles. With back-to-back reconciles, a dependent can
     starve (theoretical).
   - Cycles never converge (documented).
   - A suspended dependency on the same source freezes its dependents at
     their last revision ("revision is not up to date"). The spec does not
     mention the revision check at all.
   - Every reconcile, interval runs included, sets Ready=Unknown at its start
     (line 352). A dependent that checks at that moment marks itself
     Ready=False (DependencyNotReady) and waits for the requeue interval,
     although nothing changed. `internal/stalerepro/deps_test.go` reproduces
     it. This is cosmetic, but it shows up in Ready-based alerts.

## Limits

- Bounded runs: up to 2 Kustomizations, 3 objects, 4 commits, 2 crashes, 2
  failed patches, 1 deletion, 1 annotation.
- Two apply stages. Health checks are not modelled; their status patch only
  shortens the windows.
- A status patch that does not change the inventory does not bump the
  resourceVersion. So the model sees fewer lock conflicts than reality, which
  is the safe side for safety properties.
- Cache lag is unbounded in the model. The Go tests show it is real at
  millisecond scale.
- `dependsOn`: one shared source, no `readyExpr`; the fairness assumptions
  are stated in `KustomizeDeps.tla`.
- The mapping from code to model is by hand. When Flux changes, rerun
  `git diff 9ed68b7..<new>` on the files listed in the module headers and
  update the models.
