#!/bin/sh
# Every bug config must still find its bug; every fix config must pass.
set -u
cd "$(dirname "$0")"
fail=0
check() {
  out=$(./run.sh "$1" 2>&1)
  if printf '%s\n' "$out" | grep -q "$2"; then
    printf 'ok    %-26s %s\n' "$1" "$(printf '%s\n' "$out" | grep -Eo '[0-9,]+ distinct states found' | tail -1)"
  else
    printf 'FAIL  %-26s expected: %s\n' "$1" "$2"
    printf '%s\n' "$out" | grep -E "Error|violated|No error|distinct" | head -5
    fail=1
  fi
}
V() { echo "Invariant $1 is violated"; }
OK="No error has been found"
# B: a kill during an upgrade
check CrashLoopDefault          "$(V AttemptsBounded)"
check CrashLoop                 "$(V AttemptsBounded)"
check CrashThenFail             "$(V NoMissingRollbackTarget)"
check RandomCrashRollback       "$(V NoMissingRollbackTarget)"
check FailCounted               "$OK"
check RandomCrashAttempts       "$OK"
check CountOnUnlock             "$(V AttemptsBounded)"
check CountBeforeRun            "$(V AttemptsBounded)"
check UnlockAdopt               "$OK"
check UnlockAdoptDefault        "$OK"
check UnlockAdoptRandomCrash    "$(V NoMissingRollbackTarget)"
check WriteAhead                "$OK"
check WriteAheadDefault         "$OK"
# B: a graceful stop (SIGTERM) during an upgrade, and the fix as implemented
check GracefulStopAttempts      "$(V AttemptsBounded)"
check GracefulStopRollback      "$(V NoMissingRollbackTarget)"
check GracefulStopUnlockAdopt   "$(V NoMissingRollbackTarget)"
check FixedAdoptPatch           "$OK"
check FixedAdoptPatchDefault    "$OK"
check FixedAdoptPatchHardKill   "$(V NoMissingRollbackTarget)"
check ReachFixedStalled         "$(V NotStalled)"
# A: Unlock breaks Helm's lock when a second writer is running
check TwoWritersUnlock          "$(V NoUnlockOfLiveOp)"
check TwoWritersConcurrent      "$(V NoConcurrentOps)"
check TwoWritersDeployed        "$(V AtMostOneDeployed)"
check UnlockAge                 "$OK"
check UnlockAgeFrozenDeployed   "$(V AtMostOneDeployed)"
check UnlockAgeFrozenCAS        "$OK"
check UnlockAgeFrozenConcurrent "$(V NoConcurrentOps)"
check CASOnlyDeployed           "$OK"
check CASOnlyConcurrent         "$(V NoConcurrentOps)"
# sanity
check ReachStalled              "$(V NotStalled)"
check ReachWriterDone           "$(V WriterNotDone)"
check ReachDeployedNew          "$(V NotDeployedNew)"
exit $fail
