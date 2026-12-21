package tests

import "core:testing"

import "src:server"
import test "src:testing"

@(test)
ast_completion_fake_method_simple :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "methods"
		main :: proc() {
			n: int
			n.{*}
		}
		`,
		packages = {
			{
				pkg = "methods",
				source = `package methods
		double :: proc(x: int) -> int { return x * 2 }
		`,
			},
		},
		config = {enable_fake_method = true},
	}
	// Should show 'double' as a fake method for int
	test.expect_completion_labels(t, &source, ".", {"double"})
}

@(test)
ast_completion_fake_method_replaces_typed_text :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		main :: proc() {
			str: string
			str.foo{*}
		}
		`,
		files = {
			{
				name = "lib.odin",
				source = `package test
				foo :: proc(s: string, i: int) {}
				`,
			},
		},
		config = {enable_fake_method = true},
	}

	expected_edit := server.TextEdit {
		newText = "foo(str$0)",
		range   = {start = {line = 3, character = 7}, end = {line = 3, character = 10}},
	}

	expected_additional_edits := []server.TextEdit {
		{
			newText = "",
			range   = {start = {line = 3, character = 3}, end = {line = 3, character = 7}},
		},
	}

	// Should be 'foo(str)', not 'foo(str)foo'
	test.expect_completion_edits(t, &source, "", "foo", expected_edit, expected_additional_edits)
}

@(test)
ast_completion_fake_method_builtin_type_uses_builtin_pkg :: proc(t: ^testing.T) {
	// This test verifies that fake methods for builtin types (int, f32, string, etc.)
	// are correctly looked up using "$builtin" as the package, not the package where
	// the variable is declared. Without this fix, the method lookup would fail because:
	// - Storage: method stored with key {pkg = "$builtin", name = "int"}
	// - Lookup (wrong): would use {pkg = "test", name = "int"} based on variable's declaring package
	// - Lookup (correct): uses {pkg = "$builtin", name = "int"} for builtin types
	source := test.Source {
		main = `package test
		import "math_utils"
		main :: proc() {
			x: f32
			x.{*}
		}
		`,
		packages = {
			{
				pkg = "math_utils",
				source = `package math_utils
		square :: proc(v: f32) -> f32 { return v * v }
		cube :: proc(v: f32) -> f32 { return v * v * v }
		`,
			},
		},
		config = {enable_fake_method = true},
	}
	// Both methods should appear as fake methods for f32, proving that
	// the lookup correctly uses "$builtin" instead of "test" for the package
	test.expect_completion_labels(t, &source, ".", {"square", "cube"})
}

@(test)
fake_method_builtin_type_alias :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "lib"
		main :: proc() {
			x: lib.My_Int
			x.{*}
		}
		`,
		packages = {
			{
				pkg = "lib",
				source = `package lib
				My_Int :: int
				takes_alias :: proc(x: My_Int) {}
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_labels(t, &source, ".", {"takes_alias"})
}

@(test)
fake_method_pointer_adjustments_from_indexed_file :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Thing :: struct { a: int }
		main :: proc() {
			val: Thing
			val.{*}
		}
		`,
		files = {
			{
				name = "lib.odin",
				source = `package test
				takes_ptr :: proc(x: ^Thing) {}
				takes_val :: proc(x: Thing) {}
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_edit_text(t, &source, ".", "takes_ptr", "takes_ptr(&val)$0")
}

@(test)
fake_method_pointer_adjustments_deref_from_indexed_file :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Thing :: struct { a: int }
		main :: proc() {
			ptr: ^Thing
			ptr.{*}
		}
		`,
		files = {
			{
				name = "lib.odin",
				source = `package test
				takes_ptr :: proc(x: ^Thing) {}
				takes_val :: proc(x: Thing) {}
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_edit_text(t, &source, ".", "takes_val", "takes_val(ptr^)$0")
}

