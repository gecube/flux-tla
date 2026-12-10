--------------------------- MODULE KustomizePrune ---------------------------
(***************************************************************************)
(* kustomize-controller: staged server-side apply, status.inventory,       *)
(* garbage collection (prune), the finalizer, and the exclusions that      *)
(* stop a delete.                                                          *)
(*                                                                         *)
(* The model follows this code (line numbers at these commits):            *)
(*                                                                         *)
(*   fluxcd/kustomize-controller 9ed68b7                                   *)
(*   internal/controller/kustomization_controller.go                       *)
(*     146       Reconcile: r.Get reads the Kustomization from the         *)
(*               informer cache (main.go:219-228, not in DisableFor)       *)
(*     193-196   deletionTimestamp set: finalize()                         *)
(*     356-358   oldInventory := status.inventory                          *)
(*     501-505   status patch (Reconciling) before apply                   *)
(*     509-515   apply error: return, status.inventory is not changed      *)
(*     518-527   status.inventory := change set of the apply               *)
(*     530-546   stale := Diff(old, new); prune; re-track survivors        *)
(*     1059-1080 apply: ApplyAllStaged; on error return a nil change set   *)
(*     1161      checkHealth patches status before it waits               *)
(*     1201-1210 prune: nothing is deleted when spec.prune is false        *)
(*     1291-1377 finalize: deleteObjects(status.inventory), then remove    *)
(*               the finalizer                                             *)
(*     1515-1536 deleteObjects: owner labels as Inclusions; prune:         *)
(*               disabled, reconcile: disabled, ssa: ignore as Exclusions  *)
(*     Reconcile: the deferred finalizeStatus patches status at the end    *)
(*                                                                         *)
(*   fluxcd/pkg 3a999db                                                    *)
(*     ssa/manager_apply.go  ApplyAllStaged: for each stage, dry-run all   *)
(*                           objects, then apply them one by one           *)
(*     ssa/manager_delete.go Delete: GET, check labels and exclusions,     *)
(*                           DELETE without preconditions                  *)
(*     runtime/patch/patch.go:259  status patch: JSON merge patch from    *)
(*                           the object as read, no optimistic lock        *)
(*                                                                         *)
(* The workqueue runs one reconcile per Kustomization at a time, so the    *)
(* concurrency is between Kustomizations.  Commits, controller crashes,    *)
(* failed status patches, deletions, annotations and cache updates can    *)
(* happen at any step.                                                     *)
(*                                                                         *)
(* Simplifications: two stages (CRD/ClusterRole/Namespace, the rest); no   *)
(* time, so every interleaving is possible; one owner label set per        *)
(* object; apply of an unchanged object we own is a no-op (SSA skips it);  *)
(* a status patch that does not change the inventory does not bump the     *)
(* resourceVersion (fewer lock conflicts than reality, which is the safe   *)
(* side for safety properties).                                            *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS
    Ks,              \* Kustomizations
    Objs,            \* objects
    DefStage,        \* objects of the first stage: CRDs, ClusterRoles, Namespaces
    Rejected,        \* objects the apiserver rejects on CREATE/UPDATE
    MaxCommits,      \* commits to the source (Procedure = "free")
    MaxCrashes,      \* kills of the controller process (OOM, eviction, spot)
    MaxPatchFails,   \* failed status patches
    MaxDeletes,      \* Kustomizations the user deletes (Procedure = "free")
    MaxAnnotates,    \* `kubectl annotate ... prune=disabled` on a live object
    StaleCache,      \* the informer cache may lag behind the apiserver
    Procedure,       \* "free": any commits; otherwise a scripted move of
                     \* object "x" from Kustomization "A" to "B" (see Script)
    \* Fix flags.  All FALSE is the code at the commits above.
    FixMergeOnce,    \* on apply error, put the partial change set into the
                     \* inventory with the final status patch
    FixStagePatch,   \* patch the inventory after each stage
    FixWriteAhead,   \* before apply, patch inventory := inventory \cup desired
    FixPrecondition, \* DELETE with the resourceVersion that the GET returned
    FixFreshRead,    \* read the Kustomization with the APIReader
    FixOptimisticLock \* status patches carry the resourceVersion that was read

None  == "none"
NoObj == "noobj"
NStages == 2
Stage(i) == IF i = 1 THEN DefStage ELSE Objs \ DefStage
Scripted == Procedure /= "free"

\* A source revision: the objects of each Kustomization.  Two Kustomizations
\* never want the same object in one revision.
Sources == { s \in [Ks -> SUBSET Objs] :
               \A a, b \in Ks : a /= b => s[a] \cap s[b] = {} }

(***************************************************************************)
(* Scripted moves of "x" from "A" to "B", from the Flux FAQ                *)
(* ("How can I safely move resources from one dir to another?").          *)
(* A revision gives the objects of A and B, the manifests that carry      *)
(* prune: disabled, spec.prune of A, and the check the user makes before  *)
(* pushing it.                                                             *)
(***************************************************************************)
X == {"x"}
Rev(a, b, pd, pa, guard) ==
    [src |-> [k \in Ks |-> IF k = "A" THEN a ELSE b], pd |-> pd,
     prune |-> [k \in Ks |-> IF k = "A" THEN pa ELSE TRUE], guard |-> guard]

Script ==
  CASE Procedure = "direct" ->           \* move without any precaution
         << Rev(X, {}, {}, TRUE, "none"),
            Rev({}, X, {}, TRUE, "none") >>
    [] Procedure = "annot" ->            \* FAQ option 2
         << Rev(X, {}, {}, TRUE, "none"),
            Rev(X, {}, X, TRUE, "none"),          \* 1-2 add the annotation
            Rev({}, X, X, TRUE, "annotated"),     \* 3 verified; 4 move
            Rev({}, X, {}, TRUE, "released") >>   \* 5 verified; 6 annotation off
    [] Procedure = "annotNoVerify" ->    \* same, without the checks
         << Rev(X, {}, {}, TRUE, "none"),
            Rev(X, {}, X, TRUE, "none"),
            Rev({}, X, X, TRUE, "none"),
            Rev({}, X, {}, TRUE, "none") >>
    [] Procedure = "pruneFalse" ->       \* FAQ option 1
         << Rev(X, {}, {}, TRUE, "none"),
            Rev(X, {}, {}, FALSE, "none"),        \* 1 prune: false on A
            Rev({}, X, {}, FALSE, "specApplied"), \* 2 verified; 3 move
            Rev({}, X, {}, TRUE, "released") >>   \* 4-5 verified; 6 prune: true
    [] Procedure = "pruneFalseNoVerify" ->
         << Rev(X, {}, {}, TRUE, "none"),
            Rev(X, {}, {}, FALSE, "none"),
            Rev({}, X, {}, FALSE, "none"),
            Rev({}, X, {}, TRUE, "none") >>
    [] OTHER -> << >>

VARIABLES
    cluster, rvc,                \* objects in the apiserver; resourceVersions
    inv, ver,                    \* status.inventory and resourceVersion of each Kustomization
    cache,                       \* what the informer cache shows of each Kustomization
    deleting, gone,              \* deletionTimestamp set; object removed
    specPrune,                   \* spec.prune in the cluster
    source, srcPD, wantPrune,    \* current revision: objects, prune: disabled, spec.prune
    l,                           \* local state of the running reconcile
    synced,                      \* the last reconcile applied the current revision, no errors
    commits, crashes, pfails, deletes, annotates,
    foreignDelete,               \* a delete hit an object labelled for another owner
    excludedDelete,              \* a delete hit an object marked prune: disabled
    downtime,                    \* a delete hit an object that a source still wants
    staleRead, lockConflict, finDeleted   \* history, for the sanity checks

objVars  == <<cluster, rvc>>
srcVars  == <<source, srcPD, wantPrune>>
flagVars == <<foreignDelete, excludedDelete, downtime>>
histVars == <<staleRead, lockConflict, finDeleted>>
vars == <<cluster, rvc, inv, ver, cache, deleting, gone, specPrune, source,
          srcPD, wantPrune, l, synced, commits, crashes, pfails, deletes,
          annotates, foreignDelete, excludedDelete, downtime, staleRead,
          lockConflict, finDeleted>>

Idle == [pc |-> "idle", fin |-> FALSE, want |-> {}, wpd |-> {}, prune |-> TRUE,
         old |-> {}, base |-> {}, basever |-> 0, stage |-> 1, todo |-> {},
         applied |-> {}, stale |-> {}, cur |-> NoObj, seen |-> 0,
         surv |-> {}, ok |-> FALSE]

\* gpd: prune: disabled set by Flux from the manifest; kpd: set by kubectl
Absent == [ex |-> FALSE, owner |-> None, rv |-> 0, gpd |-> FALSE, kpd |-> FALSE]
Excluded(o) == cluster[o].gpd \/ cluster[o].kpd

Live(k) == [inv |-> inv[k], ver |-> ver[k], del |-> deleting[k]]
View(k) == IF StaleCache /\ ~FixFreshRead THEN cache[k] ELSE Live(k)

TypeOK ==
    /\ cluster \in [Objs -> [ex: BOOLEAN, owner: Ks \cup {None}, rv: Nat,
                             gpd: BOOLEAN, kpd: BOOLEAN]]
    /\ inv \in [Ks -> SUBSET Objs]
    /\ \A k \in Ks : l[k].pc \in {"idle", "progress", "wal", "dry", "apply",
                                  "stagepatch", "prune_get", "prune_del",
                                  "patch", "fin_done"}

Init ==
    /\ cluster = [o \in Objs |-> Absent]
    /\ rvc = 0
    /\ inv = [k \in Ks |-> {}]
    /\ ver = [k \in Ks |-> 0]
    /\ cache = [k \in Ks |-> [inv |-> {}, ver |-> 0, del |-> FALSE]]
    /\ deleting = [k \in Ks |-> FALSE]
    /\ gone = [k \in Ks |-> FALSE]
    /\ specPrune = [k \in Ks |-> TRUE]
    /\ source = [k \in Ks |-> {}]
    /\ srcPD = {}
    /\ wantPrune = [k \in Ks |-> TRUE]
    /\ l = [k \in Ks |-> Idle]
    /\ synced = [k \in Ks |-> TRUE]
    /\ commits = 0 /\ crashes = 0 /\ pfails = 0 /\ deletes = 0 /\ annotates = 0
    /\ foreignDelete = FALSE /\ excludedDelete = FALSE /\ downtime = FALSE
    /\ staleRead = FALSE /\ lockConflict = FALSE /\ finDeleted = FALSE

(***************************************************************************)
(* Environment                                                             *)
(***************************************************************************)

\* The user pushes any new revision.
FreeCommit ==
    /\ ~Scripted
    /\ commits < MaxCommits
    /\ \E s \in Sources :
         /\ s /= source
         /\ source' = s
         /\ synced' = [k \in Ks |-> synced[k] /\ s[k] = source[k]]
    /\ commits' = commits + 1
    /\ UNCHANGED <<objVars, inv, ver, cache, deleting, gone, specPrune, srcPD,
                   wantPrune, l, crashes, pfails, deletes, annotates, flagVars,
                   histVars>>

\* The checks the FAQ asks for before the next push.
Guard(g) ==
    CASE g = "none" -> TRUE
      [] g = "annotated" -> cluster["x"].ex /\ cluster["x"].gpd
      [] g = "specApplied" -> specPrune = wantPrune
      \* `flux reconcile ks app1` waits for a reconcile that started after
      \* the request; `flux tree` reads the inventory from the apiserver.
      [] g = "released" -> /\ l["A"].pc = "idle" /\ synced["A"]
                           /\ "x" \notin inv["A"] /\ "x" \in inv["B"]
                           /\ cluster["x"].ex /\ cluster["x"].owner = "B"

\* The user pushes the next revision of the script.
ScriptCommit ==
    /\ Scripted
    /\ commits < Len(Script)
    /\ LET r == Script[commits + 1] IN
         /\ Guard(r.guard)
         /\ source' = r.src
         /\ srcPD' = r.pd
         /\ wantPrune' = r.prune
         /\ synced' = [k \in Ks |-> /\ synced[k]
                                    /\ r.src[k] = source[k]
                                    /\ r.pd \cap r.src[k] = srcPD \cap source[k]]
    /\ commits' = commits + 1
    /\ UNCHANGED <<objVars, inv, ver, cache, deleting, gone, specPrune, l,
                   crashes, pfails, deletes, annotates, flagVars, histVars>>

