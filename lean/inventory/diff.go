// Package inventory has a copy of kustomize-controller internal/inventory
// Diff, with ObjMetadataSet.Diff of fluxcd/cli-utils v1.4.0.
package inventory

// Entry is a kustomizev1.ResourceRef: the ID of an object and its version.
type Entry struct {
	ID      string
	Version string
}

// Object is what Diff keeps of each unstructured.Unstructured that it
// returns: the object and the version that it puts in the GVK.
type Object struct {
	ID      string
	Version string
}

// listIDs stands for ListMetadata. The original parses each ID with
// object.ParseObjMetadata and can return its error; the copy keeps the ID.
// So the copy compares IDs as strings, and the original compares the parsed
// ObjMetadata (namespace, name, group, kind). The two agree when each ID is
// in the form that ObjMetadata.String() makes, which is how
// kustomize-controller writes them.
//
//lean:ensures len(result) == len(inv)
//lean:ensures forall i int :: 0 <= i && i < len(inv) ==> result[i] == inv[i].ID
func listIDs(inv []Entry) []string {
	var metas []string
	//lean:invariant len(metas) == iterations()
	//lean:invariant forall j int :: 0 <= j && j < iterations() ==> metas[j] == inv[j].ID
	for _, e := range inv {
		metas = append(metas, e.ID)
	}
	return metas
}

// diffSet is ObjMetadataSet.Diff (cli-utils pkg/object/objmetadata_set.go),
// with string keys in place of ObjMetadata keys, bool values in place of
// struct{} (go2lean v0.5.0 has no struct{} type) and no size hint in make
// (go2lean v0.5.0 permits only a constant hint).
//
//lean:ensures forall i int :: 0 <= i && i < len(result) ==> (exists j int :: 0 <= j && j < len(setA) && setA[j] == result[i])
//lean:ensures forall i int :: 0 <= i && i < len(result) ==> (forall k int :: 0 <= k && k < len(setB) ==> setB[k] != result[i])
//lean:ensures forall j int :: 0 <= j && j < len(setA) && (forall k int :: 0 <= k && k < len(setB) ==> setB[k] != setA[j]) ==> (exists i int :: 0 <= i && i < len(result) && result[i] == setA[j])
func diffSet(setA, setB []string) []string {
	// Create a map of the elements of A
	m := make(map[string]bool)
	//lean:invariant m != nil && len(m) <= iterations()
	//lean:invariant forall j int :: 0 <= j && j < iterations() ==> has(m, setA[j])
	for _, a := range setA {
		m[a] = true
	}
	// Remove from A each element of B
	//lean:invariant m != nil
	//lean:invariant forall k int :: 0 <= k && k < iterations() ==> !has(m, setB[k])
	//lean:invariant forall j int :: 0 <= j && j < len(setA) && (forall k int :: 0 <= k && k < iterations() ==> setB[k] != setA[j]) ==> has(m, setA[j])
	for _, b := range setB {
		delete(m, b) // OK to delete even if b not in m
	}
	// Create/return slice from the map of remaining items
	diff := make([]string, 0, len(m))
	// Iterate over setA to retain input order and have stable output
	//lean:invariant m != nil && len(diff) <= iterations()
	//lean:invariant forall k int :: 0 <= k && k < len(setB) ==> !has(m, setB[k])
	//lean:invariant forall i int :: 0 <= i && i < len(diff) ==> (exists j int :: 0 <= j && j < len(setA) && setA[j] == diff[i])
	//lean:invariant forall i int :: 0 <= i && i < len(diff) ==> (forall k int :: 0 <= k && k < len(setB) ==> setB[k] != diff[i])
	//lean:invariant forall j int :: 0 <= j && j < len(setA) && (forall k int :: 0 <= k && k < len(setB) ==> setB[k] != setA[j]) ==> (exists i int :: 0 <= i && i < len(diff) && diff[i] == setA[j]) || (j >= iterations() && has(m, setA[j]))
	for _, id := range setA {
		if _, ok := m[id]; ok {
			diff = append(diff, id)
			delete(m, id)
		}
	}
	return diff
}

// Diff returns the objects of inv that are not in target.
//
// Copy of the original. Changes: the inventories are slices of entries; the
// error of ListMetadata is gone (see listIDs); make of the map has no size
// hint; the result keeps the ID and
// the version in place of an Unstructured; the final
// sort.Sort(ssa.SortableUnstructureds(objects)) is not in the copy (it
// changes only the order).
//
//lean:ensures forall i int :: 0 <= i && i < len(result) ==> (forall k int :: 0 <= k && k < len(target) ==> target[k].ID != result[i].ID)
//lean:ensures forall i int :: 0 <= i && i < len(result) ==> (exists j int :: 0 <= j && j < len(inv) && inv[j].ID == result[i].ID && inv[j].Version == result[i].Version)
//lean:ensures forall j int :: 0 <= j && j < len(inv) && (forall k int :: 0 <= k && k < len(target) ==> target[k].ID != inv[j].ID) ==> (exists i int :: 0 <= i && i < len(result) && result[i].ID == inv[j].ID)
func Diff(inv []Entry, target []Entry) []Object {
	versionMap := make(map[string]string)
	//lean:invariant versionMap != nil && len(versionMap) <= iterations()
	//lean:invariant forall j int :: 0 <= j && j < iterations() ==> (exists j2 int :: 0 <= j2 && j2 < iterations() && inv[j2].ID == inv[j].ID && inv[j2].Version == versionMap[inv[j].ID])
	for _, entry := range inv {
		versionMap[entry.ID] = entry.Version
	}

	objects := make([]Object, 0)
	aList := listIDs(inv)
	bList := listIDs(target)

	list := diffSet(aList, bList)
	if len(list) == 0 {
		return objects
	}

	//lean:invariant len(objects) == iterations()
	//lean:invariant forall i int :: 0 <= i && i < iterations() ==> objects[i].ID == list[i] && objects[i].Version == versionMap[list[i]]
	for _, id := range list {
		objects = append(objects, Object{ID: id, Version: versionMap[id]})
	}
	return objects
}
