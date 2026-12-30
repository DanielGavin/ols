package odinfmt_test

// The enable comment sits at a different column than the disable comment.
enable_indented_further :: proc(t: f64) -> f64 {
	q := 1.0 - t
	// odinfmt: disable
	return q*q*q + 3*q*q*t
	        // odinfmt: enable
}

enable_at_column_one :: proc(t: f64) -> f64 {
	q := 1.0 - t
	// odinfmt: disable
	return q*q*q + 3*q*q*t
// odinfmt: enable
}

// A disabled region is copied verbatim, so it must not pick up extra indentation when the
// procedure is nested.
outer :: proc() {
	inner :: proc(t: f64) -> f64 {
		q := 1.0 - t
		// odinfmt: disable
		return q*q*q + 3*q*q*t
		// odinfmt: enable
	}
}