\* flux-system applies a new spec.prune to the Kustomization object.
ApplySpec(k) ==
    /\ specPrune[k] /= wantPrune[k]
    /\ specPrune' = [specPrune EXCEPT ![k] = wantPrune[k]]
    /\ ver' = [ver EXCEPT ![k] = @ + 1]
    /\ UNCHANGED <<objVars, inv, cache, deleting, gone, srcVars, l, synced,
                   commits, crashes, pfails, deletes, annotates, flagVars,
                   histVars>>

\* The informer cache catches up with the apiserver.
CacheSync(k) ==
    /\ StaleCache
    /\ cache[k] /= Live(k)
    /\ cache' = [cache EXCEPT ![k] = Live(k)]
    /\ UNCHANGED <<objVars, inv, ver, deleting, gone, specPrune, srcVars, l,
                   synced, commits, crashes, pfails, deletes, annotates,
                   flagVars, histVars>>

\* The user (or a parent Kustomization) deletes Kustomization k.
DeleteK(k) ==
    /\ ~Scripted
    /\ deletes < MaxDeletes
    /\ ~deleting[k]
    /\ deleting' = [deleting EXCEPT ![k] = TRUE]
    /\ ver' = [ver EXCEPT ![k] = @ + 1]
    /\ deletes' = deletes + 1
    /\ UNCHANGED <<objVars, inv, cache, gone, specPrune, srcVars, l, synced,
                   commits, crashes, pfails, annotates, flagVars, histVars>>

