`alphabetical.go.txt` is the original `Alphabetical.Latest` with a contract.
`go tool go2lean needs ./...` (v0.5.0) on it:

```
Unsupported constructs: 4, at 5 places

    2  sort.Sort of a value that is not T(x): go2lean supports a conversion T(x) of a slice variable x to a named slice type T of the package, with the methods Len, Less and Swap in the standard form (Len: return len(a); Swap: a[i], a[j] = a[j], a[i])
       at: policy/alphabetical.go:33:3, policy/alphabetical.go:35:3

    1  a copy of a slice or map shares its memory
       at: policy/alphabetical.go:31:32

    1  a slice argument that the function writes must be a variable
       at: policy/alphabetical.go:35:13

    1  type sort.StringSlice
       at: policy/alphabetical.go:31:6
```

The first version of `inventory/diff.go` gave:

```
    2  make of a map with a size hint that is not a constant
    2  type struct{}
```
