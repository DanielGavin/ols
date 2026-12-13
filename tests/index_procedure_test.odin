package tests

import "core:testing"

import "src:common"

import test "src:testing"

@(test)
ast_hover_external_proc_type_alias_parameter :: proc(t: ^testing.T) {
	packages := make([dynamic]test.Package, context.temp_allocator)

	append(
		&packages,
		test.Package {
			pkg = "my_package",
			source = `package my_package
		Callback :: proc(value: int = 3, name: string) -> (int, bool)
		`,
		},
	)
	source := test.Source {
		main     = `package test
		import "my_package"
		run :: proc(cb: my_package.Callback) {
			cb{*}
		}
		`,
		packages = packages[:],
	}

	test.expect_hover(t, &source, "test.cb: my_package.Callback")
}

@(test)
ast_hover_external_proc_default_values :: proc(t: ^testing.T) {
	packages := make([dynamic]test.Package, context.temp_allocator)

	append(
		&packages,
		test.Package {
			pkg = "my_package",
			source = `package my_package
		make_thing :: proc(size := 16, name: string = "x") -> int {
			return size
		}
		`,
		},
	)
	source := test.Source {
		main     = `package test
		import "my_package"
		main :: proc() {
			my_package.make_th{*}ing()
		}
		`,
		packages = packages[:],
	}

	test.expect_hover_contains(t, &source, "make_thing :: proc(size := 16, name: string = \"x\") -> int")
}

@(test)
ast_hover_external_proc_attribute :: proc(t: ^testing.T) {
	packages := make([dynamic]test.Package, context.temp_allocator)

	append(
		&packages,
		test.Package {
			pkg = "my_package",
			source = `package my_package
		@(deprecated="use other_thing")
		old_thing :: proc(a: int) -> int {
			return a
		}
		`,
		},
	)
	source := test.Source {
		main     = `package test
		import "my_package"
		main :: proc() {
			my_package.old_th{*}ing(1)
		}
		`,
		packages = packages[:],
	}

	test.expect_hover_contains(t, &source, "@(deprecated=\"use other_thing\")")
}

@(test)
ast_hover_proc_alias_to_external_proc :: proc(t: ^testing.T) {
	packages := make([dynamic]test.Package, context.temp_allocator)

	append(
		&packages,
		test.Package {
			pkg = "my_package",
			source = `package my_package
		real_thing :: proc(a: int) -> int {
			return a
		}
		`,
		},
	)
	source := test.Source {
		main     = `package test
		import "my_package"
		Alias :: my_package.real_thing
		main :: proc() {
			Alias{*}(1)
		}
		`,
		packages = packages[:],
	}

	test.expect_hover_contains(t, &source, "proc(a: int) -> int")
}

@(test)
ast_hover_distinct_proc_type :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		Handler :: distinct proc(x: int) -> bool
		use :: proc(h: Handler) {
			h{*}
		}
		`,
	}

	test.expect_hover_contains(t, &source, "Handler")
}

@(test)
ast_hover_proc_group_of_external_procs :: proc(t: ^testing.T) {
	packages := make([dynamic]test.Package, context.temp_allocator)

	append(
		&packages,
		test.Package {
			pkg = "my_package",
			source = `package my_package
		add_int :: proc(a, b: int) -> int {
			return a + b
		}
		add_f32 :: proc(a, b: f32) -> f32 {
			return a + b
		}
		add :: proc {
			add_int,
			add_f32,
		}
		`,
		},
	)
	source := test.Source {
		main     = `package test
		import "my_package"
		main :: proc() {
			x := my_package.ad{*}d(1, 2)
		}
		`,
		packages = packages[:],
	}

	test.expect_hover_contains(t, &source, "my_package.add :: proc")
}

@(test)
ast_definition_external_proc_group_member :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test
		add_int :: proc(a, b: int) -> int {
			return a + b
		}
		add :: proc {
			add_int,
		}
		main :: proc() {
			x := ad{*}d(1, 2)
		}
		`,
	}

	location := common.Location {
		range = {start = {line = 4, character = 2}, end = {line = 4, character = 5}},
	}

	test.expect_definition_locations(t, &source, {location})
}
