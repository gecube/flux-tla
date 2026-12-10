/-
Proofs of the contracts in Inventory.

go2lean made this file. `go2lean gen` adds a proof for each new
function; it does not change the proofs that are here.
-/
import Verify.Gen.Inventory

open Go2Lean Std.WP

namespace Verify.Inventory

theorem listIDs.correct : listIDs.spec := by
  intro inv
  vcgen [listIDs]
  all_goals go_auto
  -- One append keeps metas[j] == inv[j].ID.
  case vc7 =>
    go_norm
    rename_i mb a happ hinv hlt _ _ _ _
    obtain ⟨hsz, hget⟩ := happ
    obtain ⟨hmb, ⟨hi0, hi1⟩, hmsz, hall⟩ := hinv
    refine ⟨by omega, ⟨by omega, by omega⟩, by omega, ?_⟩
    intro j hj
    rw [hget]
    split
    next hj' =>
      have : j = i.toInt := by omega
      subst this; rfl
    next hj' => exact hall j ⟨hj.1, by omega⟩
go_spec listIDs.correct

set_option maxHeartbeats 4000000 in
theorem diffSet.correct : diffSet.spec := by
  intro setA setB
  vcgen [diffSet]
  all_goals go_auto
  -- Loop 1, m[a] = true: each element seen so far is a key.
  case vc23 =>
    go_norm
    rename_i mb m' hins hinv hlt _ _ _ _ _
    obtain ⟨hlive, hget, hsz1, hsz2⟩ := hins
    obtain ⟨hmb, ⟨hi0, hi1⟩, ⟨_, hmsz⟩, hall⟩ := hinv
    refine ⟨by omega, ⟨by omega, by omega⟩, ⟨hlive, ?_⟩, ?_⟩
    · cases h : (m.get? setA.data[i.toInt.toNat]!).isSome
      · have := hsz2 h; omega
      · have := hsz1 h; omega
    · intro j hj
      rw [hget]
      split
      next => rfl
      next hne =>
        by_cases hji : j = i.toInt
        · subst hji; exact absurd rfl hne
        · exact hall j ⟨hj.1, by omega⟩
  -- Loop 2, delete(m, b): the elements of B seen so far are not keys, and
  -- an element of A that is not one of them is still a key.
  case vc17 =>
    go_norm
    rename_i m1 mb hlt h1 hinv _ _ _ _ _ _ _
    obtain ⟨hmb, ⟨hi0, hi1⟩, hlive, hdel, hkeep⟩ := hinv
    refine ⟨by omega, ⟨by omega, by omega⟩, hlive, ?_, ?_⟩
    · intro k hk
      split
      next => rfl
      next hne =>
        by_cases hki : k = i_1.toInt
        · subst hki; exact absurd rfl hne
        · exact hdel k ⟨hk.1, by omega⟩
    · rintro j ⟨hj, hnb⟩
      split
      next heq => exact absurd heq.symm (hnb i_1.toInt ⟨by omega, by omega⟩)
      next => exact hkeep j ⟨hj, fun k hk => hnb k ⟨hk.1, by omega⟩⟩
  -- Loop 3, id is a key: append it and delete it.
  case vc12 =>
    go_norm
    rename_i mb d' hhas happ hlt _ _ h3 _ _ _ _ _ _ _ _ _ _ _ _ _ _
    obtain ⟨hdsz', hdget⟩ := happ
    obtain ⟨hmb, ⟨hi0, hi1⟩, ⟨hlive, hdsz⟩, hnoB, hinA, hnotB, hcomp⟩ := h3
    refine ⟨by omega, ⟨by omega, by omega⟩, ⟨hlive, by omega⟩, ?_, ?_, ?_, ?_⟩
    · intro k hk
      split
      next => rfl
      next => exact hnoB k hk
    · intro i hi
      rw [hdget]
      split
      next => exact ⟨i_2.toInt, ⟨by omega, by omega⟩, rfl⟩
      next hne => exact hinA i ⟨hi.1, by omega⟩
    · intro i hi k hk
      rw [hdget]
      split
      next =>
        intro heq
        have := hnoB k hk
        rw [heq, hhas] at this
        exact absurd this (by decide)
      next hne => exact hnotB i ⟨hi.1, by omega⟩ k hk
    · rintro j ⟨hj, hnb⟩
      rcases hcomp j ⟨hj, hnb⟩ with ⟨i, hi, hdi⟩ | ⟨hle, hjm⟩
      · left
        refine ⟨i, ⟨hi.1, by omega⟩, ?_⟩
        rw [hdget, if_neg (by omega)]
        exact hdi
      · by_cases heq : setA.data[j.toNat]! = setA.data[i_2.toInt.toNat]!
        · left
          refine ⟨(diff.data.size : Int), ⟨by omega, by omega⟩, ?_⟩
          rw [hdget, if_pos (by simp)]
          exact heq.symm
        · right
          have hj2 : j ≠ i_2.toInt := fun h => heq (by rw [h])
          refine ⟨by omega, ?_⟩
          rw [if_neg heq]
          exact hjm
  -- Loop 3, id is not a key: nothing changes.
  case vc13 =>
    go_norm
    rename_i mb hnhas hlt _ _ h3 _ _ _ _ _ _ _ _ _ _ _ _ _
    obtain ⟨hmb, ⟨hi0, hi1⟩, ⟨hlive, hdsz⟩, hnoB, hinA, hnotB, hcomp⟩ := h3
    refine ⟨by omega, ⟨by omega, by omega⟩, ⟨hlive, by omega⟩, hnoB, hinA, hnotB, ?_⟩
    rintro j ⟨hj, hnb⟩
    rcases hcomp j ⟨hj, hnb⟩ with h | ⟨hle, hjm⟩
    · exact Or.inl h
    · right
      have hj2 : j ≠ i_2.toInt := by
        intro h
        rw [h, hnhas] at hjm
        exact absurd hjm (by decide)
      exact ⟨by omega, hjm⟩
  -- After loop 3: an element of A that is not in B is in diff.
  case vc8 =>
    go_norm
    rename_i x hx _ _ h3 _ _ _ _ _ _ _ _ _ _ _ _ _
    obtain ⟨_, _, _, _, _, hcomp, hend⟩ := h3
    rcases hcomp x hx with h | h
    · exact h
    · exact absurd h.1 (by omega)
