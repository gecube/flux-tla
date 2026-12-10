------------------------------ MODULE HelmRelease ------------------------------
(***************************************************************************)
(* helm-controller AtomicRelease against Helm storage, with an optional    *)
(* second writer: a helm CLI run, a paused old leader, another shard.      *)
(*                                                                         *)
(* The model follows this code:                                            *)
(*                                                                         *)
(*   fluxcd/helm-controller d00b783                                        *)
(*     internal/reconcile/state.go  DetermineReleaseState: a pending or    *)
(*       uninstalling last release is Locked before any other check; a    *)
(*       last release that is not the latest snapshot in status.history    *)
(*       is Unmanaged ("release not observed to be made for object")       *)
(*     internal/reconcile/atomic_release.go actionForState:                *)
(*       Locked => Unlock; Unmanaged => ClearHistory and Upgrade, no      *)
(*       retries check; Failed with GetFailureCount <= 0 => Upgrade, no   *)
(*       retries check; Failed, exhausted, !RemediateLastFailure =>        *)
(*       Stalled; Failed otherwise => rollback to History.Previous, or     *)
(*       Stalled MissingRollbackTarget; OutOfSync and exhausted => Stalled *)
(*       status (with the history the observers recorded) is patched      *)
(*       before and after each action                                     *)
(*     internal/reconcile/unlock.go  pending => failed, no age check;      *)
(*       observeUnlock only updates a snapshot already in the history      *)
(*     internal/reconcile/upgrade.go  the failure count is incremented    *)
(*       after RunUpgrade returns; success clears the counters             *)
(*     api/v2 UpgradeRemediation: RetriesExhausted = failures > retries;   *)
(*       RemediateLastFailure defaults to retries > 0                      *)
(*   helm.sh/helm/v4 v4.3.3                                                *)
(*     pkg/action/upgrade.go  last release pending => errPending (the     *)
(*       "pessimistic lock"); success: original := superseded, then        *)
(*       new := deployed; failure: new := failed; recordRelease ignores    *)
(*       update errors                                                     *)
(*     pkg/action/rollback.go success: every deployed := superseded        *)
(*     pkg/storage/driver/secrets.go  Update sends no resourceVersion      *)
(*                                                                         *)
(* Simplifications: one HelmRelease that starts deployed with config      *)
(* "old" and wants "new"; upgrade remediation with the rollback strategy;  *)
(* no install, tests or drift; no time.  A writer that is "frozen" is     *)
(* still running but looks gone to an age check.                          *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Retries,             \* spec.upgrade.remediation.retries
    MaxRev,              \* bound on Helm revisions
    UpgradeOutcomes,     \* what an upgrade to "new" does: subset of {"ok", "fail", "crash"}
                         \* ("crash": the action kills the controller, e.g. OOM)
    MaxCrashes,          \* other controller kills (SIGKILL), at any step
    MaxStops,            \* graceful stops (SIGTERM) while a Helm action runs
    SecondWriter,        \* a second writer runs one helm upgrade to "manual"
    WriterFreezes,       \* the second writer can pause past the unlock age
    \* Fix flags.  All FALSE is the code above.
    FixCountOnUnlock,    \* a successful unlock counts as a failure
    FixUnlockAdopt,      \* unlock also records the unlocked release in the history
    FixCountBeforeRun,   \* persist failures + 1 before an upgrade runs
    FixHistoryBeforeRun, \* persist the pending release in the history before
                         \* apply/wait (patch right after Helm creates it)
    FixPatchOnCancel,    \* the final status patch uses a new context when the
                         \* reconcile context was canceled by a shutdown
    FixUnlockAge,        \* unlock only when the pending release's writer is gone
    FixCAS               \* Helm storage updates carry the resourceVersion read

Revs == 1..MaxRev
MustRemediateLastFailure == Retries > 0
Exhausted(f) == f > Retries
MaxOf(S) == CHOOSE x \in S : \A y \in S : y <= x

VARIABLES
    rel,           \* Helm storage: one record per revision
    hist,          \* status.history (revisions), as stored
    failures,      \* status.upgradeFailures, as stored
    stalled,       \* "none", "RetriesExceeded" or "MissingRollbackTarget"
    c,             \* the controller's reconcile
    w,             \* the second writer
    attempts,      \* upgrades to "new" the controller started
    crashes,       \* controller kills counted by MaxCrashes
    stops,         \* graceful stops counted by MaxStops
    applying,      \* writers in the apply/wait phase of a Helm action
    unlockedLive   \* an unlock hit a release whose writer was still running

vars == <<rel, hist, failures, stalled, c, w, attempts, crashes, stops, applying, unlockedLive>>

Empty == [st |-> "none", by |-> "-", cfg |-> "-", v |-> 0]
CIdle == [pc |-> "idle", kind |-> "-", rev |-> 0, rv |-> 0, orig |-> 0, ov |-> 0,
          mf |-> 0, h |-> {}]

Exists(r) == rel[r].st /= "none"
Latest == MaxOf({r \in Revs : Exists(r)})
DeployedRevs == {r \in Revs : rel[r].st = "deployed"}

\* Helm's currentRelease for an upgrade: the last release if deployed,
\* else the last deployed one, else the last release.
Original(L) == IF rel[L].st = "deployed" \/ DeployedRevs = {} THEN L ELSE MaxOf(DeployedRevs)

\* A storage update.  Without FixCAS it always succeeds; with FixCAS only if
\* the record is still at the version the writer read.
CanWrite(r, v) == ~FixCAS \/ rel[r].v = v
Write(r, st) == [rel EXCEPT ![r].st = st, ![r].v = @ + 1]

WActive == w.pc \in {"apply", "sup", "deploy", "markfail"}

TypeOK ==
    /\ rel \in [Revs -> [st: {"none", "pending", "deployed", "failed", "superseded"},
                         by: {"-", "C", "W"}, cfg: {"-", "old", "new", "manual"}, v: Nat]]
    /\ hist \subseteq Revs
    /\ failures \in Nat
    /\ stalled \in {"none", "RetriesExceeded", "MissingRollbackTarget"}
    /\ c.pc \in {"idle", "unlock", "create", "apply", "sup", "deploy", "markfail", "patch"}

Init ==
    /\ rel = [r \in Revs |-> IF r = 1
                             THEN [st |-> "deployed", by |-> "C", cfg |-> "old", v |-> 1]
                             ELSE Empty]
    /\ hist = {1}
    /\ failures = 0
    /\ stalled = "none"
    /\ c = CIdle
    /\ w = [pc |-> IF SecondWriter THEN "start" ELSE "done",
            rev |-> 0, rv |-> 0, orig |-> 0, ov |-> 0, frozen |-> FALSE]
    /\ attempts = 0 /\ crashes = 0 /\ stops = 0 /\ applying = {} /\ unlockedLive = FALSE

(***************************************************************************)
(* Controller                                                              *)
(***************************************************************************)

Begin(kind, h) == [CIdle EXCEPT !.pc = "create", !.kind = kind, !.mf = failures, !.h = h]

\* History.Previous: the snapshot before the latest one.
Previous(h, L) == {r \in h : r < L}

\* DetermineReleaseState and actionForState.
CDetermine ==
    /\ c.pc = "idle"
    /\ stalled = "none"
    /\ LET L == Latest IN
       CASE rel[L].st = "pending" ->
              /\ ~(FixUnlockAge /\ rel[L].by = "W" /\ WActive /\ ~w.frozen)
              /\ c' = [CIdle EXCEPT !.pc = "unlock", !.rev = L, !.rv = rel[L].v,
                                    !.mf = failures, !.h = hist]
              /\ UNCHANGED stalled
         [] L \notin hist ->                       \* Unmanaged: ClearHistory, upgrade
              /\ c' = Begin("upgrade", {})
              /\ UNCHANGED stalled
         [] rel[L].st = "failed" ->
              IF failures <= 0
              THEN c' = Begin("upgrade", hist) /\ UNCHANGED stalled
              ELSE IF Exhausted(failures) /\ ~MustRemediateLastFailure
              THEN stalled' = "RetriesExceeded" /\ UNCHANGED c
              ELSE IF Previous(hist, L) = {}
              THEN stalled' = "MissingRollbackTarget" /\ UNCHANGED c
              ELSE c' = Begin("rollback", hist) /\ UNCHANGED stalled
         [] rel[L].st = "deployed" /\ rel[L].cfg /= "new" ->
              IF Exhausted(failures)
              THEN stalled' = "RetriesExceeded" /\ UNCHANGED c
              ELSE c' = Begin("upgrade", hist) /\ UNCHANGED stalled
         [] OTHER -> FALSE   \* in sync (or a state the controller cannot handle)
    /\ UNCHANGED <<rel, hist, failures, w, attempts, crashes, stops, applying, unlockedLive>>

