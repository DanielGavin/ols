package tests

import "core:testing"

import test "src:testing"

@(test)
ast_inlay_hints_using_prefix :: proc(t: ^testing.T) {
	source := test.Source {
		main = `#+feature using-stmt
		package test

		Point :: struct { x: int }
		Wrapper :: struct { using point: Point }
		accept :: proc(x: int) {}

		main :: proc(using thing: ^Point, wrapper: Wrapper) {
			_ = [[thing.]]x
			_ = thing.x
			_ = wrapper.x
			_ = Point{x = [[thing.]]x}
			accept(x = [[thing.]]x)
			{
				x := 1
				_ = x
			}

			using other: struct { y: int }
			[[other.]]y = 1
			_ = [[other.]]y
			_ = other.y

			using inferred := struct { z: int }{}
			_ = [[inferred.]]z
		}
		`,
		config = {enable_inlay_hints_using = true},
	}
	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_using_statement_prefix :: proc(t: ^testing.T) {
	source := test.Source {
		main = `#+feature using-stmt
		package test

		Point :: struct { move: proc(self: ^Point) }
		Holder :: struct { point: ^Point }
		point: ^Point

		main :: proc(holder: Holder) {
			_ = point
			{
				using holder
				[[holder.]]point->move()
			}
			_ = point
		}
		`,
		config = {enable_inlay_hints_using = true},
	}
	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_using_selector_statement :: proc(t: ^testing.T) {
	source := test.Source {
		main = `#+feature using-stmt
		package test

		Foo :: struct { idx: int }
		Bar :: struct { foo: Foo }
		main :: proc() {
			bar: Bar
			using bar.foo
			[[bar.foo.]]idx = 12
			bar.foo.idx = 13
		}
		`,
		config = {enable_inlay_hints_using = true},
	}
	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_using_statement_with_embedded_fields :: proc(t: ^testing.T) {
	source := test.Source {
		main = `#+feature using-stmt
		package test

		Foo :: struct { idx: int }
		Bar :: struct { using foo: Foo }
		accept :: proc(value: Foo) {}
		main :: proc() {
			using bar: Bar
			[[bar.]]idx = 12
			bar.idx = 13
			accept(bar)
		}
		`,
		config = {enable_inlay_hints_using = true},
	}
	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_variable_types :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		AGE[[: int]] :: 25
		Point :: struct { x: int }
		Coordinate :: distinct int

		dimensions :: proc() -> (int, int) {
			return 1920, 1080
		}

		main :: proc() {
			name[[: string]] := "John"
			width[[: int]], height[[: int]] := dimensions()
			point[[: Point]] := Point{x = 1}
			anonymous[[: struct{x: int}]] := struct { x: int }{x = 2}
			coordinate[[: Coordinate]] := Coordinate(3)
			pointer[[: ^Point]] := &Point{x = 4}
			array[[: [2]int]] := [2]int{1, 2}
			slice[[: []int]] := []int{1, 2}
			mapping[[: map[string]int]] := map[string]int{"one" = 1}
			procedure[[: proc()]] := proc() {}
			abstract[[: any]] := any(4)
			known: int = 1
			known = 2
		}
		`,
		packages = {},
		config = {
			enable_inlay_hints_variable_types = true,
		},
	}

	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_default_params :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		foo :: proc(a := false, b := 42) {}
		bar :: proc(a: int, b := false, c := 42) {}

		main :: proc() {
			foo([[a = false]][[, b = 42]])
			bar(1[[, b = false]][[, c = 42]])
		}
		`,
		packages = {},
		config = {
			enable_inlay_hints_default_params = true,
		},
	}

	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_default_params_after_named :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		my_function :: proc(a: int = 1, b := false, c := 42) {}

		main :: proc() {
			my_function(a=1[[, b = false]][[, c = 42]])
			my_function([[a = ]]1, c=42[[, b = false]])
			my_function(c=42, a=1[[, b = false]])
			my_function(b=true, a=1[[, c = 42]])
		}
		`,
		packages = {},
		config = {
			enable_inlay_hints_params = true,
			enable_inlay_hints_default_params = true,
		},
	}

	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_params :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		my_function :: proc(param1: int, param2: string) {}

		main :: proc() {
			my_function([[param1 = ]]123, [[param2 = ]]"hello")
		}
		`,
		packages = {},
		config   = {
			enable_inlay_hints_params = true,
		},
	}

	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_mixed_params :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		my_function :: proc(required: int, optional := false) {}

		main :: proc() {
			my_function([[required = ]]42[[, optional = false]])
		}
		`,
		packages = {},
		config   = {
			enable_inlay_hints_params = true,
			enable_inlay_hints_default_params = true,
		},
	}

	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_selector_call :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		Point :: struct {
			x, y: f32,
			move: proc(self: ^Point, dx, dy: f32)
		}

		main :: proc() {
			p: Point
			p->move([[dx = ]]1.0, [[dy = ]]2.0)
		}
		`,
		packages = {},
		config = {
			enable_inlay_hints_params = true,
		},
	}

	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_no_hints_same_name :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		my_function :: proc(value: int) {}

		main :: proc() {
			value := 42
			my_function(value)
		}
		`,
		packages = {},
		config = {
			enable_inlay_hints_params = true,
		},
	}

	// No hints should be shown when argument name matches parameter name
	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_variadic_params :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		variadic_func :: proc(args: ..int, default := 2) {}

		main :: proc() {
			variadic_func([[args = ]]1, 2, 3[[, default = 2]])
			variadic_func([[args = ]]1, 2, default=3)
		}
		`,
		packages = {},
		config = {
			enable_inlay_hints_params = true,
			enable_inlay_hints_default_params = true,
		},
	}

	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_multi_return_params :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		takes_three_required :: proc (a, b, c: int) {}
		takes_three_optional :: proc (a: int, b: int = 2, c := 3) {}

		returns_two :: proc () -> (int, int) {return 1, 2}

		main :: proc () {
			takes_three_required([[a, b = ]]returns_two(), [[c = ]]3)
			takes_three_optional([[a, b = ]]returns_two()[[, c = 3]])
		}
		`,
		packages = {},
		config = {
			enable_inlay_hints_params = true,
			enable_inlay_hints_default_params = true,
		},
	}

	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_disabled :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		my_function :: proc(param: int, optional := false) {}

		main :: proc() {
			my_function(42)
		}
		`,
		packages = {},
		config = {
			enable_inlay_hints_params = false,
			enable_inlay_hints_default_params = false,
		},
	}

	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_implicit_return_values :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		foo :: proc () -> (res: int, ok: bool) {

			if !condition() do return[[ res, ok]]

			condition() or_return[[ res, _]]

			return value, true
		}
		`,
		packages = {},
		config = {
			enable_inlay_hints_implicit_return = true,
		},
	}

	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_implicit_return_nested_procs :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		foo :: proc () -> (a, b: int) {
			bar :: proc () {
				return
			}
			return[[ a, b]]
		}
		`,
		packages = {},
		config = {
			enable_inlay_hints_implicit_return = true,
		},
	}

	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_implicit_return_nested_procs_named :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		foo :: proc () -> (a, b: int) {
			bar :: proc () -> (c, d: int) {
				return[[ c, d]]
			}
			return[[ a, b]]
		}
		`,
		packages = {},
		config = {
			enable_inlay_hints_implicit_return = true,
		},
	}

	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_implicit_return_deeply_nested :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		foo :: proc () -> (a, b: int) {
			bar :: proc () -> (c, d: int) {
				baz :: proc () {
					return
				}
				return[[ c, d]]
			}
			return[[ a, b]]
		}
		`,
		packages = {},
		config = {
			enable_inlay_hints_implicit_return = true,
		},
	}

	test.expect_inlay_hints(t, &source)
}

@(test)
ast_inlay_hints_optional_result :: proc(t: ^testing.T) {
	source := test.Source {
		main     = `package test

		foo :: proc () -> (res: int, ok: bool) #optional_ok {
			return
		}
		bar :: proc () -> (a, b: int, ok: bool) #optional_ok {
			return
		}
		main :: proc () {
			res[[, _]] := foo()
			res[[, _]] = foo()
			a, b[[, _]] := bar()
		}
		`,
		packages = {},
		config = {
			enable_inlay_hints_optional_result = true,
		},
	}

	test.expect_inlay_hints(t, &source)
}