go_spec diffSet.correct

set_option maxHeartbeats 4000000 in
theorem Diff.correct : Diff.spec := by
  intro inv target
  vcgen [Diff]
  all_goals go_auto
  -- Loop 1, versionMap[entry.ID] = entry.Version: the value of each ID seen
  -- so far is the version of an entry with that ID.
  case vc19 =>
    go_norm
    rename_i mb m' hins hinv hlt _ _ _ _ _
    obtain ⟨hlive, hget, hsz1, hsz2⟩ := hins
    obtain ⟨hmb, ⟨hi0, hi1⟩, ⟨_, hmsz⟩, hall⟩ := hinv
    refine ⟨by omega, ⟨by omega, by omega⟩, ⟨hlive, ?_⟩, ?_⟩
    · cases h : (versionMap.get? inv.data[i.toInt.toNat]!.ID).isSome
      · have := hsz2 h; omega
      · have := hsz1 h; omega
    · intro j hj
      rw [hget]
      by_cases heq : inv.data[j.toNat]!.ID = inv.data[i.toInt.toNat]!.ID
      · rw [if_pos heq]
        exact ⟨i.toInt, ⟨⟨by omega, by omega⟩, heq.symm⟩, rfl⟩
      · rw [if_neg heq]
        have hj' : j < i.toInt := by
          rcases Int.lt_or_eq_of_le (show j ≤ i.toInt by omega) with h | h
          · exact h
          · exact absurd (by rw [h]) heq
        obtain ⟨j2, ⟨hj2b, hj2id⟩, hj2v⟩ := hall j ⟨hj.1, hj'⟩
        exact ⟨j2, ⟨⟨hj2b.1, by omega⟩, hj2id⟩, hj2v⟩
  -- Loop 2, append: objects[i] is list[i] with its version.
  case vc13 =>
    go_norm
    rename_i objs0 aL hA bL hB lst hD mb o' happ hinv hlt h1 _ _ _ _ _ _ _ _ _ _ _ _ ha hne
    obtain ⟨hosz', hoget⟩ := happ
    obtain ⟨hmb, ⟨hi0, hi1⟩, hosz, hall⟩ := hinv
    refine ⟨by omega, ⟨by omega, by omega⟩, by omega, ?_⟩
    intro i hi
    rw [hoget]
    by_cases hi' : i.toNat = objects.data.size
    · rw [if_pos hi']
      have : i = i_1.toInt := by omega
      subst this
      exact ⟨rfl, rfl⟩
    · rw [if_neg hi']
      exact hall i ⟨hi.1, by omega⟩
  -- Early return: list is empty, so no entry of inv is outside target.
  case vc5 =>
    go_norm
    rename_i objs0 aL hA bL hB lst hD x hx h1 _ _ _ _ _ _ _ _ ha hlen0
    obtain ⟨hAsz, hAget⟩ := hA
    obtain ⟨hBsz, hBget⟩ := hB
    obtain ⟨_, _, hcomp⟩ := hD
    obtain ⟨⟨hx0, hx1⟩, hxnt⟩ := hx
    obtain ⟨i, hi, _⟩ := hcomp x ⟨⟨hx0, by omega⟩, fun k hk => by
      rw [hBget k ⟨hk.1, by omega⟩, hAget x ⟨hx0, hx1⟩]
      exact hxnt k ⟨hk.1, by omega⟩⟩
    exact absurd hi.2 (by omega)
  -- Each result has the version of an entry of inv with its ID.
  case vc8 =>
    go_norm
    rename_i objs0 aL hA bL hB lst hD x hx h1 h2 _ _ _ _ _ _ _ _ _ _ _ ha hne
    obtain ⟨hAsz, hAget⟩ := hA
    obtain ⟨hinA, _, _⟩ := hD
    obtain ⟨⟨hi0, hi1⟩, _, hver, hiend⟩ := h1
    obtain ⟨⟨hj10, hj11⟩, hosz, hobj, hend⟩ := h2
    obtain ⟨hox, hov⟩ := hobj x ⟨hx.1, by omega⟩
    obtain ⟨j, hj, haj⟩ := hinA x ⟨hx.1, by omega⟩
    rw [hAget j ⟨hj.1, by omega⟩] at haj
    obtain ⟨j2, ⟨hj2b, hj2id⟩, hj2v⟩ := hver j ⟨hj.1, by omega⟩
    refine ⟨j2, ⟨⟨hj2b.1, by omega⟩, ?_⟩, ?_⟩
    · rw [hox, hj2id, haj]
    · rw [hov, hj2v, haj]
  -- Each entry of inv that is not in target is in the result.
  case vc9 =>
    go_norm
    rename_i objs0 aL hA bL hB lst hD x hx h1 h2 _ _ _ _ _ _ _ _ _ _ _ ha hne
    obtain ⟨hAsz, hAget⟩ := hA
    obtain ⟨hBsz, hBget⟩ := hB
    obtain ⟨_, _, hcomp⟩ := hD
    obtain ⟨⟨hx0, hx1⟩, hxnt⟩ := hx
    obtain ⟨⟨hi10, hi11⟩, hosz, hobj, hend⟩ := h2
    obtain ⟨i, hi, hli⟩ := hcomp x ⟨⟨hx0, by omega⟩, fun k hk => by
      rw [hBget k ⟨hk.1, by omega⟩, hAget x ⟨hx0, hx1⟩]
      exact hxnt k ⟨hk.1, by omega⟩⟩
    refine ⟨i, ⟨hi.1, by omega⟩, ?_⟩
    rw [(hobj i ⟨hi.1, by omega⟩).1, hli, hAget x ⟨hx0, hx1⟩]
go_spec Diff.correct

end Verify.Inventory