@(test)
ast_completion_fake_method_using_subtype :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "lib"
		main :: proc() {
			outer: lib.Outer
			outer.{*}
		}
		`,
		packages = {
			{
				pkg = "lib",
				source = `package lib
					Inner :: struct {foo: int, using outer: ^Outer} // Infinite recursion check
					Outer :: struct {using inner: ^Inner}

					takes_inner :: proc (inner: Inner) {}
					takes_outer :: proc (outer: Outer) {}
				`,
			},
		},
		config = {enable_fake_method = true},
	}

	test.expect_completion_labels(t, &source, ".", {"takes_inner", "takes_outer", "inner", "foo"})
}

@(test)
fake_method_private_package_hidden_across_packages :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "lib"
		main :: proc() {
			x: lib.Thing
			x.{*}
		}
		`,
		packages = {
			{
				pkg = "lib",
				source = `package lib
				Thing :: struct { a: int }
				@(private="package")
				hidden_proc :: proc(x: Thing) {}
				shown_proc :: proc(x: Thing) {}
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_labels(t, &source, ".", {"a", "shown_proc"}, {"hidden_proc"})
}

@(test)
fake_method_private_file_hidden_across_packages :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "lib"
		main :: proc() {
			x: lib.Thing
			x.{*}
		}
		`,
		packages = {
			{
				pkg = "lib",
				files = {
					{"types.odin", `package lib
					Thing :: struct { a: int }
					`},
					{"methods.odin", `package lib
					@(private="file")
					hidden_proc :: proc(x: Thing) {}
					shown_proc :: proc(x: Thing) {}
					`},
				},
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_labels(t, &source, ".", {"a", "shown_proc"}, {"hidden_proc"})
}

@(test)
fake_method_same_package_visibility :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Thing :: struct { a: int }
		main :: proc() {
			x: Thing
			x.{*}
		}
		`,
		files = {
			{
				name = "lib.odin",
				source = `package test
				@(private="package")
				pkg_private :: proc(x: Thing) {}
				@(private="file")
				file_private :: proc(x: Thing) {}
				public_proc :: proc(x: Thing) {}
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_labels(
		t,
		&source,
		".",
		{"a", "pkg_private", "public_proc"},
		{"file_private"},
	)
}

@(test)
ast_completion_fake_method_proc_alias :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "methods"
		main :: proc() {
			thing: methods.Thing
			thing.{*}
		}
		`,
		packages = {
			{
				pkg = "methods",
				source = `package methods
				Thing :: struct {a, b: int}
				thing_foo :: proc(t: ^Thing) {}
				thing_bar :: thing_foo
				thing_baz :: thing_bar
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	// Both thing_foo, thing_bar and thing_baz should appear as fake methods for Thing
	test.expect_completion_labels(t, &source, ".", {"thing_foo", "thing_bar", "thing_baz", "a", "b"})
}

@(test)
ast_completion_fake_method_proc_alias_cross_package :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "core"
		main :: proc() {
			r: core.Rect
			r.{*}
		}
		`,
		packages = {
			{
				pkg = "math",
				source = `package math
				Rect :: struct {width, height: f32}
				rect_area :: proc(r: Rect) -> f32 { return r.width * r.height }
				`,
			},
			{
				pkg = "mid",
				source = `package mid
				import "../math"
				rect_area :: math.rect_area
				`,
			},
			{
				pkg = "core",
				source = `package core
				import "../math"
				import "../mid"
				Rect :: math.Rect
				rect_area :: mid.rect_area
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	// rect_area alias chain from core package should show as fake method for Rect
	test.expect_completion_labels(t, &source, ".", {"rect_area", "width", "height"})
}

@(test)
fake_method_type_alias_canonicalization :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "lib"
		main :: proc() {
			x: lib.Thing
			x.{*}
		}
		`,
		packages = {
			{
				pkg = "lib",
				source = `package lib
				Thing :: struct { a: int }
				Alias :: Thing
				Alias2 :: Alias
				Distinct_Thing :: distinct Thing
				takes_alias :: proc(x: Alias2) {}
				takes_thing :: proc(x: Thing) {}
				takes_distinct :: proc(x: Distinct_Thing) {}
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_labels(
		t,
		&source,
		".",
		{"a", "takes_alias", "takes_thing"},
		{"takes_distinct"},
	)
}