\* Unlock: write "failed" over the pending release read in CDetermine.
CUnlock ==
    /\ c.pc = "unlock"
    /\ LET r == c.rev IN
       IF CanWrite(r, c.rv)
       THEN /\ rel' = Write(r, "failed")
            /\ unlockedLive' = (unlockedLive \/ (rel[r].by = "W" /\ WActive))
            /\ c' = [c EXCEPT !.pc = "patch",
                              !.mf = IF FixCountOnUnlock \/ FixUnlockAdopt THEN @ + 1 ELSE @,
                              !.h = IF FixUnlockAdopt THEN @ \cup {r} ELSE @]
       ELSE /\ c' = [c EXCEPT !.pc = "patch"]
            /\ UNCHANGED <<rel, unlockedLive>>
    /\ UNCHANGED <<hist, failures, stalled, w, attempts, crashes, stops, applying>>

\* Helm action, first part: check the lock and create the pending revision.
\* The storage observer records it in the in-memory history.
CCreate ==
    /\ c.pc = "create"
    /\ LET L == Latest
           up == c.kind = "upgrade"
           pre == up /\ FixCountBeforeRun
       IN IF rel[L].st = "pending"
          THEN \* errPending: the action fails before it creates anything
               /\ c' = [c EXCEPT !.pc = "patch", !.mf = IF up THEN @ + 1 ELSE @]
               /\ failures' = IF pre THEN c.mf + 1 ELSE failures
               /\ UNCHANGED <<rel, hist, applying, attempts>>
          ELSE /\ L < MaxRev
               /\ rel' = [rel EXCEPT ![L + 1] = [st |-> "pending", by |-> "C",
                                                 cfg |-> IF up THEN "new" ELSE "old", v |-> 1]]
               /\ c' = [c EXCEPT !.pc = "apply", !.rev = L + 1, !.rv = 1,
                                 !.orig = Original(L), !.ov = rel[Original(L)].v,
                                 !.mf = IF pre THEN @ + 1 ELSE @,
                                 !.h = @ \cup {L + 1}]
               /\ failures' = IF pre THEN c.mf + 1 ELSE failures
               /\ hist' = IF FixHistoryBeforeRun THEN c.h \cup {L + 1} ELSE hist
               /\ applying' = applying \cup {"C"}
               /\ attempts' = IF up THEN attempts + 1 ELSE attempts
    /\ UNCHANGED <<stalled, w, crashes, stops, unlockedLive>>

