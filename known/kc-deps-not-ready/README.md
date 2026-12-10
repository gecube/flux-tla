# kustomize-controller: DependencyNotReady during a dependency's reconcile (known)

Every reconcile sets `Ready=Unknown` and patches it at its start
([kustomization_controller.go#L347-L349](https://github.com/fluxcd/kustomize-controller/blob/7981b14cca8877bbd0693880a2225bbc1c3da9a5/internal/controller/kustomization_controller.go#L347-L349)).
A dependent that checks its dependencies at that moment reports
`DependencyNotReady` and waits for `--requeue-dependency` (30 s by default).

`deps_test.go.txt` is an envtest harness on v1.10.3 with the real manager,
cache and `KustomizationReconciler`. No status is set by hand.
Kustomization B applies 400 ConfigMaps, and A depends on B. B is reconciled
on an unchanged revision, and A is reconciled as soon as B reports
`Ready=Unknown`. Results (`run-v1.10.3.log`):

- A reported `Ready=False`/`DependencyNotReady` in 10 of 10 runs, for
  30.04–30.09 s each time.
- B's reconcile window lasted 0.28–0.37 s.
- Control: A reconciled while B was idle never reported it.

The event is `Normal`, reason `DependencyNotReady`
([#L275-L279](https://github.com/fluxcd/kustomize-controller/blob/7981b14cca8877bbd0693880a2225bbc1c3da9a5/internal/controller/kustomization_controller.go#L275-L279)).
Alerts with the default `eventSeverity: info` forward it.

This is known:
[fluxcd/kustomize-controller#492](https://github.com/fluxcd/kustomize-controller/issues/492)
was closed in 2022 as expected behaviour. The workaround there is to filter
these events with `exclusionList` in the Alert.