@(test)
fake_method_alias_receiver_canonicalization :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "lib"
		main :: proc() {
			x: lib.Alias
			x.{*}
		}
		`,
		packages = {
			{
				pkg = "lib",
				source = `package lib
				Thing :: struct { a: int }
				Alias :: Thing
				takes_alias :: proc(x: Alias) {}
				takes_thing :: proc(x: Thing) {}
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_labels(t, &source, ".", {"a", "takes_alias", "takes_thing"})
}

@(test)
fake_method_alias_cross_file_order :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "lib"
		main :: proc() {
			x: lib.Thing
			x.{*}
		}
		`,
		packages = {
			{
				pkg = "lib",
				files = {
					{"a_procs.odin", `package lib
					takes_alias :: proc(x: Alias) {}
					`},
					{"b_types.odin", `package lib
					Thing :: struct { a: int }
					Alias :: Thing
					`},
				},
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_labels(t, &source, ".", {"a", "takes_alias"})
}

@(test)
fake_method_cross_package_type_alias_chain :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "core"
		main :: proc() {
			x: core.Thing
			x.{*}
		}
		`,
		packages = {
			{
				pkg = "math",
				source = `package math
				Thing :: struct { a: int }
				`,
			},
			{
				pkg = "mid",
				source = `package mid
				import "../math"
				Thing :: math.Thing
				takes_thing :: proc(x: Thing) {}
				`,
			},
			{
				pkg = "core",
				source = `package core
				import "../mid"
				Thing :: mid.Thing
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_labels(t, &source, ".", {"a", "takes_thing"})
}

@(test)
fake_method_proc_alias_indexed_before_target :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Thing :: struct { a: int }
		main :: proc() {
			val: Thing
			val.{*}
		}
		`,
		files = {
			{
				name = "a_alias.odin",
				source = `package test
				thing_bar :: thing_foo
				`,
			},
			{
				name = "b_proc.odin",
				source = `package test
				thing_foo :: proc(x: Thing) {}
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_labels(t, &source, ".", {"a", "thing_bar", "thing_foo"})
}

@(test)
fake_method_proc_taking_qualified_type :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "lib"
		import "helpers"
		main :: proc() {
			x: lib.Thing
			x.{*}
		}
		`,
		packages = {
			{
				pkg = "lib",
				source = `package lib
				Thing :: struct { a: int }
				`,
			},
			{
				pkg = "helpers",
				source = `package helpers
				import "../lib"
				helper_proc :: proc(x: lib.Thing) {}
				helper_ptr :: proc(x: ^lib.Thing) {}
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_labels(t, &source, ".", {"a", "helper_proc", "helper_ptr"})
}

@(test)
fake_method_proc_taking_qualified_type_pointer_adjustment :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "lib"
		import "helpers"
		main :: proc() {
			x: lib.Thing
			x.{*}
		}
		`,
		packages = {
			{
				pkg = "lib",
				source = `package lib
				Thing :: struct { a: int }
				`,
			},
			{
				pkg = "helpers",
				source = `package helpers
				import "../lib"
				helper_ptr :: proc(x: ^lib.Thing) {}
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_edit_text(
		t,
		&source,
		".",
		"helper_ptr",
		"helpers.helper_ptr(&x)$0",
	)
}

@(test)
ast_completion_fake_method_proc_group :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "methods"
		main :: proc() {
			n: int
			n.{*}
		}
		`,
		packages = {
			{
				pkg = "methods",
				source = `package methods
		add_int :: proc(a, b: int) -> int { return a + b }
		add_something :: proc(a: int, b: string) {}
		add_float :: proc(a, b: f32) -> f32 { return a + b }
		add :: proc { add_float, add_int, add_something }
		`,
			},
		},
		config = {enable_fake_method = true},
	}
	// Should show 'add' (the proc group), not 'add_int' or 'add_something' (individual procs)
	test.expect_completion_labels(t, &source, ".", {"add"}, {"add_int", "add_something"})
}

@(test)
ast_completion_fake_method_proc_group_only_shows_group :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "methods"
		main :: proc() {
			s: methods.My_Struct
			s.{*}
		}
		`,
		packages = {
			{
				pkg = "methods",
				source = `package methods
		My_Struct :: struct { x: int }

		do_thing_int :: proc(s: My_Struct, v: int) {}
		do_thing_str :: proc(s: My_Struct, v: string) {}
		do_thing :: proc { do_thing_int, do_thing_str }

		// standalone proc not in a group
		standalone_method :: proc(s: My_Struct) {}
		`,
			},
		},
		config = {enable_fake_method = true},
	}
	// Should show 'do_thing' (group) and 'standalone_method', but NOT 'do_thing_int' or 'do_thing_str'
	test.expect_completion_labels(t, &source, ".", {"do_thing", "standalone_method"}, {"do_thing_int", "do_thing_str"})
}

@(test)
ast_completion_fake_method_proc_group_with_only_one_proc :: proc(t: ^testing.T) {
	// This is to verify that even if a proc group has only one member,
	// it still shows up as a group and does not show the individual proc.
	source := test.Source {
		main = `package test
		import "methods"
		main :: proc() {
			s: methods.My_Struct
			s.{*}
		}
		`,
		packages = {
			{
				pkg = "methods",
				source = `package methods
		My_Struct :: struct { x: int }

		do_thing_int :: proc(s: My_Struct, v: int) {}
		do_thing :: proc { do_thing_int }

		// standalone proc not in a group
		standalone_method :: proc(s: My_Struct) {}
		`,
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_labels(t, &source, ".", {"do_thing", "standalone_method"}, {"do_thing_int" })
}

@(test)
ast_completion_fake_method_proc_group_single_arg_cursor_position :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "methods"
		main :: proc() {
			n: int
			n.{*}
		}
		`,
		packages = {
			{
				pkg = "methods",
				source = `package methods
		// All members only take a single argument (the receiver)
		negate_a :: proc(x: int) -> int { return -x }
		negate_b :: proc(x: int) -> int { return 0 - x }
		negate :: proc { negate_a, negate_b }
		`,
			},
		},
		config = {enable_fake_method = true},
	}
	// The proc group 'negate' should have cursor AFTER parentheses since no additional args
	test.expect_completion_edit_text(t, &source, ".", "negate", "methods.negate(n)$0")
}

@(test)
fake_method_proc_group_member_indexed_before_group :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Thing :: struct { a: int }
		main :: proc() {
			x: Thing
			x.{*}
		}
		`,
		files = {
			{
				name = "a_member.odin",
				source = `package test
				member_proc :: proc(x: Thing, v: int) {}
				`,
			},
			{
				name = "b_group.odin",
				source = `package test
				group_proc :: proc { member_proc }
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_labels(t, &source, ".", {"a", "group_proc"}, {"member_proc"})
}

@(test)
fake_method_proc_group_indexed_before_member :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		Thing :: struct { a: int }
		main :: proc() {
			x: Thing
			x.{*}
		}
		`,
		files = {
			{
				name = "a_group.odin",
				source = `package test
				group_proc :: proc { member_proc }
				`,
			},
			{
				name = "b_member.odin",
				source = `package test
				member_proc :: proc(x: Thing, v: int) {}
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_labels(t, &source, ".", {"a", "group_proc"}, {"member_proc"})
}

@(test)
fake_method_proc_group_alias_cross_package :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "core"
		main :: proc() {
			r: core.Rect
			r.{*}
		}
		`,
		packages = {
			{
				pkg = "math",
				source = `package math
				Rect :: struct { width, height: f32 }
				area_rect :: proc(r: Rect) {}
				area :: proc { area_rect }
				`,
			},
			{
				pkg = "core",
				source = `package core
				import "../math"
				Rect :: math.Rect
				area :: math.area
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_labels(t, &source, ".", {"width", "height", "area"})
}

@(test)
fake_method_proc_group_imported_member_uses_member_package :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test
		import "lib"
		import "other"
		main :: proc() {
			h: other.Helper
			h.{*}
		}
		`,
		packages = {
			{
				pkg = "other",
				source = `package other
				Helper :: struct { h: int }
				other_proc :: proc(x: Helper) {}
				`,
			},
			{
				pkg = "lib",
				source = `package lib
				import "../other"
				guard :: proc { other.other_proc, guard_proc }
				guard_proc :: proc(x: int) {}
				`,
			},
		},
		config = {enable_fake_method = true},
	}
	test.expect_completion_labels(t, &source, ".", {"h", "guard", "other_proc"})
}
