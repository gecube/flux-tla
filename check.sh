#!/bin/sh
# Every bug config must still find its bug; every fix config must pass;
# every Reach* sanity config must fail.  A model change that hides a bug, or
# makes a passing config vacuous, fails this check.
# SLOW=1 also runs AllFixedStale (~10 min, 26M states).
set -u
cd "$(dirname "$0")"
fail=0
check() {
  out=$(./run.sh "$1" 2>&1)
  if printf '%s\n' "$out" | grep -q "$2"; then
    printf 'ok    %-24s %s\n' "$1" "$(printf '%s\n' "$out" | grep -Eo '[0-9,]+ distinct states found' | tail -1)"
  else
    printf 'FAIL  %-24s expected: %s\n' "$1" "$2"
    printf '%s\n' "$out" | tail -30
    fail=1
  fi
}
V() { check "$1" "Invariant $2 is violated"; }
OK() { check "$1" "No error has been found"; }

# --- KustomizePrune: apply, inventory, prune -------------------------------
V  PartialApply            NoOrphan          # kustomize-controller#1803
V  CrashAfterApply         NoOrphan
OK MergeOnce
V  MergeOnceCrash          NoOrphan
V  MergeOncePatchFail      NoOrphan
V  StagePatchCrash         NoOrphan
OK WriteAhead
OK WriteAheadBig
V  ForeignPrune            NoForeignPrune    # ssa.Delete: GET -> DELETE window
OK Precondition
OK AllFixed
V  ReachWriteAhead         NotReachedFullBudget
V  ReachAllFixed           NotReachedFullBudget
V  ReachConflict           NotReachedConflict

# --- finalizer (deletionPolicy) --------------------------------------------
V  FinPartialApply         NoLeftoverAfterDelete
V  FinCrash                NoLeftoverAfterDelete
V  FinStale                NoLeftoverAfterDelete
OK FinWriteAhead
OK FinStaleFreshRead
OK FinPrecondition
V  ReachFinWriteAhead      NotReachedFinalized
V  ReachFinStaleFreshRead  NotReachedFinalized

# --- inventory read from a lagging informer cache --------------------------
V  StaleRead               NoOrphan
V  StaleWriteAhead         NoOrphan
OK StaleFreshRead
OK StaleLock
V  ReachStaleFreshRead     NotReachedFullBudget
V  ReachStaleLock          NotReachedLockConflict
V  ReachStaleLockRead      NotReachedStaleRead
V  ReachAllFixedStale      NotReachedFinalized
if [ "${SLOW:-}" = 1 ]; then OK AllFixedStale; fi

# --- prune: disabled ---------------------------------------------------------
V  AnnotateRace            NoExcludedPrune
OK AnnotatePrecondition
V  ReachAnnotatePrecondition NotReachedConflict

# --- moving an object between Kustomizations (Flux FAQ) --------------------
V  MoveDirect              NoDowntime
OK MoveAnnot
V  MoveAnnotNoVerify       NoDowntime
OK MovePruneFalse
V  MovePruneFalseNoVerify  NoDowntime
V  ReachMoveAnnot          NotReachedMoveDone
V  ReachMovePruneFalse     NotReachedMoveDone

# --- KustomizeDeps: dependsOn ----------------------------------------------
export MODULE=KustomizeDeps
OK DepsChain
OK DepsFanIn
check DepsFanInBackToBack  "Temporal properties were violated"
check DepsCycle            "Temporal properties were violated"
check DepsSuspended        "Temporal properties were violated"
V  DepsSpuriousNotReady    NotSpuriousNotReady
exit $fail
