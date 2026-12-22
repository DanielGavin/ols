package tests

import "core:testing"
import test "src:testing"

@(test)
fuzzy_search_nested_fields :: proc(t: ^testing.T) {
	packages := make([dynamic]test.Package, context.temp_allocator)
	append(
		&packages,
		test.Package {
			pkg = "lib",
			source = `package lib
			Outer :: struct {
				inner: Inner,
				direct: int,
			}
			Inner :: struct {
				leaf: f32,
				deeper: Deep,
			}
			Deep :: struct {
				target: bool,
			}
			Node :: struct {
				next: ^Node,
				value: int,
			}
			`,
		},
	)

	source := test.Source {
		main = `package test
		import "lib"
		main :: proc() {}
		`,
		packages = packages[:],
	}
	test.expect_fuzzy_search_symbols(t, &source, "test/lib", "Outer.inner.leaf", true, {"Outer.inner.leaf"})
	test.expect_fuzzy_search_symbols(t, &source, "test/lib", "leaf", true, {"Outer.inner.leaf", "Inner.leaf"})
	test.expect_fuzzy_search_symbols(t, &source, "test/lib", "deeper.target", true, {"Outer.inner.deeper.target"})
	test.expect_fuzzy_search_symbols(t, &source, "test/lib", "next", true, {"Node.next"})
}