\* Someone runs `kubectl annotate <obj> kustomize.toolkit.fluxcd.io/prune=disabled`.
Annotate ==
    /\ annotates < MaxAnnotates
    /\ \E o \in Objs :
         /\ cluster[o].ex /\ ~Excluded(o)
         /\ cluster' = [cluster EXCEPT ![o].kpd = TRUE, ![o].rv = rvc + 1]
    /\ rvc' = rvc + 1
    /\ annotates' = annotates + 1
    /\ UNCHANGED <<inv, ver, cache, deleting, gone, specPrune, srcVars, l,
                   synced, commits, crashes, pfails, deletes, flagVars,
                   histVars>>

\* The controller process dies.  All running reconciles stop; nothing more
\* is written to status (the deferred patch does not run).
Crash ==
    /\ crashes < MaxCrashes
    /\ \E k \in Ks : l[k].pc /= "idle"
    /\ crashes' = crashes + 1
    /\ l' = [k \in Ks |-> Idle]
    /\ synced' = [k \in Ks |-> synced[k] /\ l[k].pc = "idle"]
    /\ UNCHANGED <<objVars, inv, ver, cache, deleting, gone, specPrune, srcVars,
                   commits, pfails, deletes, annotates, flagVars, histVars>>

(***************************************************************************)
(* Status patches                                                          *)
(***************************************************************************)

