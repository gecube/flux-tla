/-
Proofs of the contracts in Policy.

go2lean made this file. `go2lean gen` adds a proof for each new
function; it does not change the proofs that are here.
-/
import Verify.Gen.Policy

open Go2Lean Std.WP

namespace Verify.Policy

/-- An element of an array is at some index. -/
theorem idx_of_mem {α : Type} [Inhabited α] {a : Array α} {x : α} (h : x ∈ a.toList) :
    ∃ i : Int, (0 ≤ i ∧ i < ↑a.size) ∧ a[i.toNat]! = x := by
  rcases List.mem_iff_getElem.1 h with ⟨k, hk, hx⟩
  simp only [Array.length_toList] at hk
  refine ⟨(k : Int), ⟨by omega, by omega⟩, ?_⟩
  simp only [Int.toNat_natCast]
  rw [getElem!_pos a k hk]
  simpa using hx

/-- The element at an index is an element of the array. -/
theorem mem_of_idx {α : Type} [Inhabited α] {a : Array α} {i : Int} (h0 : 0 ≤ i) (h1 : i < ↑a.size) :
    a[i.toNat]! ∈ a.toList := by
  have hk : i.toNat < a.size := by omega
  rw [getElem!_pos a i.toNat hk]
  exact Array.getElem_mem_toList hk

/-- The reverse of an order of Go is a strict weak order. -/
theorem isSWO_flip_ordered {β : Type} [GoOrdered β] : Go2Lean.Std.IsSWO (fun x y : β => y < x) :=
  ⟨fun _ _ h h' => GoOrdered.lt_irrefl _ (GoOrdered.lt_trans _ _ _ h h'),
   fun x y z h1 h2 => (GoOrdered.not_lt_iff_le x z).2
     (GoOrdered.le_trans ((GoOrdered.not_lt_iff_le y z).1 h2) ((GoOrdered.not_lt_iff_le x y).1 h1))⟩

theorem reverseStrings.Len.correct : reverseStrings.Len.spec := by
  intro a
  go_verify [reverseStrings.Len]
go_spec reverseStrings.Len.correct

theorem reverseStrings.Less.correct : reverseStrings.Less.spec := by
  intro a i j
  go_verify [reverseStrings.Less]
go_spec reverseStrings.Less.correct

theorem reverseStrings.Swap.correct : reverseStrings.Swap.spec := by
  intro a i j
  go_verify [reverseStrings.Swap]
go_spec reverseStrings.Swap.correct

/-- A slice whose `len` is not 0 has an element. -/
theorem size_pos_of_len {α : Type} {a : Slice α} (h : ¬a.len = 0) : 0 < a.data.size := by
  rcases Nat.eq_zero_or_pos a.data.size with h0 | h0
  · exact absurd (by unfold Slice.len; rw [h0]; rfl) h
  · exact h0

theorem Alphabetical.Latest.correct : Alphabetical.Latest.spec := by
  intro p versions
  vcgen [Alphabetical.Latest]
  all_goals go_auto
  -- DESC: sort.Strings, so versions[0] is the least.
  case vc4 =>
    rename_i _ hlen pv hpv hdesc hr x hx
    subst hpv
    obtain ⟨hsz, hperm, hsorted⟩ := hr
    have hpos := size_pos_of_len hlen
    have hm : x ∈ r.data.toList := by
      have := mem_of_idx (a := r.data) (i := 0) (by omega) (by omega)
      simpa [hx] using this
    refine ⟨by simp; omega, hperm, fun _ => idx_of_mem (hperm.mem_iff.1 hm), fun _ i hi => ?_, fun h => ?_⟩
    · obtain ⟨q, hq, hqx⟩ := idx_of_mem (hperm.mem_iff.2 (mem_of_idx hi.1 hi.2))
      rw [← hqx]
      have := hsorted 0 q ⟨⟨Int.le_refl _, hq.1⟩, hq.2⟩
      simpa [hx] using this
    · exact absurd hdesc (by simpa using h.2)
  -- ASC (the default): sort.Reverse, so versions[0] is the greatest.
  case vc8 =>
    rename_i _ hlen pv hpv hasc hr x hx
    subst hpv
    obtain ⟨hsz, hperm, hsorted⟩ := hr
    simp only [Std.ltb_def, GoM.valueD_pure, decide_eq_true_eq, decide_eq_false_iff_not] at hsorted
    have hs := hsorted isSWO_flip_ordered
    have hpos := size_pos_of_len hlen
    have hm : x ∈ r.data.toList := by
      have := mem_of_idx (a := r.data) (i := 0) (by omega) (by omega)
      simpa [hx] using this
    refine ⟨by simp; omega, hperm, fun _ => idx_of_mem (hperm.mem_iff.1 hm), fun h => ?_, fun _ i hi => ?_⟩
    · exact absurd (by simpa using h.2) hasc
    · obtain ⟨q, hq, hqx⟩ := idx_of_mem (hperm.mem_iff.2 (mem_of_idx hi.1 hi.2))
      rw [← hqx]
      have h0 := hs 0 q ⟨⟨Int.le_refl _, hq.1⟩, hq.2⟩
      have h1 : ¬ x < r.data[q.toNat]! := by simpa [hx] using h0
      exact (GoOrdered.not_lt_iff_le _ _).1 h1
go_spec Alphabetical.Latest.correct

theorem Numerical.Latest.correct : Numerical.Latest.spec := by
  intro p versions
  go_verify [Numerical.Latest]
go_spec Numerical.Latest.correct

end Verify.Policy