\* Apply and wait.  A rollback to the old config always works.
CApply ==
    /\ c.pc = "apply"
    /\ \E o \in (IF c.kind = "upgrade" THEN UpgradeOutcomes ELSE {"ok"}) :
         c' = CASE o = "ok"    -> [c EXCEPT !.pc = "sup"]
                [] o = "fail"  -> [c EXCEPT !.pc = "markfail"]
                [] o = "crash" -> CIdle
    /\ applying' = applying \ {"C"}
    /\ UNCHANGED <<rel, hist, failures, stalled, w, attempts, crashes, stops, unlockedLive>>

\* Success: supersede (errors ignored), then mark our revision deployed.
CSupersede ==
    /\ c.pc = "sup"
    /\ rel' = IF c.kind = "upgrade"
              THEN IF c.orig /= c.rev /\ CanWrite(c.orig, c.ov)
                   THEN Write(c.orig, "superseded") ELSE rel
              ELSE [q \in Revs |-> IF rel[q].st = "deployed" /\ q /= c.rev
                                   THEN [rel[q] EXCEPT !.st = "superseded", !.v = @ + 1]
                                   ELSE rel[q]]
    /\ c' = [c EXCEPT !.pc = "deploy"]
    /\ UNCHANGED <<hist, failures, stalled, w, attempts, crashes, stops, applying, unlockedLive>>