\* With the lock, a patch fails if the object changed since it was read.
PatchOK(k) == ~FixOptimisticLock \/ l[k].basever = ver[k]

\* A JSON merge patch carries status.inventory only if it differs from the
\* object the reconcile started from (l.base); the list then replaces
\* whatever the apiserver has.
Written(k, new) == IF FixOptimisticLock \/ new /= l[k].base THEN new ELSE inv[k]

\* Patch the inventory to `new`, then continue at `next`.  A failed patch or
\* a lock conflict ends the reconcile with an error.
PatchThen(k, new, next) ==
    LET w == Written(k, new) IN
    \/ /\ PatchOK(k)
       /\ inv' = [inv EXCEPT ![k] = w]
       /\ ver' = IF w /= inv[k] THEN [ver EXCEPT ![k] = @ + 1] ELSE ver
       /\ l' = [l EXCEPT ![k].pc = next, ![k].base = new,
                         ![k].basever = IF w /= inv[k] THEN ver[k] + 1 ELSE ver[k]]
       /\ UNCHANGED <<pfails, synced, lockConflict>>
    \/ /\ PatchOK(k) /\ pfails < MaxPatchFails
       /\ pfails' = pfails + 1
       /\ l' = [l EXCEPT ![k] = Idle]
       /\ synced' = [synced EXCEPT ![k] = FALSE]
       /\ UNCHANGED <<inv, ver, lockConflict>>
    \/ /\ ~PatchOK(k)
       /\ lockConflict' = TRUE
       /\ l' = [l EXCEPT ![k] = Idle]
       /\ synced' = [synced EXCEPT ![k] = FALSE]
       /\ UNCHANGED <<inv, ver, pfails>>

