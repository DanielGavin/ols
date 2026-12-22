package tests

import "core:testing"

import "src:common"
import "src:server"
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

	test.expect_fuzzy_search_symbols(
		t,
		&source,
		"test/lib",
		"leaf",
		true,
		{"Inner.leaf"},
		{"Outer.inner.leaf"},
		field_depth = 0,
	)
	test.expect_fuzzy_search_symbols(t, &source, "test/lib", "deeper.target", true, {}, {"Outer.inner.deeper.target"}, field_depth = 1)
	test.expect_fuzzy_search_symbols(t, &source, "test/lib", "deeper.target", true, {"Outer.inner.deeper.target"}, field_depth = 2)
}

@(test)
fuzzy_field_search_config :: proc(t: ^testing.T) {
	config: common.Config
	config.fuzzy_field_search_depth = server.Default_Fuzzy_Field_Depth
	config.profile.os = "linux"
	config.profile.arch = "amd64"

	ols_config: server.OlsConfig
	ols_config.enable_fuzzy_field_search = Maybe(bool)(true)
	ols_config.fuzzy_field_search_depth = Maybe(int)(16)

	server.read_ols_initialize_options(&config, ols_config, {})

	testing.expect_value(t, config.enable_fuzzy_field_search, true)
	testing.expect_value(t, config.fuzzy_field_search_depth, server.Max_Fuzzy_Field_Depth)

	ols_config.fuzzy_field_search_depth = Maybe(int)(-3)
	server.read_ols_initialize_options(&config, ols_config, {})
	testing.expect_value(t, config.fuzzy_field_search_depth, 0)
}
