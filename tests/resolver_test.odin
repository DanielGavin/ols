package tests

import "core:testing"

import test "src:testing"

@(test)
resolver_or_branch_expression_type :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test

		Foo :: struct {
			x: int,
		}

		get :: proc() -> (Foo, bool) {
			return {}, true
		}

		main :: proc() {
			for {
				_ = (get() or_break).{*}
				break
			}
		}
		`,
	}

	test.expect_completion_labels(t, &source, ".", {"x"})
}

@(test)
resolver_or_else_expression_type :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test

		Inner :: struct {
			beta: int,
		}

		get :: proc() -> (Inner, bool) {
			return {}, true
		}

		main :: proc() {
			_ = (get() or_else Inner{}).{*}
		}
		`,
	}

	test.expect_completion_labels(t, &source, ".", {"beta"})
}

@(test)
resolver_enum_implicit_completion_from_call_comparison :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test

		Color :: enum {
			Red,
			Green,
		}

		get_color :: proc() -> Color {
			return .Red
		}

		main :: proc() {
			if get_color() == .{*} {
			}
		}
		`,
	}

	test.expect_completion_labels(t, &source, ".", {"Red", "Green"})
}

@(test)
resolver_bitset_implicit_completion_from_call_binary :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test

		Flag :: enum {
			A,
			B,
		}

		Flags :: bit_set[Flag]

		get_flags :: proc() -> Flags {
			return {}
		}

		main :: proc() {
			_ = get_flags() | {.{*}}
		}
		`,
	}

	test.expect_completion_labels(t, &source, ".", {"A", "B"})
}

@(test)
resolver_type_switch_completion_from_call_result :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test

		Choice :: union {
			int,
			string,
		}

		get_choice :: proc() -> Choice {
			return 1
		}

		main :: proc() {
			switch v in get_choice() {
			case int:
			case str{*}
			}
		}
		`,
	}

	test.expect_completion_labels(t, &source, "", {"string"}, {"int"})
}

@(test)
resolver_or_branch_map_index_expression_type :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test

		Foo :: struct {
			x: int,
		}

		main :: proc() {
			m: map[string]Foo
			for {
				_ = (m["a"] or_break).{*}
				break
			}
		}
		`,
	}

	test.expect_completion_labels(t, &source, ".", {"x"})
}

@(test)
resolver_or_else_map_index_expression_type :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test

		Foo :: struct {
			x: int,
		}

		main :: proc() {
			m: map[string]Foo
			_ = (m["a"] or_else Foo{}).{*}
		}
		`,
	}

	test.expect_completion_labels(t, &source, ".", {"x"})
}

@(test)
resolver_or_branch_type_assertion_expression_type :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test

		Foo :: struct {
			x: int,
		}

		main :: proc() {
			u: union {
				Foo,
				int,
			}
			for {
				_ = (u.(Foo) or_break).{*}
				break
			}
		}
		`,
	}

	test.expect_completion_labels(t, &source, ".", {"x"})
}

@(test)
resolver_or_branch_parenthesized_call_expression_type :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test

		Foo :: struct {
			x: int,
		}

		get :: proc() -> (Foo, bool) {
			return {}, true
		}

		main :: proc() {
			for {
				_ = ((get()) or_break).{*}
				break
			}
		}
		`,
	}

	test.expect_completion_labels(t, &source, ".", {"x"})
}

@(test)
resolver_or_branch_boolean_expression :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test

		Color :: enum {
			Red,
			Green,
		}

		main :: proc() {
			c: Color
			for {
				(c == .{*}) or_break
			}
		}
		`,
	}

	test.expect_completion_labels(t, &source, ".", {"Red", "Green"})
}

@(test)
resolver_or_branch_address_of_map_index_expression_type :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test

		Foo :: struct {
			x: int,
		}

		main :: proc() {
			m: map[string]Foo
			for {
				_ = ((&m["a"]) or_break).{*}
				break
			}
		}
		`,
	}

	test.expect_completion_labels(t, &source, ".", {"x"})
}

@(test)
resolver_or_branch_address_of_type_assertion_expression_type :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test

		Foo :: struct {
			x: int,
		}

		main :: proc() {
			u: union {
				Foo,
				int,
			}
			for {
				_ = ((&u.(Foo)) or_break).{*}
				break
			}
		}
		`,
	}

	test.expect_completion_labels(t, &source, ".", {"x"})
}

@(test)
resolver_or_return_map_index_expression_type :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test

		Foo :: struct {
			x: int,
		}

		main :: proc() {
			m: map[string]Foo
			_ = (m["a"] or_return).{*}
		}
		`,
	}

	test.expect_completion_labels(t, &source, ".", {"x"})
}

@(test)
resolver_or_branch_call_result_map_index_expression_type :: proc(t: ^testing.T) {
	source := test.Source {
		main = `package test

		Foo :: struct {
			x: int,
		}

		get_map :: proc() -> map[string]Foo {
			return nil
		}

		main :: proc() {
			for {
				_ = (get_map()["a"] or_break).{*}
				break
			}
		}
		`,
	}

	test.expect_completion_labels(t, &source, ".", {"x"})
}