(***************************************************************************)
(* Reconcile of Kustomization k                                            *)
(***************************************************************************)

\* Read the Kustomization (from the cache), the source artifact and the
\* spec.  A deleted Kustomization goes to finalize().
Start(k) ==
    /\ l[k].pc = "idle"
    /\ ~gone[k]
    /\ LET v == View(k)
           first == IF FixOptimisticLock THEN "progress"
                    ELSE IF FixWriteAhead THEN "wal" ELSE "dry"
       IN /\ l' = [l EXCEPT ![k] =
                    [Idle EXCEPT
                       !.pc = IF ~v.del THEN first
                              ELSE IF v.inv = {} \/ ~specPrune[k] THEN "fin_done"
                              ELSE "prune_get",
                       !.fin = v.del,
                       !.want = source[k],
                       !.wpd = srcPD \cap source[k],
                       !.prune = specPrune[k],
                       !.old = v.inv,
                       !.base = v.inv,
                       !.basever = v.ver,
                       !.stale = IF v.del THEN v.inv ELSE {}]]
          /\ staleRead' = (staleRead \/ v /= Live(k))
    /\ UNCHANGED <<objVars, inv, ver, cache, deleting, gone, specPrune, srcVars,
                   synced, commits, crashes, pfails, deletes, annotates,
                   flagVars, lockConflict, finDeleted>>

\* The Reconciling status patch before apply.  It changes no inventory; it
\* matters only with the optimistic lock.
Progress(k) ==
    /\ l[k].pc = "progress"
    /\ PatchThen(k, l[k].base, IF FixWriteAhead THEN "wal" ELSE "dry")
    /\ UNCHANGED <<objVars, cache, deleting, gone, specPrune, srcVars, commits,
                   crashes, deletes, annotates, flagVars, staleRead, finDeleted>>

\* FixWriteAhead: record the objects we may create before creating them.
WriteAhead(k) ==
    /\ l[k].pc = "wal"
    /\ IF l[k].want \subseteq l[k].base
       THEN /\ l' = [l EXCEPT ![k].pc = "dry"]
            /\ UNCHANGED <<inv, ver, pfails, synced, lockConflict>>
       ELSE PatchThen(k, l[k].base \cup l[k].want, "dry")
    /\ UNCHANGED <<objVars, cache, deleting, gone, specPrune, srcVars, commits,
                   crashes, deletes, annotates, flagVars, staleRead, finDeleted>>

\* ApplyAll: dry-run every object of the stage.  Any rejection fails the
\* stage before it applies anything.
DryRun(k) ==
    /\ l[k].pc = "dry"
    /\ LET S == Stage(l[k].stage) \cap l[k].want IN
       IF S \cap Rejected /= {}
       THEN l' = [l EXCEPT ![k].pc = "patch", ![k].ok = FALSE]
       ELSE l' = [l EXCEPT ![k].pc = "apply", ![k].todo = S]
    /\ UNCHANGED <<objVars, inv, ver, cache, deleting, gone, specPrune, srcVars,
                   synced, commits, crashes, pfails, deletes, annotates,
                   flagVars, histVars>>

\* Server-side apply of one object: owner labels of k, and the prune:
\* disabled annotation if the manifest has it (the field manager is the
\* same for all Kustomizations, so the apply also removes it).  Fields set
\* by kubectl stay.
ApplyObj(k, o) ==
    LET pd == o \in l[k].wpd IN
    IF cluster[o].ex /\ cluster[o].owner = k /\ cluster[o].gpd = pd
    THEN UNCHANGED <<cluster, rvc>>
    ELSE /\ rvc' = rvc + 1
         /\ cluster' = [cluster EXCEPT ![o] = [ex |-> TRUE, owner |-> k,
                                              rv |-> rvc + 1, gpd |-> pd,
                                              kpd |-> cluster[o].kpd]]

