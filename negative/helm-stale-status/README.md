# helm-controller: stale HelmRelease from the cache (no defect)

We checked whether helm-controller has the stale-read problem found in
kustomize-controller (a reconcile reads the object from the informer cache
before the previous reconcile's status patch has arrived). It does not, on
v1.7.3 and on main `302cf16`.

Two things close the window:

1. **Status is patched after every action.** `AtomicRelease` patches status,
   including `status.history` and the failure counters, after every action
   inside its loop
   ([atomic_release.go#L328-L331](https://github.com/fluxcd/helm-controller/blob/v1.7.3/internal/reconcile/atomic_release.go#L328-L331)).
2. **`waitForHistoryCacheSync`.** It waits up to 10 s for the cache to hold
   the patched history before the reconcile returns
   ([helmrelease_controller.go#L176-L182](https://github.com/fluxcd/helm-controller/blob/v1.7.3/internal/controller/helmrelease_controller.go#L176-L182)).
   It was added in fluxcd/helm-controller@0a2041c for this purpose.

`stale_test.go.txt` is the envtest harness: the real manager, cache and
`HelmReleaseReconciler`, with Helm storage in the apiserver. The upgrade
fails after a 3 s timeout, and a second request is sent only while Helm
storage holds `pending-upgrade`.

| Run | Request during the upgrade | Stale read caused harm |
|---|---|---|
| v1.7.3 (`unmodified.log`) | 20/20 | 0/20 |
| v1.7.3 with the guard disabled locally (`noguard.log`) | 20/20 | 0/20 |

Every run ended with 2 Helm revisions, `history=[2 1]`,
`upgradeFailures=1`, and `Stalled=True`.

Not covered: cache lag above 10 s, where the guard gives up and logs an
error.
