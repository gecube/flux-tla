---------------------------- MODULE KustomizeDeps ----------------------------
(***************************************************************************)
(* dependsOn in kustomize-controller 9ed68b7                               *)
(* (internal/controller/kustomization_controller.go):                      *)
(*                                                                         *)
(*   271-292   dependencies not ready: Ready=False (DependencyNotReady),   *)
(*             requeue after DependencyRequeueInterval, apply nothing      *)
(*   596-669   checkDependencies: read each dependency with the APIReader; *)
(*             it must have observedGeneration = generation, Ready=True    *)
(*             and, if it uses the same source, lastAppliedRevision equal  *)
(*             to the revision this Kustomization is about to apply        *)
(*   348-351   reconcile starts with Ready=Unknown (Progressing)           *)
(*   718-740   the source revision is read through the cache (unless      *)
(*             DirectSourceFetch)                                          *)
(*                                                                         *)
(* All Kustomizations use one source.  A reconcile ends with Ready=True    *)
(* and lastAppliedRevision = revision, or fails (Ready=False) a bounded    *)
(* number of times.  Suspended Kustomizations do not reconcile.            *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Ks,
    Topology,      \* "chain": A -> B -> C; "cycle": A -> B -> A; "fanin": A,B -> C
    MaxCommits,
    MaxFailures,
    MaxPeriodic,   \* reconciles of a Kustomization that has nothing to do
                   \* (interval runs); 0 = no bound, so dependencies may
                   \* reconcile back to back forever
    Suspended      \* Kustomizations with spec.suspend: true

Deps(k) ==
    CASE Topology = "chain" -> (IF k = "A" THEN {"B"} ELSE IF k = "B" THEN {"C"} ELSE {})
      [] Topology = "cycle" -> (IF k = "A" THEN {"B"} ELSE IF k = "B" THEN {"A"} ELSE {})
      [] Topology = "fanin" -> (IF k = "C" THEN {"A", "B"} ELSE {})

VARIABLES
    rev,        \* revision of the source artifact
    srcCache,   \* revision as the controller's cache shows it
    pc, seen,   \* "idle" or "apply"; revision read at the start
    ready,      \* Ready condition: "True", "False", "Unknown"
    applied,    \* lastAppliedRevision
    commits, failures, periodic

vars == <<rev, srcCache, pc, seen, ready, applied, commits, failures, periodic>>

Init ==
    /\ rev = 0 /\ srcCache = 0
    /\ pc = [k \in Ks |-> "idle"] /\ seen = [k \in Ks |-> 0]
    /\ ready = [k \in Ks |-> "True"] /\ applied = [k \in Ks |-> 0]
    /\ commits = 0 /\ failures = 0 /\ periodic = 0

Commit ==
    /\ commits < MaxCommits
    /\ rev' = rev + 1 /\ commits' = commits + 1
    /\ UNCHANGED <<srcCache, pc, seen, ready, applied, failures, periodic>>

CacheSync ==
    /\ srcCache /= rev
    /\ srcCache' = rev
    /\ UNCHANGED <<rev, pc, seen, ready, applied, commits, failures, periodic>>

DepReady(d, r) == ready[d] = "True" /\ applied[d] = r

\* A reconcile starts (source event, requeue or interval): it reads the
\* source revision from the cache and checks the dependencies right away
\* (getSource, then checkDependencies), modelled as one step.
\* An interval run of a Kustomization that already applied the latest
\* revision it can see.
Periodic(k) == applied[k] = srcCache /\ ready[k] = "True"
CountRun(k) ==
    IF MaxPeriodic = 0 THEN UNCHANGED periodic
    ELSE /\ ~Periodic(k) \/ periodic < MaxPeriodic
         /\ periodic' = IF Periodic(k) THEN periodic + 1 ELSE periodic

StartOK(k) ==
    /\ pc[k] = "idle" /\ k \notin Suspended
    /\ CountRun(k)
    /\ \A d \in Deps(k) : DepReady(d, srcCache)
    /\ pc' = [pc EXCEPT ![k] = "apply"]
    /\ seen' = [seen EXCEPT ![k] = srcCache]
    /\ ready' = [ready EXCEPT ![k] = "Unknown"]
    /\ UNCHANGED <<rev, srcCache, applied, commits, failures>>

\* Dependencies not ready: Ready=False (DependencyNotReady), requeue.
StartWait(k) ==
    /\ pc[k] = "idle" /\ k \notin Suspended
    /\ CountRun(k)
    /\ ~(\A d \in Deps(k) : DepReady(d, srcCache))
    /\ ready' = [ready EXCEPT ![k] = "False"]
    /\ UNCHANGED <<rev, srcCache, pc, seen, applied, commits, failures>>

Start(k) == StartOK(k) \/ StartWait(k)

Apply(k) ==
    /\ pc[k] = "apply"
    /\ \/ /\ applied' = [applied EXCEPT ![k] = seen[k]]
          /\ ready' = [ready EXCEPT ![k] = "True"]
          /\ UNCHANGED failures
       \/ /\ failures < MaxFailures
          /\ failures' = failures + 1
          /\ ready' = [ready EXCEPT ![k] = "False"]
          /\ UNCHANGED applied
    /\ pc' = [pc EXCEPT ![k] = "idle"]
    /\ UNCHANGED <<rev, srcCache, seen, commits, periodic>>

\* Nothing running: time passes until the next event.
Rest == (\A k \in Ks : pc[k] = "idle") /\ UNCHANGED vars

Next == Commit \/ CacheSync \/ Rest \/ \E k \in Ks : Start(k) \/ Apply(k)

\* Every Kustomization keeps getting turns (requeues, intervals) and the
\* cache keeps catching up.  Commits and failures are not forced.
Fairness == WF_vars(CacheSync) /\ \A k \in Ks : WF_vars(Start(k) \/ Apply(k))

\* In addition: if the dependencies are ready infinitely often while k is
\* idle, k eventually starts at such a moment.  Realistic when a dependency
\* stays Ready=True between its reconciles for longer than
\* DependencyRequeueInterval (30s by default).
StrongFairness == Fairness /\ \A k \in Ks : SF_vars(StartOK(k))

Spec == Init /\ [][Next]_vars
FairSpec == Spec /\ Fairness
StrongFairSpec == Spec /\ StrongFairness

\* After the last commit, every Kustomization that is not suspended applies
\* the latest revision.  (Not "stays Ready": every reconcile, periodic ones
\* included, sets Ready=Unknown while it runs, line 352.)
Converges ==
    <>[](\A k \in Ks \ Suspended : applied[k] = rev)

\* Once everything has applied the latest revision, no Kustomization reports
\* Ready=False.  Expected to fail: a periodic reconcile of a dependency sets
\* its Ready=Unknown, and a dependent that checks it at that moment marks
\* itself Ready=False (DependencyNotReady) and waits for the requeue
\* interval, although nothing changed.
NoSpuriousNotReady ==
    [](\A k \in Ks : applied[k] = rev) => [](\A k \in Ks : ready[k] /= "False")

\* As an invariant, for a short counterexample: all applied the latest
\* revision, nobody is waiting for a commit, yet a Kustomization is Ready=False.
NotSpuriousNotReady ==
    ~(/\ commits = MaxCommits /\ failures = 0
      /\ \A k \in Ks : applied[k] = rev
      /\ \E k \in Ks : ready[k] = "False")

=============================================================================