\* Next stage, or, after the last stage: status.inventory := want (in memory)
\* and stale := Diff(oldInventory, want); nothing is stale when spec.prune is
\* false.
AfterStage(k) ==
    IF l[k].stage < NStages
    THEN l' = [l EXCEPT ![k].pc = "dry", ![k].stage = @ + 1, ![k].todo = {}]
    ELSE l' = [l EXCEPT ![k].pc = "prune_get", ![k].todo = {},
                        ![k].stale = IF l[k].prune THEN l[k].old \ l[k].want
                                     ELSE {}]

Apply(k) ==
    /\ l[k].pc = "apply"
    /\ IF l[k].todo /= {}
       THEN \E o \in l[k].todo :
              /\ ApplyObj(k, o)
              /\ l' = [l EXCEPT ![k].todo = @ \ {o}, ![k].applied = @ \cup {o}]
       ELSE /\ UNCHANGED <<cluster, rvc>>
            /\ IF FixStagePatch /\ ~(l[k].applied \subseteq l[k].base)
               THEN l' = [l EXCEPT ![k].pc = "stagepatch"]
               ELSE AfterStage(k)
    /\ UNCHANGED <<inv, ver, cache, deleting, gone, specPrune, srcVars, synced,
                   commits, crashes, pfails, deletes, annotates, flagVars,
                   histVars>>

\* FixStagePatch: persist what this reconcile applied so far.
StagePatch(k) ==
    /\ l[k].pc = "stagepatch"
    /\ LET new == l[k].base \cup l[k].applied IN
       \/ /\ PatchOK(k)
          /\ LET w == Written(k, new) IN
             /\ inv' = [inv EXCEPT ![k] = w]
             /\ ver' = IF w /= inv[k] THEN [ver EXCEPT ![k] = @ + 1] ELSE ver
             /\ IF l[k].stage < NStages
                THEN l' = [l EXCEPT ![k].pc = "dry", ![k].stage = @ + 1,
                                    ![k].todo = {}, ![k].base = new,
                                    ![k].basever = IF w /= inv[k] THEN ver[k] + 1 ELSE ver[k]]
                ELSE l' = [l EXCEPT ![k].pc = "prune_get", ![k].todo = {},
                                    ![k].stale = IF l[k].prune THEN l[k].old \ l[k].want ELSE {},
                                    ![k].base = new,
                                    ![k].basever = IF w /= inv[k] THEN ver[k] + 1 ELSE ver[k]]
          /\ UNCHANGED <<pfails, synced, lockConflict>>
       \/ /\ PatchOK(k) /\ pfails < MaxPatchFails
          /\ pfails' = pfails + 1
          /\ l' = [l EXCEPT ![k] = Idle]
          /\ synced' = [synced EXCEPT ![k] = FALSE]
          /\ UNCHANGED <<inv, ver, lockConflict>>
       \/ /\ ~PatchOK(k)
          /\ lockConflict' = TRUE
          /\ l' = [l EXCEPT ![k] = Idle]
          /\ synced' = [synced EXCEPT ![k] = FALSE]
          /\ UNCHANGED <<inv, ver, pfails>>
    /\ UNCHANGED <<objVars, cache, deleting, gone, specPrune, srcVars, commits,
                   crashes, deletes, annotates, flagVars, staleRead, finDeleted>>

\* ssa Delete, first half: GET the object; check the owner labels and the
\* exclusions.  Used by prune and by finalize.
PruneGet(k) ==
    /\ l[k].pc = "prune_get"
    /\ IF l[k].stale = {}
       THEN IF l[k].fin
            THEN IF l[k].surv = {}
                 THEN l' = [l EXCEPT ![k].pc = "fin_done"]
                 ELSE l' = [l EXCEPT ![k] = Idle]   \* error: the finalizer stays, retry
            ELSE l' = [l EXCEPT ![k].pc = "patch", ![k].ok = TRUE]
       ELSE \E o \in l[k].stale :
              IF cluster[o].ex /\ cluster[o].owner = k /\ ~Excluded(o)
              THEN l' = [l EXCEPT ![k].stale = @ \ {o}, ![k].pc = "prune_del",
                                  ![k].cur = o, ![k].seen = cluster[o].rv]
              \* NotFound, another owner, or excluded: skipped
              ELSE l' = [l EXCEPT ![k].stale = @ \ {o}]
    /\ UNCHANGED <<objVars, inv, ver, cache, deleting, gone, specPrune, srcVars,
                   synced, commits, crashes, pfails, deletes, annotates,
                   flagVars, histVars>>

