# go2lean on Flux functions

The Lean track of the kit article, tried on two pure Flux functions:
kustomize-controller `inventory.Diff` and image-reflector-controller
`policy` `Latest`.

## Versions

- go2lean v0.5.0 (`c9bef62`), pinned in `go.mod` with `go get -tool`
- Lean 4.36.0 (`lean/lean-toolchain`); the Go2Lean library at v0.5.0, no Mathlib
- Go 1.27.5 in the container (`golang:1.27-bookworm`, elan installed in it)
- Sources: kustomize-controller `9ed68b7`, image-reflector-controller
  `8512927`, fluxcd/cli-utils v1.4.0

## Run

Everything runs in docker. Nothing is installed on the host.

```sh
./run.sh go tool go2lean check ./...   # translate, build the proofs, axiom check
./run.sh go tool go2lean needs ./...   # what go2lean cannot translate
```

The first run builds the image (about 1.3 GB) and downloads Lean into the
volume `flux-go2lean-elan` (about 3.3 GB). The image and the volumes were
deleted after the run. Result of the last check (`check-final.txt`):

```
Build completed successfully (71 jobs).
checked 42 theorems, 0 with sorry or other axioms
checked 8 contracts, 0 without a proof
```

No contract is `//lean:trusted`.

## What is proved

All proofs are about copies. go2lean v0.5.0 does not translate the original
code: see `original/README.md` for its messages.

**`policy/alphabetical.go` — `Alphabetical.Latest`.** The control flow is
the same. Two changes:
- the copy sorts `versions` itself, where the original sorts
  `sorted := sort.StringSlice(versions)`, which is the same memory;
- `sort.Reverse(sorted)` is a local `reverseStrings` type with the same
  `Less`.

Proved:
- there is no error if and only if the list is not empty;
- `versions` ends as a permutation of the input. The function sorts the
  caller's slice; that is harmless today, because both callers in
  `imagepolicy_controller.go` do not use `tags` after the call;
- the result is one of the input versions;
- with DESC, the result is ≤ each version; otherwise (ASC, the default), it
  is ≥ each version, in Go's byte order;
- no panic, for each input, given `p != nil`.

go_verify did not prove the two sort branches by itself. They have hand
proofs in `lean/Verify/Proofs/Policy.lean`, which needed a lemma: the
reversed order is a strict weak order.

**`policy/numerical.go` — `Numerical.Latest`.** This is the original code,
unchanged. Proved: no panic, and it terminates, for each input, given
`p != nil`. Nothing more could be proved:
- go2lean does not allow a float in a contract, and `strconv.ParseFloat` is
  opaque in the model, so "the result is the greatest number" cannot be
  stated;
- "the result is one of the versions" is true, but cannot be proved in
  v0.5.0. go2lean translates the `return` inside the loop as
  `ret := …; break`, and the loop invariant must still hold at that point.
  At the first iteration, `latest` is `""` there, and an invariant cannot
  refer to `err` or to `ret`.

**`inventory/diff.go` — `Diff`, `diffSet` (= cli-utils
`ObjMetadataSet.Diff`), `listIDs` (= `ListMetadata`).** Changes in the copy:
- inventories are slices of `{ID, Version}`;
- IDs are compared as strings, not as parsed `ObjMetadata`; the two are the
  same for IDs in the form that `ObjMetadata.String()` makes;
- the parse error of `ListMetadata` is gone;
- `map[...]struct{}` became `map[...]bool`, and `make` of a map has no size
  hint (v0.5.0 rejects both);
- the result keeps the ID and the version instead of an `Unstructured`;
- the final `sort.Sort(ssa.SortableUnstructureds(...))` is left out; it
  changes only the order.

Proved:
- each result is an entry of `inv` whose ID is not in `target`;
- each entry of `inv` whose ID is not in `target` is in the result;
- the version of each result is the version of an entry of `inv` with that
  ID;
- `diffSet` has the same properties for strings;
- no panic, and all loops terminate.

This needed loop invariants on all six loops, including that the maps are
not nil and that their sizes do not overflow. go_verify alone proved none
of the loop steps, and `grind` did not help. All 11 conditions that were
left are proved by hand in `lean/Verify/Proofs/Inventory.lean`.

## What go2lean could not do (v0.5.0)

- Translate the original code. It rejects:
  - `sort.StringSlice` and `sort.Reverse`;
  - a slice variable that shares memory (`var sorted sort.StringSlice = versions`);
  - `struct{}`;
  - a `make` of a map with a size hint that is not a constant.
- State anything about float values (by design).
- Prove an invariant of a loop that has a `return` inside, when the
  invariant is false at that return (above).
- Prove quantified loop steps over maps and appends automatically. Each one
  needed a hand proof, and the hypothesis names in a hand proof depend on
  the order of the goal (`rename_i`), so the proofs break when the generated
  model changes.

## Real finding: Numerical.Latest compares float64

The open fluxcd/image-reflector-controller#971 fixes this: with it, the
precision cases below pass and `NaN` is rejected like any other non-numeric
tag (checked on its head, and on v1.3.1 without it).

The contract "the result is the greatest number" (ASC) is false for the
real function. `go test -run TestNumericalLatest_FloatEdges` against
image-reflector-controller `8512927` (the test is in
`tests/numerical_float_test.go.txt`; copy it to `internal/policy/` as
`numerical_float_test.go`):

```
NaN in the middle: Latest(["2" "NaN" "1"]) = "1", want "2"
NaN last: Latest(["1" "2" "nan"]) = "nan", want "2"
above 2^53: Latest(["9007199254740993" "9007199254740992"]) = "9007199254740992", want "9007199254740993"
19-digit timestamps: Latest(["1700000000000000100" "1700000000000000000"]) = "1700000000000000000", want "1700000000000000100"
```

- A tag that parses to NaN (`NaN`, `nan`) makes every later tag win.
- Integers above 2^53 that round to the same float64 compare as equal, and
  the later tag wins.

Upstream:
- the precision case is already in open PR
  fluxcd/image-reflector-controller#971, which uses `big.Rat`;
- that PR does not mention NaN. `big.Rat.SetString` rejects `NaN` and
  `Inf`, so with it such a tag gives an error instead of a wrong choice. It
  also accepts `0x10` and `1_000`, which `ParseFloat` rejects;
- I found no issue about NaN.

The impact is small: a `filterTags` pattern that extracts only digits keeps
NaN out, and the precision case needs numbers of 16 digits or more.