CDeploy ==
    /\ c.pc = "deploy"
    /\ IF CanWrite(c.rev, c.rv)
       THEN /\ rel' = Write(c.rev, "deployed")
            /\ c' = [c EXCEPT !.pc = "patch", !.mf = IF c.kind = "upgrade" THEN 0 ELSE @]
       ELSE /\ UNCHANGED rel   \* Update error: the upgrade failed
            /\ c' = [c EXCEPT !.pc = "patch",
                              !.mf = IF c.kind = "upgrade" /\ ~FixCountBeforeRun THEN @ + 1 ELSE @]
    /\ UNCHANGED <<hist, failures, stalled, w, attempts, crashes, stops, applying, unlockedLive>>

CMarkFail ==
    /\ c.pc = "markfail"
    /\ rel' = IF CanWrite(c.rev, c.rv) THEN Write(c.rev, "failed") ELSE rel
    /\ c' = [c EXCEPT !.pc = "patch",
                      !.mf = IF c.kind = "upgrade" /\ ~FixCountBeforeRun THEN @ + 1 ELSE @]
    /\ UNCHANGED <<hist, failures, stalled, w, attempts, crashes, stops, applying, unlockedLive>>

\* The status patch after the action: counters and history.
CPatch ==
    /\ c.pc = "patch"
    /\ failures' = c.mf
    /\ hist' = c.h
    /\ c' = CIdle
    /\ UNCHANGED <<rel, stalled, w, attempts, crashes, stops, applying, unlockedLive>>

\* The controller is killed at some step: what is in memory is lost.
CCrash ==
    /\ crashes < MaxCrashes
    /\ c.pc /= "idle"
    /\ crashes' = crashes + 1
    /\ c' = CIdle
    /\ applying' = applying \ {"C"}
    /\ UNCHANGED <<rel, hist, failures, stalled, w, attempts, stops, unlockedLive>>

\* A graceful shutdown (SIGTERM) while the Helm action runs: Helm writes the
\* release as failed ("context canceled"). The deferred status patch uses
\* the canceled context and fails, unless FixPatchOnCancel.
CStop ==
    /\ stops < MaxStops
    /\ c.pc = "apply"
    /\ stops' = stops + 1
    /\ rel' = IF CanWrite(c.rev, c.rv) THEN Write(c.rev, "failed") ELSE rel
    /\ IF FixPatchOnCancel
       THEN /\ failures' = IF c.kind = "upgrade" /\ ~FixCountBeforeRun THEN c.mf + 1 ELSE c.mf
            /\ hist' = c.h
       ELSE UNCHANGED <<failures, hist>>
    /\ c' = CIdle
    /\ applying' = applying \ {"C"}
    /\ UNCHANGED <<stalled, w, attempts, crashes, unlockedLive>>

(***************************************************************************)
(* Second writer: one helm upgrade --wait to config "manual"               *)
(***************************************************************************)

WCreate ==
    /\ w.pc = "start"
    /\ LET L == Latest IN
       IF rel[L].st = "pending"
       THEN /\ w' = [w EXCEPT !.pc = "done"]      \* errPending: refused
            /\ UNCHANGED <<rel, applying>>
       ELSE /\ L < MaxRev
            /\ rel' = [rel EXCEPT ![L + 1] = [st |-> "pending", by |-> "W", cfg |-> "manual", v |-> 1]]
            /\ w' = [w EXCEPT !.pc = "apply", !.rev = L + 1, !.rv = 1,
                              !.orig = Original(L), !.ov = rel[Original(L)].v]
            /\ applying' = applying \cup {"W"}
    /\ UNCHANGED <<hist, failures, stalled, c, attempts, crashes, stops, unlockedLive>>

