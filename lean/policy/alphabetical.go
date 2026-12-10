// Package policy has copies of image-reflector-controller internal/policy.
package policy

import (
	"fmt"
	"sort"
)

const (
	// AlphabeticalOrderAsc ascending order
	AlphabeticalOrderAsc = "ASC"
	// AlphabeticalOrderDesc descending order
	AlphabeticalOrderDesc = "DESC"
)

// Alphabetical representes a alphabetical ordering policy
type Alphabetical struct {
	Order string
}

// reverseStrings is sort.Reverse(sort.StringSlice(a)): Less(i, j) is
// StringSlice.Less(j, i), that is a[j] < a[i].
type reverseStrings []string

func (a reverseStrings) Len() int { return len(a) }

//lean:requires 0 <= i && i < len(a) && 0 <= j && j < len(a)
func (a reverseStrings) Less(i, j int) bool { return a[j] < a[i] }

//lean:requires 0 <= i && i < len(a) && 0 <= j && j < len(a)
func (a reverseStrings) Swap(i, j int) { a[i], a[j] = a[j], a[i] }

// Latest returns latest version from a provided list of strings.
//
// Copy of the original. Changes: the original sorts `sorted`, a
// sort.StringSlice that shares the memory of `versions`; the copy sorts
// `versions` itself, which is the same thing (the caller's slice is sorted
// in both). sort.Sort(sorted) is sort.Strings, and
// sort.Sort(sort.Reverse(sorted)) is sort.Sort(reverseStrings(versions)).
//
//lean:requires p != nil
//lean:ensures (result1 == nil) == (len(old(versions)) > 0)
//lean:ensures perm(versions, old(versions))
//lean:ensures result1 == nil ==> (exists i int :: 0 <= i && i < len(old(versions)) && old(versions)[i] == result0)
//lean:ensures result1 == nil && p.Order == AlphabeticalOrderDesc ==> (forall i int :: 0 <= i && i < len(old(versions)) ==> result0 <= old(versions)[i])
//lean:ensures result1 == nil && p.Order != AlphabeticalOrderDesc ==> (forall i int :: 0 <= i && i < len(old(versions)) ==> old(versions)[i] <= result0)
func (p *Alphabetical) Latest(versions []string) (string, error) {
	if len(versions) == 0 {
		return "", fmt.Errorf("version list argument cannot be empty")
	}

	if p.Order == AlphabeticalOrderDesc {
		sort.Strings(versions)
	} else {
		sort.Sort(reverseStrings(versions))
	}
	return versions[0], nil
}
