package policy

import (
	"fmt"
	"strconv"
)

const (
	// NumericalOrderAsc ascending order
	NumericalOrderAsc = "ASC"
	// NumericalOrderDesc descending order
	NumericalOrderDesc = "DESC"
)

// Numerical representes a Numerical ordering policy
type Numerical struct {
	Order string
}

// Latest returns latest version from a provided list of strings.
//
// The original code, unchanged. The contract is only that it does not panic
// and ends, for each input. A contract cannot name a float in go2lean, so it
// cannot say that the result is the greatest number. "The result is one of
// the versions" is true but cannot be proved in go2lean v0.5.0: see
// ../README.md.
//
//lean:requires p != nil
func (p *Numerical) Latest(versions []string) (string, error) {
	if len(versions) == 0 {
		return "", fmt.Errorf("version list argument cannot be empty")
	}

	var latest string
	var pv float64
	for i, version := range versions {
		cv, err := strconv.ParseFloat(version, 64)
		if err != nil {
			return "", fmt.Errorf("failed to parse invalid numeric value '%s'", version)
		}

		switch {
		case i == 0:
			// First iteration, nothing to compare
		case p.Order == NumericalOrderAsc && cv < pv, p.Order == NumericalOrderDesc && cv > pv:
			continue
		}

		latest = version
		pv = cv
	}

	return latest, nil
}