\* The writer's process is paused (SIGSTOP, GC, a closed laptop) past the
\* unlock age.  It is still running.
WFreeze ==
    /\ WriterFreezes
    /\ WActive /\ ~w.frozen
    /\ w' = [w EXCEPT !.frozen = TRUE]
    /\ UNCHANGED <<rel, hist, failures, stalled, c, attempts, crashes, stops, applying, unlockedLive>>

\* Apply and wait: it works, fails, or the process dies (pending forever).
WApply ==
    /\ w.pc = "apply"
    /\ \E o \in {"ok", "fail", "die"} :
         w' = [w EXCEPT !.pc = CASE o = "ok" -> "sup" [] o = "fail" -> "markfail" [] o = "die" -> "done",
                        !.frozen = IF o = "die" THEN FALSE ELSE @]
    /\ applying' = applying \ {"W"}
    /\ UNCHANGED <<rel, hist, failures, stalled, c, attempts, crashes, stops, unlockedLive>>

WSupersede ==
    /\ w.pc = "sup"
    /\ rel' = IF w.orig /= w.rev /\ CanWrite(w.orig, w.ov) THEN Write(w.orig, "superseded") ELSE rel
    /\ w' = [w EXCEPT !.pc = "deploy"]
    /\ UNCHANGED <<hist, failures, stalled, c, attempts, crashes, stops, applying, unlockedLive>>

WDeploy ==
    /\ w.pc = "deploy"
    /\ rel' = IF CanWrite(w.rev, w.rv) THEN Write(w.rev, "deployed") ELSE rel
    /\ w' = [w EXCEPT !.pc = "done", !.frozen = FALSE]
    /\ UNCHANGED <<hist, failures, stalled, c, attempts, crashes, stops, applying, unlockedLive>>

WMarkFail ==
    /\ w.pc = "markfail"
    /\ rel' = IF CanWrite(w.rev, w.rv) THEN Write(w.rev, "failed") ELSE rel
    /\ w' = [w EXCEPT !.pc = "done", !.frozen = FALSE]
    /\ UNCHANGED <<hist, failures, stalled, c, attempts, crashes, stops, applying, unlockedLive>>

Next ==
    \/ CDetermine \/ CUnlock \/ CCreate \/ CApply \/ CSupersede \/ CDeploy
    \/ CMarkFail \/ CPatch \/ CCrash \/ CStop
    \/ WCreate \/ WFreeze \/ WApply \/ WSupersede \/ WDeploy \/ WMarkFail

Spec == Init /\ [][Next]_vars

(***************************************************************************)
(* Properties                                                              *)
(***************************************************************************)

\* Upgrade attempts stay within the retries, plus one for each unrelated
\* hard kill (SIGKILL).  An upgrade that kills the controller itself counts,
\* and so does an upgrade stopped by a graceful shutdown.
AttemptsBounded == attempts <= Retries + 1 + crashes

\* With retries > 0 and the rollback strategy, a failed upgrade is rolled
\* back: rev 1 is always a valid target, so the controller should never lose it.
NoMissingRollbackTarget == stalled /= "MissingRollbackTarget"

\* Helm's lock: at most one action applies resources at a time.
NoConcurrentOps == Cardinality(applying) <= 1

\* Helm storage: at most one deployed revision.
AtMostOneDeployed == Cardinality(DeployedRevs) <= 1

\* Unlock never overwrites a release whose writer is still running.
NoUnlockOfLiveOp == ~unlockedLive

\* A passing config must not reach the revision bound, or the search was cut.
BoundNotHit == Latest < MaxRev

\* Sanity checks (TLC must report them as violated).
NotStalled == stalled = "none"
NotDeployedNew == ~\E r \in Revs : rel[r].st = "deployed" /\ rel[r].cfg = "new"
WriterNotDone == ~(SecondWriter /\ w.pc = "done" /\ \E r \in Revs : rel[r].by = "W")

=============================================================================