\* ssa Delete, second half: DELETE.  Other writers can run between the GET
\* and this step.
PruneDelete(k) ==
    /\ l[k].pc = "prune_del"
    /\ LET o == l[k].cur IN
       IF FixPrecondition /\ cluster[o].ex /\ cluster[o].rv /= l[k].seen
       THEN \* 409 Conflict: not deleted, so it stays in the inventory
            /\ l' = [l EXCEPT ![k].pc = "prune_get", ![k].cur = NoObj,
                              ![k].seen = 0, ![k].surv = @ \cup {o}]
            /\ UNCHANGED <<cluster, flagVars, finDeleted>>
       ELSE /\ foreignDelete' = (foreignDelete \/
                                 (cluster[o].ex /\ cluster[o].owner /= k))
            /\ excludedDelete' = (excludedDelete \/ (cluster[o].ex /\ Excluded(o)))
            /\ downtime' = (downtime \/
                            (cluster[o].ex /\ \E j \in Ks : o \in source[j]))
            /\ finDeleted' = (finDeleted \/ (l[k].fin /\ cluster[o].ex))
            /\ cluster' = [cluster EXCEPT ![o] = Absent]
            /\ l' = [l EXCEPT ![k].pc = "prune_get", ![k].cur = NoObj,
                              ![k].seen = 0]
    /\ UNCHANGED <<rvc, inv, ver, cache, deleting, gone, specPrune, srcVars,
                   synced, commits, crashes, pfails, deletes, annotates,
                   staleRead, lockConflict>>

\* The status patch that ends the reconcile (checkHealth or finalizeStatus).
Finish(k) ==
    /\ l[k].pc = "patch"
    /\ LET r == l[k]
           new == IF r.ok THEN r.want \cup r.surv
                  ELSE IF FixMergeOnce THEN r.base \cup r.applied
                  ELSE r.base
           w == Written(k, new)
       IN \/ /\ PatchOK(k)
             /\ inv' = [inv EXCEPT ![k] = w]
             /\ ver' = IF w /= inv[k] THEN [ver EXCEPT ![k] = @ + 1] ELSE ver
             /\ synced' = [synced EXCEPT ![k] = /\ r.ok /\ r.surv = {}
                                                /\ r.want = source[k]
                                                /\ r.wpd = srcPD \cap source[k]]
             /\ UNCHANGED <<pfails, lockConflict>>
          \/ /\ PatchOK(k) /\ pfails < MaxPatchFails
             /\ pfails' = pfails + 1
             /\ synced' = [synced EXCEPT ![k] = FALSE]
             /\ UNCHANGED <<inv, ver, lockConflict>>
          \/ /\ ~PatchOK(k)
             /\ lockConflict' = TRUE
             /\ synced' = [synced EXCEPT ![k] = FALSE]
             /\ UNCHANGED <<inv, ver, pfails>>
    /\ l' = [l EXCEPT ![k] = Idle]
    /\ UNCHANGED <<objVars, cache, deleting, gone, specPrune, srcVars, commits,
                   crashes, deletes, annotates, flagVars, staleRead, finDeleted>>

\* finalize(): remove the finalizer; the apiserver then removes the object.
FinDone(k) ==
    /\ l[k].pc = "fin_done"
    /\ \/ /\ PatchOK(k)
          /\ gone' = [gone EXCEPT ![k] = TRUE]
          /\ UNCHANGED <<pfails, lockConflict>>
       \/ /\ PatchOK(k) /\ pfails < MaxPatchFails
          /\ pfails' = pfails + 1
          /\ UNCHANGED <<gone, lockConflict>>
       \/ /\ ~PatchOK(k)
          /\ lockConflict' = TRUE
          /\ UNCHANGED <<gone, pfails>>
    /\ l' = [l EXCEPT ![k] = Idle]
    /\ UNCHANGED <<objVars, inv, ver, cache, deleting, specPrune, srcVars,
                   synced, commits, crashes, deletes, annotates, flagVars,
                   staleRead, finDeleted>>

\* Every Kustomization is gone: stutter, so TLC does not report a deadlock.
AllGone == (\A k \in Ks : gone[k]) /\ UNCHANGED vars

Next ==
    \/ FreeCommit \/ ScriptCommit \/ Crash \/ Annotate \/ AllGone
    \/ \E k \in Ks :
         \/ ApplySpec(k) \/ CacheSync(k) \/ DeleteK(k)
         \/ Start(k) \/ Progress(k) \/ WriteAhead(k) \/ DryRun(k) \/ Apply(k)
         \/ StagePatch(k) \/ PruneGet(k) \/ PruneDelete(k) \/ Finish(k)
         \/ FinDone(k)

Spec == Init /\ [][Next]_vars

(***************************************************************************)
(* Properties                                                              *)
(***************************************************************************)

\* Every Kustomization is gone, or idle, not being deleted, and has applied
\* the current revision.
Quiescent == \A k \in Ks : gone[k] \/ (l[k].pc = "idle" /\ synced[k] /\ ~deleting[k])

\* Then every object Flux created (and that is not marked prune: disabled)
\* has a live owner whose source or status.inventory lists it.  An object
\* in neither is an orphan: no reconcile will ever prune it.  (An object
\* still in the inventory but not in the source is pruned by the next
\* reconcile that reads a fresh inventory.)
NoOrphan ==
    Quiescent =>
      \A o \in Objs :
        (cluster[o].ex /\ ~Excluded(o)) =>
          /\ cluster[o].owner \in Ks
          /\ ~gone[cluster[o].owner]
          /\ o \in source[cluster[o].owner] \cup inv[cluster[o].owner]

\* When a Kustomization with spec.prune is gone, nothing labelled for it is
\* left (except objects marked prune: disabled).
NoLeftoverAfterDelete ==
    \A k \in Ks :
      gone[k] => \A o \in Objs : ~(cluster[o].ex /\ cluster[o].owner = k /\ ~Excluded(o))

\* A delete never hits an object that carries another Kustomization's labels
\* when the DELETE is sent.
NoForeignPrune == ~foreignDelete

\* A delete never hits an object marked prune: disabled when the DELETE is sent.
NoExcludedPrune == ~excludedDelete

\* Moves: Flux never deletes an object that a current source wants.
NoDowntime == ~downtime

\* Moves: after the last step, x is managed by B, has no prune: disabled
\* left from the move, and A no longer lists it.
MoveCompletes ==
    (commits = Len(Script) /\ Quiescent /\ specPrune = wantPrune) =>
      /\ cluster["x"].ex /\ cluster["x"].owner = "B" /\ ~Excluded("x")
      /\ "x" \notin inv["A"]

(***************************************************************************)
(* Sanity checks.  TLC must report these as violated: that shows the       *)
(* passing configs reach the states that make the properties meaningful.   *)
(***************************************************************************)

\* A quiescent state after all commits, crashes and failed patches, with
\* objects in the cluster.
NotReachedFullBudget ==
    ~(/\ Quiescent
      /\ commits = MaxCommits /\ crashes = MaxCrashes /\ pfails = MaxPatchFails
      /\ \E o \in Objs : cluster[o].ex)

\* A DELETE that the precondition stopped.
NotReachedConflict == \A k \in Ks : l[k].surv = {}

\* A Kustomization removed after its finalizer deleted objects, with the
\* whole crash and patch-failure budget used.
NotReachedFinalized ==
    ~(/\ finDeleted /\ \E k \in Ks : gone[k]
      /\ crashes = MaxCrashes /\ pfails = MaxPatchFails)

\* A reconcile that started from a stale cache and finished.
NotReachedStaleRead == ~(staleRead /\ Quiescent /\ commits = MaxCommits)

\* A status patch rejected by the optimistic lock.
NotReachedLockConflict == ~lockConflict

\* The scripted move ran to its end.
NotReachedMoveDone == ~(commits = Len(Script) /\ Quiescent /\ specPrune = wantPrune)

=============================================================================
